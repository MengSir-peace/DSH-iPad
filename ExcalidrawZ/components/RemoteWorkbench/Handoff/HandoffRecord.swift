//
//  HandoffRecord.swift
//  ExcalidrawZ
//
//  在远程主机上运行的对话的数据:iPad 记住它在哪台机器、哪个目录、哪个 Claude Code 会话里,
//  以及读到了日志的哪里。还有一样纯逻辑:把 Claude Code 的 stream-json 一行行翻译成工作台
//  能显示的消息。这里没有网络和界面,方便单测。
//

import Foundation
import LLMCore

/// Where a conversation's turns run. `local`: nowhere yet (a new conversation), or a
/// conversation of the iPad's own Agent (older builds), which is only read now.
enum WorkbenchRunLocation: Equatable {
    case local
    case remote(HandoffRecord)

    var isRemote: Bool {
        if case .remote = self { return true }
        return false
    }
}

/// A file as it was sent to the remote machine, to tell later what changed there.
struct HandoffFileStamp: Codable, Equatable, Sendable {
    var size: Int64
    /// Seconds since 1970, as the remote machine reports it.
    var modified: TimeInterval
}

/// One conversation handed to a remote machine. Saved next to the conversation's
/// other agent data (AgentData/<conversation>/state/handoff.json).
struct HandoffRecord: Codable, Equatable, Sendable {
    /// Follows the composer's mode, read again for every turn: Agent forwards questions
    /// to the iPad, Agent Auto lets everything through, Ask only reads.
    enum Permission: String, Codable, Sendable {
        /// Agent: Claude Code asks; the question is forwarded to the iPad.
        case forward
        /// Agent Auto: nothing asks (bypassPermissions).
        case bypass
        /// Ask: reading only; anything that would need a yes is refused (dontAsk).
        case ask

        /// Claude Code's `--permission-mode`.
        var claudeMode: String {
            switch self {
                case .forward: return "default"
                case .bypass: return "bypassPermissions"
                case .ask: return "dontAsk"
            }
        }
    }

    enum Status: String, Codable, Sendable {
        /// Being set up (a synced task connecting).
        case migrating
        /// Nothing running; the next message starts a turn.
        case idle
        /// A turn is running on the remote machine.
        case running
        /// The last turn ended badly; `lastError` says how.
        case failed
        /// Brought back to the iPad by an older build; the conversation is read-only now.
        case pulledBack
    }

    static let currentVersion = 1

    var version = HandoffRecord.currentVersion
    var conversationID: String
    var hostID: UUID
    var hostName: String
    /// `~/.excalidrawz/handoff` on the remote machine, with the home spelled out.
    var remoteRoot: String
    /// This conversation's folder under `remoteRoot`.
    var conversationDir: String
    /// Claude Code's working directory: `conversationDir/work`.
    var workDir: String
    /// The "iPad 本机" folder an older build copied over when it moved the conversation; nil since.
    var localFolder: String?
    /// The Claude Code session id; every turn after the first resumes it.
    var sessionID: String
    var claudePath: String
    var claudeVersion: String?
    var permission: Permission
    /// Older builds copied changed files back to "iPad 本机"; always false now.
    var syncBack: Bool
    var status: Status
    /// The last turn started (1-based); 0 before the first.
    var turn: Int = 0
    /// Bytes of the current turn's log already read.
    var turnOffset: Int64 = 0
    var turnStartedAt: Date?
    var turnPID: Int?
    /// True once a turn ran, so the next one passes `--resume`.
    var sessionStarted = false
    /// Messages sent while a turn was running; sent one by one afterwards.
    var queued: [String] = []
    /// What an older build copied over, by path relative to `workDir`.
    var manifest: [String: HandoffFileStamp] = [:]
    var lastError: String?
    /// The transcript item the handoff card follows (the last message before the move).
    var anchorMessageID: String?
    var migratedAt: Date
    var pulledBackAt: Date?
    /// Spent on the remote machine's account so far, as Claude Code reports it.
    var costUSD: Double = 0
    /// Set when the session is a dsh session in a synced workspace rather than Claude Code over SSH.
    /// Optional so records saved before it existed still decode.
    var cloud: CloudBinding?
    /// Set when the session is a dsh session on the remote host (`dsh web` over SSH) rather than
    /// Claude Code. Optional so records saved before it existed still decode.
    var dsh: HostDshBinding?

    var isTurnActive: Bool { status == .running || status == .migrating }

    /// What runs the turns, for the strip ("dsh 0.2.2", "Claude Code 2.1.3").
    var engineLabel: String? {
        guard let version = claudeVersion else { return nil }
        return (dsh == nil ? "Claude Code " : "dsh ") + version
    }

    var turnsDir: String { conversationDir + "/turns" }
    var approvalsDir: String { conversationDir + "/approvals" }
    func logPath(turn: Int) -> String { "\(turnsDir)/\(turn).jsonl" }
    func exitPath(turn: Int) -> String { "\(turnsDir)/\(turn).exit" }
    func promptPath(turn: Int) -> String { "\(turnsDir)/\(turn).prompt" }
    func pidPath(turn: Int) -> String { "\(turnsDir)/\(turn).pid" }
    func errPath(turn: Int) -> String { "\(turnsDir)/\(turn).err" }

    /// A short form of the session id for the strip ("a3f9").
    var sessionShort: String {
        // dsh ids all start with "session-", which says nothing.
        String((cloud == nil && dsh == nil ? sessionID : sessionID.replacingOccurrences(of: "session-", with: "")).prefix(4))
    }
}

/// A conversation's dsh session on a remote host.
struct HostDshBinding: Codable, Equatable, Sendable, DshSessionCursor {
    var sessionID: String
    /// The session's folder on the host (its home): writes there need no approval in the
    /// workspace-write preset.
    var cwd: String
    var lastSeq: Int = -1
    var ownRequestIDs: [String] = []
    var sawTurnEnd = false
    /// The permission preset the session was last switched to.
    var preset: DshRemote.Preset?
}

/// A question Claude Code asked on the remote machine, waiting for the iPad.
struct RemoteApproval: Identifiable, Equatable, Sendable {
    let id: String
    let conversationID: String
    let toolName: String
    /// The tool's input as JSON text, for the card.
    let input: String
    let createdAt: Date?
    /// Why it's asking, in words meant for a person, when there are any.
    var reason: String? = nil
}

/// A question from the cloud Agent, waiting for the iPad.
struct RemoteQuestion: Identifiable, Equatable, Sendable {
    struct Option: Equatable, Sendable {
        let label: String
        let description: String?
    }

    struct Item: Identifiable, Equatable, Sendable {
        let id: String
        let question: String
        let detail: String?
        let header: String?
        let options: [Option]
        let multiSelect: Bool
    }

    struct Answer: Equatable, Sendable {
        let id: String
        let selected: [String]
        let custom: String?
    }

    let id: String
    let conversationID: String
    let items: [Item]
}

// MARK: - stream-json

/// Claude Code's `--output-format stream-json` lines, turned into the app's messages.
enum ClaudeStream {
    enum Event: Equatable {
        case initSession(id: String, version: String?, model: String?)
        case message(ChatMessageContent)
        /// The turn ended. `text` is the final answer or the error.
        case result(isError: Bool, text: String, costUSD: Double?, turns: Int?)
        /// An API-level failure reported inside an assistant event (bad key, quota…).
        case apiError(String)
        case ignored
    }

    /// Claude Code tool names shown the way the app's own tools are, so the rows read
    /// the same ("fs_read" with a path, "bash" with a command).
    static func displayName(for tool: String) -> String {
        switch tool {
            case "Bash": return "bash"
            case "Read": return "fs_read"
            case "Write": return "fs_write"
            case "Edit", "MultiEdit": return "fs_edit"
            case "Glob": return "fs_glob"
            case "Grep": return "fs_grep"
            case "TodoWrite": return "todo_write"
            case "WebSearch": return "web_search"
            case "WebFetch": return "web_fetch"
            default: return tool
        }
    }

    /// Parses one line. `mount` is the host's name under /remote, so absolute paths in
    /// tool inputs become paths the workbench can open.
    static func parse(line: String, mount: String?) -> Event? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String else { return nil }
        switch type {
            case "system":
                guard object["subtype"] as? String == "init", let id = object["session_id"] as? String else { return .ignored }
                return .initSession(id: id, version: object["claude_code_version"] as? String, model: object["model"] as? String)
            case "assistant":
                if let error = object["error"] as? String, !error.isEmpty,
                   let message = object["message"] as? [String: Any] {
                    let text = textBlocks(message["content"]).joined(separator: "\n")
                    return .apiError(text.isEmpty ? error : text)
                }
                guard let message = object["message"] as? [String: Any] else { return .ignored }
                let content = message["content"]
                let text = textBlocks(content).joined(separator: "\n\n")
                let calls = toolUses(content, mount: mount)
                guard !text.isEmpty || !calls.isEmpty else { return .ignored }
                let id = (object["uuid"] as? String) ?? (message["id"] as? String) ?? UUID().uuidString
                return .message(ChatMessageContent(
                    id: "remote-" + id,
                    role: .assistant,
                    content: text.isEmpty ? nil : text,
                    toolCalls: calls.isEmpty ? nil : calls
                ))
            case "user":
                guard let message = object["message"] as? [String: Any],
                      let blocks = message["content"] as? [[String: Any]] else { return .ignored }
                let results = blocks.filter { $0["type"] as? String == "tool_result" }
                guard let first = results.first, let callID = first["tool_use_id"] as? String else { return .ignored }
                var text = resultText(first["content"])
                if first["is_error"] as? Bool == true, !text.lowercased().hasPrefix("error") {
                    text = "Error: " + text
                }
                let id = (object["uuid"] as? String) ?? UUID().uuidString
                return .message(ChatMessageContent(id: "remote-" + id, role: .tool, content: text, toolCallId: callID))
            case "result":
                let isError = (object["is_error"] as? Bool) ?? false
                let text = (object["result"] as? String) ?? ""
                return .result(
                    isError: isError,
                    text: text,
                    costUSD: object["total_cost_usd"] as? Double,
                    turns: object["num_turns"] as? Int
                )
            default:
                return .ignored
        }
    }

    private static func textBlocks(_ content: Any?) -> [String] {
        guard let blocks = content as? [[String: Any]] else {
            if let text = content as? String { return [text] }
            return []
        }
        return blocks.compactMap { block in
            guard block["type"] as? String == "text", let text = block["text"] as? String else { return nil }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    private static func resultText(_ content: Any?) -> String {
        if let text = content as? String { return text }
        return textBlocks(content).joined(separator: "\n")
    }

    private static func toolUses(_ content: Any?, mount: String?) -> [ToolCall] {
        guard let blocks = content as? [[String: Any]] else { return [] }
        return blocks.compactMap { block in
            guard block["type"] as? String == "tool_use",
                  let id = block["id"] as? String, let name = block["name"] as? String else { return nil }
            let input = (block["input"] as? [String: Any]) ?? [:]
            let shown = displayInput(input, mount: mount)
            let data = (try? JSONSerialization.data(withJSONObject: shown, options: [.sortedKeys])) ?? Data("{}".utf8)
            return ToolCall(id: id, name: displayName(for: name), arguments: String(decoding: data, as: UTF8.self))
        }
    }

    /// `file_path` becomes `path`, and absolute paths get the `/remote/<host>` prefix so
    /// the row's "open" button finds the file.
    static func displayInput(_ input: [String: Any], mount: String?) -> [String: Any] {
        var shown = input
        if let path = shown.removeValue(forKey: "file_path") { shown["path"] = path }
        for key in ["path", "notebook_path"] {
            guard let path = shown[key] as? String else { continue }
            shown[key] = remotePath(path, mount: mount)
        }
        return shown
    }

    static func remotePath(_ path: String, mount: String?) -> String {
        guard let mount, path.hasPrefix("/"), !path.hasPrefix("/remote/") else { return path }
        return "/remote/\(mount)\(path)"
    }

    /// Whether a message came from the remote session. Its ids are given here, so the
    /// prefix is reliable; tool-use ids depend on the model behind Claude Code
    /// ("toolu_…" from Anthropic, "tool_…" from others) and can't tell.
    static func isRemoteMessage(_ messageID: String) -> Bool {
        messageID.hasPrefix("remote-")
    }

    /// Messages of a synced task that ran on the computer: not this App's to edit, but not
    /// the cloud's work either.
    static let computerPrefix = "remote-dshpc-"
    static func ranOnComputer(_ messageID: String) -> Bool {
        messageID.hasPrefix(computerPrefix)
    }
}

/// Splits what arrives from the log into whole lines; a line cut by the read waits
/// for the rest.
struct ClaudeStreamReader: Sendable {
    private var pending = Data()

    mutating func lines(appending chunk: Data) -> [String] {
        pending.append(chunk)
        var lines: [String] = []
        while let newline = pending.firstIndex(of: UInt8(ascii: "\n")) {
            let line = pending[pending.startIndex..<newline]
            lines.append(String(decoding: line, as: UTF8.self))
            pending.removeSubrange(pending.startIndex...newline)
        }
        return lines
    }

    /// What is still waiting for its newline (the last line of a finished log has one too,
    /// but a log cut short may not).
    mutating func flush() -> String? {
        guard !pending.isEmpty else { return nil }
        let rest = String(decoding: pending, as: UTF8.self)
        pending.removeAll()
        return rest
    }
}
