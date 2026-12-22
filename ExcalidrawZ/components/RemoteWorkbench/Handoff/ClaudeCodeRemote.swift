//
//  ClaudeCodeRemote.swift
//  ExcalidrawZ
//
//  远程机上的 Claude Code:检查装没装、装、存 API Key、放辅助脚本、起一轮、读日志、
//  转发审批、停掉;以及把 iPad 的文件夹传过去、把改过的文件取回来。全部通过现有的
//  RemoteSSHSession(命令 + SFTP)。远程机上的东西都在 ~/.excalidrawz/handoff 下:
//
//      bin/approve-mcp.py   Claude Code 的 --permission-prompt-tool:把问题写成文件等 iPad 回答
//      bin/run-turn.sh      起一轮 claude -p(脱离 SSH 会话,断线也继续跑)
//      bin/stop-turn.sh     停掉一轮
//      settings.json        API Key(只在远程机上)
//      mcp.json             审批工具的 MCP 配置
//      <对话>/work/         Claude Code 的工作目录(iPad 的文件复制到这里)
//      <对话>/turns/N.*     每轮的 prompt、日志、退出码、pid
//      <对话>/approvals/    等 iPad 回答的问题
//

import Foundation

enum ClaudeCodeRemoteError: LocalizedError {
    case commandFailed(String)
    case notInstalled
    case noHome

    var errorDescription: String? {
        switch self {
            case .commandFailed(let text): return text
            case .notInstalled: return String(localizable: .handoffErrorNotInstalled)
            case .noHome: return String(localizable: .handoffErrorNoHome)
        }
    }
}

enum ClaudeCodeRemote {
    /// Bumped whenever a script below changes; the remote copy is rewritten then.
    static let scriptsVersion = "4"
    static let installCommand = "curl -fsSL https://claude.ai/install.sh | bash"
    /// How long the approval tool waits for the iPad before giving up (seconds).
    static let approvalTimeoutSeconds = 2 * 60 * 60

    struct Probe: Equatable, Sendable {
        var home: String
        var claudePath: String?
        var version: String?
        /// Claude Code's own login (`claude auth status`).
        var loggedIn = false
        var authMethod: String?
        /// An API key the app saved on this machine earlier.
        var hasSavedKey = false
        var hasPython = false
        var hasCurl = false

        var isInstalled: Bool { claudePath != nil }
        var canRun: Bool { isInstalled && (loggedIn || hasSavedKey) }
    }

    static func root(home: String) -> String { home + "/.excalidrawz/handoff" }

    // MARK: - Check

    static func probe(_ session: RemoteSSHSession) async throws -> Probe {
        let script = #"""
        home="$HOME"; [ -n "$home" ] || home=$(cd ~ && pwd)
        echo "HOME=$home"
        for c in "$(command -v claude 2>/dev/null)" "$home/.local/bin/claude" /usr/local/bin/claude /opt/homebrew/bin/claude; do
          if [ -n "$c" ] && [ -x "$c" ]; then
            echo "CLAUDE=$c"
            echo "VERSION=$("$c" --version 2>/dev/null | head -n 1)"
            echo "AUTH=$("$c" auth status 2>/dev/null | tr -d '\n ')"
            break
          fi
        done
        [ -s "$home/.excalidrawz/handoff/settings.json" ] && echo "SAVEDKEY=1"
        command -v python3 >/dev/null 2>&1 && echo "PY=1"
        command -v curl >/dev/null 2>&1 && echo "CURL=1"
        """#
        let result = try await session.run(script, timeoutSeconds: 40)
        var probe = Probe(home: "")
        for line in result.stdout.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            switch parts[0] {
                case "HOME": probe.home = parts[1]
                case "CLAUDE": probe.claudePath = parts[1]
                case "VERSION":
                    // "2.1.316 (Claude Code)" → "2.1.316"
                    let version = parts[1].replacingOccurrences(of: "(Claude Code)", with: "").trimmingCharacters(in: .whitespaces)
                    probe.version = version.isEmpty ? nil : version
                case "AUTH":
                    if let data = parts[1].data(using: .utf8),
                       let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        probe.loggedIn = (json["loggedIn"] as? Bool) ?? false
                        probe.authMethod = json["authMethod"] as? String
                    }
                case "SAVEDKEY": probe.hasSavedKey = true
                case "PY": probe.hasPython = true
                case "CURL": probe.hasCurl = true
                default: break
            }
        }
        guard !probe.home.isEmpty else { throw ClaudeCodeRemoteError.noHome }
        return probe
    }

    // MARK: - Install

    /// Starts the official installer in the background. Returns the log path.
    static func startInstall(_ session: RemoteSSHSession, home: String) async throws -> String {
        let root = root(home: home)
        let log = root + "/install.log"
        let inner = "\(installCommand); echo $? > \(RemoteSSHSession.shellQuote(root + "/install.exit"))"
        let script = "mkdir -p \(RemoteSSHSession.shellQuote(root)) && rm -f \(RemoteSSHSession.shellQuote(root + "/install.exit")) && "
            + "(trap '' HUP; exec sh -c \(RemoteSSHSession.shellQuote(inner))) > \(RemoteSSHSession.shellQuote(log)) 2>&1 < /dev/null & echo $!"
        let result = try await session.run("sh -c " + RemoteSSHSession.shellQuote(script), timeoutSeconds: 20)
        guard result.exitCode == 0 else {
            throw ClaudeCodeRemoteError.commandFailed(result.stderr.isEmpty ? "exit \(result.exitCode)" : result.stderr)
        }
        return log
    }

    struct InstallProgress: Equatable, Sendable {
        var log: String
        var exitCode: Int?
    }

    static func installProgress(_ session: RemoteSSHSession, home: String) async throws -> InstallProgress {
        let root = root(home: home)
        let script = "tail -c 6000 \(RemoteSSHSession.shellQuote(root + "/install.log")) 2>/dev/null; echo; echo '==EXIT=='; cat \(RemoteSSHSession.shellQuote(root + "/install.exit")) 2>/dev/null"
        let result = try await session.run(script, timeoutSeconds: 20)
        let parts = result.stdout.components(separatedBy: "==EXIT==")
        let log = parts.first?.trimmingCharacters(in: .newlines) ?? ""
        let code = parts.count > 1 ? Int(parts[1].trimmingCharacters(in: .whitespacesAndNewlines)) : nil
        return InstallProgress(log: cleaned(log), exitCode: code)
    }

    /// Installer output without terminal colour codes and carriage-return redraws.
    static func cleaned(_ log: String) -> String {
        var text = log.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: "\r\n", with: "\n")
        text = text.components(separatedBy: "\n").map { line in
            line.components(separatedBy: "\r").last ?? line
        }.joined(separator: "\n")
        return text
    }

    // MARK: - Key

    /// Keeps the key on the remote machine only, in a file just Claude Code reads
    /// (passed with --settings), so the user's own ~/.claude stays untouched.
    static func saveAPIKey(_ session: RemoteSSHSession, home: String, key: String, baseURL: String?) async throws {
        var env: [String: String] = [
            "ANTHROPIC_API_KEY": key.trimmingCharacters(in: .whitespacesAndNewlines),
            "MCP_TOOL_TIMEOUT": "\(approvalTimeoutSeconds * 1000)",
        ]
        if let baseURL = baseURL?.trimmingCharacters(in: .whitespacesAndNewlines), !baseURL.isEmpty {
            env["ANTHROPIC_BASE_URL"] = baseURL
        }
        let data = try JSONSerialization.data(withJSONObject: ["env": env], options: [.prettyPrinted, .sortedKeys])
        let root = root(home: home)
        try await session.makeDirectory(root, recursive: true)
        let path = root + "/settings.json"
        try await session.write(path + ".tmp", data: data, append: false)
        _ = try await session.run("chmod 600 \(RemoteSSHSession.shellQuote(path + ".tmp")) && mv -f \(RemoteSSHSession.shellQuote(path + ".tmp")) \(RemoteSSHSession.shellQuote(path))", timeoutSeconds: 20)
    }

    struct KeyCheck: Equatable, Sendable {
        var ok: Bool
        /// Claude Code's own words when it is not ok ("Invalid API key · …").
        var message: String
    }

    /// One tiny request through the saved key, so a wrong key shows up here and not
    /// in the first real turn. Costs a few tokens on the remote machine's account.
    static func verifyKey(_ session: RemoteSSHSession, home: String, claudePath: String) async throws -> KeyCheck {
        let root = root(home: home)
        let script = "cd /tmp && \(RemoteSSHSession.shellQuote(claudePath)) -p 'Reply with exactly: OK' --output-format json --max-turns 1 --permission-mode dontAsk --strict-mcp-config --settings \(RemoteSSHSession.shellQuote(root + "/settings.json")) 2>&1"
        let result = try await session.run(script, timeoutSeconds: 120)
        return parseKeyCheck(result.stdout)
    }

    /// The `--output-format json` result (or whatever came out instead).
    static func parseKeyCheck(_ output: String) -> KeyCheck {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        // Lines before the JSON (warnings) are skipped; the result object is last.
        if let json = lastJSONObject(in: trimmed) {
            let isError = (json["is_error"] as? Bool) ?? false
            let text = (json["result"] as? String) ?? ""
            if !isError { return KeyCheck(ok: true, message: text) }
            return KeyCheck(ok: false, message: text.isEmpty ? String(localizable: .handoffLoginVerifyFailed) : text)
        }
        return KeyCheck(ok: false, message: trimmed.isEmpty ? String(localizable: .handoffLoginVerifyFailed) : String(trimmed.suffix(300)))
    }

    private static func lastJSONObject(in text: String) -> [String: Any]? {
        for line in text.split(separator: "\n").reversed() {
            let candidate = line.trimmingCharacters(in: .whitespaces)
            guard candidate.hasPrefix("{"), let data = candidate.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            return json
        }
        return nil
    }

    static func removeAPIKey(_ session: RemoteSSHSession, home: String) async throws {
        _ = try await session.run("rm -f \(RemoteSSHSession.shellQuote(root(home: home) + "/settings.json"))", timeoutSeconds: 20)
    }

    // MARK: - Scripts

    /// Writes the helper scripts and the MCP config unless the saved version matches.
    static func ensureScripts(_ session: RemoteSSHSession, home: String) async throws {
        let root = root(home: home)
        let bin = root + "/bin"
        let check = try await session.run("cat \(RemoteSSHSession.shellQuote(bin + "/VERSION")) 2>/dev/null", timeoutSeconds: 20)
        if check.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == scriptsVersion { return }
        try await session.makeDirectory(bin, recursive: true)
        try await session.write(bin + "/approve-mcp.py", data: Data(approveScript.utf8), append: false)
        try await session.write(bin + "/run-turn.sh", data: Data(runTurnScript.utf8), append: false)
        try await session.write(bin + "/stop-turn.sh", data: Data(stopTurnScript.utf8), append: false)
        let mcp: [String: Any] = ["mcpServers": ["ipad": ["command": "python3", "args": [bin + "/approve-mcp.py"]]]]
        try await session.write(root + "/mcp.json", data: try JSONSerialization.data(withJSONObject: mcp, options: [.prettyPrinted]), append: false)
        // Claude Code refuses a settings file that is not there; an empty one is fine.
        _ = try await session.run("chmod 700 \(RemoteSSHSession.shellQuote(bin))/*.sh \(RemoteSSHSession.shellQuote(bin))/*.py; [ -s \(RemoteSSHSession.shellQuote(root + "/settings.json")) ] || printf '{}' > \(RemoteSSHSession.shellQuote(root + "/settings.json"))", timeoutSeconds: 20)
        try await session.write(bin + "/VERSION", data: Data(scriptsVersion.utf8), append: false)
    }

    /// Makes the conversation's folders. Returns (conversation dir, work dir).
    static func prepareConversation(_ session: RemoteSSHSession, home: String, conversationID: String) async throws -> (String, String) {
        let dir = root(home: home) + "/" + String(conversationID.prefix(8)).lowercased()
        try await session.makeDirectory(dir + "/work", recursive: true)
        try await session.makeDirectory(dir + "/turns", recursive: true)
        try await session.makeDirectory(dir + "/approvals", recursive: true)
        return (dir, dir + "/work")
    }

    // MARK: - Turns

    /// Starts turn `turn` with `prompt`, detached from this SSH session. Returns its pid.
    static func startTurn(_ session: RemoteSSHSession, record: HandoffRecord, turn: Int, prompt: String) async throws -> Int {
        // Nothing of an earlier run with this number may be read as this run's: an old exit
        // code would end the turn the moment it starts.
        let stale = [record.exitPath(turn: turn), record.logPath(turn: turn), record.errPath(turn: turn), record.pidPath(turn: turn)]
            .map(RemoteSSHSession.shellQuote).joined(separator: " ")
        _ = try await session.run("rm -f \(stale)", timeoutSeconds: 20)
        try await session.write(record.promptPath(turn: turn), data: Data(prompt.utf8), append: false)
        let mode = record.permission.claudeMode
        let args = [
            record.conversationDir, String(turn), record.sessionID, record.sessionStarted ? "1" : "0",
            mode, record.claudePath, record.remoteRoot,
        ].map(RemoteSSHSession.shellQuote).joined(separator: " ")
        let runner = record.remoteRoot + "/bin/run-turn.sh"
        let inner = "sh \(RemoteSSHSession.shellQuote(runner)) \(args)"
        let script = "(trap '' HUP; exec sh -c \(RemoteSSHSession.shellQuote(inner))) > /dev/null 2>&1 < /dev/null & echo $!"
        let result = try await session.run("sh -c " + RemoteSSHSession.shellQuote(script), timeoutSeconds: 20)
        let pid = Int(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
        guard result.exitCode == 0, let pid else {
            throw ClaudeCodeRemoteError.commandFailed(result.stderr.isEmpty ? "exit \(result.exitCode)" : result.stderr)
        }
        return pid
    }

    /// New bytes of a turn's log from `offset`; empty when nothing new (or no log yet).
    static func readLog(_ session: RemoteSSHSession, path: String, offset: Int64, maxBytes: Int = 512 * 1024) async throws -> Data {
        do {
            return try await session.read(path, offset: offset, length: maxBytes)
        } catch where RemoteSSHSession.isNoSuchFile(error) {
            return Data()
        }
    }

    struct TurnState: Equatable, Sendable {
        var exitCode: Int?
        var alive: Bool
        var stderrTail: String
    }

    /// Whether the turn's process is still there, and its exit code once written.
    static func turnState(_ session: RemoteSSHSession, record: HandoffRecord, turn: Int) async throws -> TurnState {
        let script = """
        cat \(RemoteSSHSession.shellQuote(record.exitPath(turn: turn))) 2>/dev/null; echo; echo '==ALIVE=='
        p=$(cat \(RemoteSSHSession.shellQuote(record.pidPath(turn: turn))) 2>/dev/null); if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then echo 1; else echo 0; fi
        echo '==ERR=='; tail -c 1200 \(RemoteSSHSession.shellQuote(record.errPath(turn: turn))) 2>/dev/null
        """
        let result = try await session.run(script, timeoutSeconds: 20)
        let parts = result.stdout.components(separatedBy: "==ALIVE==")
        let code = Int(parts.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
        let rest = parts.count > 1 ? parts[1] : ""
        let aliveParts = rest.components(separatedBy: "==ERR==")
        let alive = aliveParts.first?.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
        let err = aliveParts.count > 1 ? aliveParts[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
        return TurnState(exitCode: code, alive: alive, stderrTail: err)
    }

    static func stopTurn(_ session: RemoteSSHSession, record: HandoffRecord, turn: Int) async throws {
        let script = "sh \(RemoteSSHSession.shellQuote(record.remoteRoot + "/bin/stop-turn.sh")) \(RemoteSSHSession.shellQuote(record.conversationDir)) \(turn)"
        _ = try await session.run(script, timeoutSeconds: 20)
    }

    // MARK: - Approvals

    /// Questions in the approvals folder that have no answer yet.
    static func pendingApprovals(_ session: RemoteSSHSession, record: HandoffRecord) async throws -> [RemoteApproval] {
        let dir = RemoteSSHSession.shellQuote(record.approvalsDir)
        let script = "for f in \(dir)/*.json; do [ -e \"$f\" ] || continue; a=\"${f%.json}.answer\"; [ -e \"$a\" ] && continue; echo \"==FILE==$f\"; cat \"$f\"; echo; done"
        let result = try await session.run(script, timeoutSeconds: 20)
        var approvals: [RemoteApproval] = []
        for chunk in result.stdout.components(separatedBy: "==FILE==").dropFirst() {
            guard let newline = chunk.firstIndex(of: "\n") else { continue }
            let path = String(chunk[..<newline])
            let body = String(chunk[chunk.index(after: newline)...])
            guard let data = body.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let id = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
            let input = json["input"].flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) }
                .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            approvals.append(RemoteApproval(
                id: id,
                conversationID: record.conversationID,
                toolName: (json["tool_name"] as? String) ?? "?",
                input: input,
                createdAt: (json["created"] as? Double).map { Date(timeIntervalSince1970: $0) }
            ))
        }
        return approvals.sorted { ($0.createdAt ?? .distantPast) < ($1.createdAt ?? .distantPast) }
    }

    static func answerApproval(_ session: RemoteSSHSession, record: HandoffRecord, id: String, allow: Bool) async throws {
        let answer: [String: Any] = allow ? ["allow": true] : ["allow": false, "message": "The user on the iPad did not allow this."]
        let data = try JSONSerialization.data(withJSONObject: answer)
        let base = record.approvalsDir + "/" + id
        try await session.write(base + ".answer.tmp", data: data, append: false)
        try await session.move(base + ".answer.tmp", to: base + ".answer")
    }

    // MARK: - The scripts

    static let approveScript = #"""
    #!/usr/bin/env python3
    # ExcalidrawZ: Claude Code's permission prompt tool. Each question is written to
    # $EXZ_APPROVALS/<id>.json; the iPad answers by writing <id>.answer.
    import json, os, sys, time, uuid

    ROOT = os.environ.get("EXZ_APPROVALS", "")
    TIMEOUT = float(os.environ.get("EXZ_APPROVAL_TIMEOUT", "7200"))

    def send(obj):
        sys.stdout.write(json.dumps(obj) + "\n")
        sys.stdout.flush()

    def ask(args):
        tool = args.get("tool_name", "?")
        tool_input = args.get("input", {})
        if not ROOT:
            return {"behavior": "deny", "message": "No approvals folder."}
        os.makedirs(ROOT, exist_ok=True)
        rid = uuid.uuid4().hex
        path = os.path.join(ROOT, rid + ".json")
        with open(path + ".tmp", "w") as f:
            json.dump({"tool_name": tool, "input": tool_input, "tool_use_id": args.get("tool_use_id"), "created": time.time()}, f)
        os.replace(path + ".tmp", path)
        answer = os.path.join(ROOT, rid + ".answer")
        stop = os.path.join(os.path.dirname(ROOT.rstrip("/")), "stop")
        deadline = time.time() + TIMEOUT
        while time.time() < deadline:
            if os.path.exists(answer):
                try:
                    with open(answer) as f:
                        a = json.load(f)
                except Exception:
                    time.sleep(0.2)
                    continue
                if a.get("allow"):
                    return {"behavior": "allow", "updatedInput": tool_input}
                return {"behavior": "deny", "message": a.get("message") or "Denied from the iPad."}
            if os.path.exists(stop):
                forget(path)
                return {"behavior": "deny", "message": "The user stopped this run from the iPad."}
            time.sleep(0.5)
        forget(path)
        return {"behavior": "deny", "message": "No answer from the iPad in time."}

    def forget(path):
        # An unanswered question must not show up again as a card later.
        try:
            os.remove(path)
        except OSError:
            pass

    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
        except Exception:
            continue
        method = req.get("method")
        rid = req.get("id")
        if method == "initialize":
            send({"jsonrpc": "2.0", "id": rid, "result": {
                "protocolVersion": (req.get("params") or {}).get("protocolVersion", "2024-11-05"),
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "ipad", "version": "1"}}})
        elif method == "tools/list":
            send({"jsonrpc": "2.0", "id": rid, "result": {"tools": [{
                "name": "approve",
                "description": "Asks the user on the iPad whether a tool call may run.",
                "inputSchema": {"type": "object", "properties": {
                    "tool_name": {"type": "string"},
                    "input": {"type": "object"},
                    "tool_use_id": {"type": "string"}}}}]}})
        elif method == "tools/call":
            params = req.get("params") or {}
            decision = ask(params.get("arguments") or {})
            send({"jsonrpc": "2.0", "id": rid, "result": {"content": [{"type": "text", "text": json.dumps(decision)}]}})
        elif rid is not None:
            send({"jsonrpc": "2.0", "id": rid, "result": {}})
    """#

    static let runTurnScript = #"""
    #!/bin/sh
    # ExcalidrawZ: runs one turn of claude -p for a handed-over conversation.
    # usage: run-turn.sh <conversation dir> <turn> <session id> <resume 0|1> <permission mode> <claude> <root>
    CONV="$1"; N="$2"; SID="$3"; RESUME="$4"; MODE="$5"; CLAUDE="$6"; ROOT="$7"
    T="$CONV/turns"
    mkdir -p "$T" "$CONV/approvals" "$CONV/work"
    rm -f "$CONV/stop" "$T/$N.exit" "$T/$N.err" "$CONV/approvals/"*.json "$CONV/approvals/"*.answer
    cd "$CONV/work" || { echo 97 > "$T/$N.exit"; exit 97; }
    export EXZ_APPROVALS="$CONV/approvals"
    export MCP_TOOL_TIMEOUT=7200000
    if [ "$RESUME" = "1" ]; then set -- --resume "$SID"; else set -- --session-id "$SID"; fi
    echo $$ > "$T/$N.pid"
    "$CLAUDE" -p --output-format stream-json --verbose "$@" \
      --permission-mode "$MODE" \
      --permission-prompt-tool mcp__ipad__approve \
      --mcp-config "$ROOT/mcp.json" --strict-mcp-config \
      --settings "$ROOT/settings.json" \
      < "$T/$N.prompt" > "$T/$N.jsonl" 2> "$T/$N.err"
    echo $? > "$T/$N.exit"
    """#

    static let stopTurnScript = #"""
    #!/bin/sh
    # ExcalidrawZ: stops a running turn. usage: stop-turn.sh <conversation dir> <turn>
    CONV="$1"; N="$2"
    touch "$CONV/stop"
    p=$(cat "$CONV/turns/$N.pid" 2>/dev/null)
    [ -n "$p" ] || exit 0
    pkill -TERM -P "$p" 2>/dev/null
    kill -TERM "$p" 2>/dev/null
    sleep 1
    pkill -KILL -P "$p" 2>/dev/null
    kill -KILL "$p" 2>/dev/null
    [ -e "$CONV/turns/$N.exit" ] || echo 143 > "$CONV/turns/$N.exit"
    exit 0
    """#
}
