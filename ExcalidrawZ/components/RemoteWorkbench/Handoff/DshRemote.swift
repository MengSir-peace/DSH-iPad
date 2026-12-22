//
//  DshRemote.swift
//  ExcalidrawZ
//
//  远程主机上的 dsh:检查装没装、放好配置和插件、起一个只绑回环地址的 `dsh web`(脱离 SSH
//  会话,断线也继续跑)。App 经 SSH 隧道连它,和连云端沙箱里的 dsh 一样。
//  远程机上的东西都在 ~/.excalidrawz/dsh 下(目录 700):
//
//      start.sh        起 dsh web,或认出已在跑的那个(模型没变时)
//      approvals.mjs   我们自己的 dsh 插件:审批和 Agent 的提问先停在这里,iPad 和 Mac 谁先回答算谁的
//      patch.yml       模型地址/ID、权限预设、插件;Key 不在这里,只经环境变量给 dsh
//      web.json        在跑的 dsh web:pid、端口、令牌(600)
//      home/           dsh 自己的 DSH_HOME,不碰用户的 ~/.dsh
//

import Foundation
import CryptoKit

enum DshRemoteError: LocalizedError {
    case commandFailed(String)
    case notInstalled
    case noHome
    case noModel

    var errorDescription: String? {
        switch self {
            case .commandFailed(let text): return text
            case .notInstalled: return String(localizable: .dshErrorNotInstalled)
            case .noHome: return String(localizable: .handoffErrorNoHome)
            case .noModel: return String(localizable: .dshErrorNoModel)
        }
    }
}

enum DshRemote {
    /// Bumped whenever a file below changes; the remote copy is rewritten then, and a
    /// running `dsh web` started from the old files is restarted.
    static let filesVersion = "2"
    /// The release the runtime in the cloud uses too.
    static let installCommand = "npm install -g @deepseek-ai/dsh@0.2.2-rc.1"
    static let minimumNodeMajor = 24

    /// What a session runs under. Picked again before every turn (see `HandoffStore.dshPreset`).
    enum Preset: String, Codable, Sendable {
        /// Reads only; anything more is refused without asking.
        case locked
        /// Reads freely; every change asks first.
        case readOnly = "read-only"
        /// Changes in the session's folder freely; anything outside it asks.
        case workspaceWrite = "workspace-write"
        /// Nothing asks.
        case fullAccess = "danger-full-access"
    }

    struct Probe: Equatable, Sendable {
        var home: String
        var dshPath: String?
        var version: String?
        var nodeVersion: String?

        var isInstalled: Bool { dshPath != nil }
        /// "v24.9.0" → 24.
        var nodeMajor: Int? {
            nodeVersion.flatMap { Int($0.trimmingCharacters(in: CharacterSet(charactersIn: "v")).split(separator: ".").first ?? "") }
        }
        var nodeTooOld: Bool { nodeMajor.map { $0 < DshRemote.minimumNodeMajor } ?? false }
    }

    /// The running `dsh web`, as `web.json` describes it.
    struct Web: Equatable, Sendable, Codable {
        var pid: Int
        var fp: String
        var webPort: Int
        var token: String
        var brokerPort: Int
        var brokerToken: String
    }

    static func root(home: String) -> String { home + "/.excalidrawz/dsh" }

    // MARK: - Check

    static func probe(_ session: RemoteSSHSession) async throws -> Probe {
        // A login shell finds what nvm/volta/npm prefixes put on PATH; the usual places too.
        let script = #"""
        home="$HOME"; [ -n "$home" ] || home=$(cd ~ && pwd)
        echo "HOME=$home"
        found=""
        for c in "$(command -v dsh 2>/dev/null)" "$(bash -lc 'command -v dsh' 2>/dev/null)" "$home/.npm-global/bin/dsh" "$home/.local/bin/dsh" \
                 "$home/.volta/bin/dsh" /usr/local/bin/dsh /usr/bin/dsh /opt/homebrew/bin/dsh $(ls -d "$home"/.nvm/versions/node/*/bin/dsh 2>/dev/null | sort -r); do
          if [ -n "$c" ] && [ -x "$c" ]; then found="$c"; break; fi
        done
        if [ -n "$found" ]; then
          echo "DSH=$found"
          PATH="$(dirname "$found"):$PATH"
          echo "VERSION=$("$found" --version 2>/dev/null | head -n 1)"
        fi
        echo "NODE=$(PATH="$PATH" node --version 2>/dev/null || bash -lc 'node --version' 2>/dev/null)"
        """#
        let result = try await session.run(script, timeoutSeconds: 40)
        var probe = Probe(home: "")
        for line in result.stdout.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            switch parts[0] {
                case "HOME": probe.home = value
                case "DSH": probe.dshPath = value
                case "VERSION": probe.version = value.isEmpty ? nil : value
                case "NODE": probe.nodeVersion = value.isEmpty ? nil : value
                default: break
            }
        }
        guard !probe.home.isEmpty else { throw DshRemoteError.noHome }
        return probe
    }

    // MARK: - Starting dsh web

    struct Model: Sendable {
        var baseURL: String
        var model: String
        var key: String
    }

    /// Starts `dsh web` on the machine, or finds the one running with these files and this
    /// model. A different model (or key) restarts it; sessions are kept in its home and resume.
    static func ensureWeb(_ session: RemoteSSHSession, probe: Probe, model: Model) async throws -> Web {
        guard let dsh = probe.dshPath else { throw DshRemoteError.notInstalled }
        let root = root(home: probe.home)
        let quotedRoot = RemoteSSHSession.shellQuote(root)
        _ = try await session.run("umask 077; mkdir -p \(quotedRoot)/home && chmod 700 \(quotedRoot)", timeoutSeconds: 20)
        try await session.write(root + "/start.sh", data: Data(startScript.utf8), append: false)
        try await session.write(root + "/approvals.mjs", data: Data(approvalsPlugin.utf8), append: false)
        try await session.write(root + "/patch.yml", data: Data(patch(root: root, model: model).utf8), append: false)
        // Read by start.sh and deleted right away; only a dsh it starts keeps it, in its environment.
        try await session.write(root + "/key.tmp", data: Data(model.key.utf8), append: false)
        let fingerprint = fingerprint(model: model, dsh: dsh)
        let command = "bash \(quotedRoot)/start.sh \(RemoteSSHSession.shellQuote(dsh)) \(fingerprint)"
        let result = try await session.run(command, timeoutSeconds: 75)
        guard result.exitCode == 0, let line = result.stdout.split(separator: "\n").last(where: { $0.hasPrefix("{") }),
              let web = try? JSONDecoder().decode(Web.self, from: Data(line.utf8)) else {
            let detail = (result.stderr + "\n" + result.stdout).trimmingCharacters(in: .whitespacesAndNewlines)
            throw DshRemoteError.commandFailed(detail.isEmpty ? "exit \(result.exitCode)" : String(detail.suffix(600)))
        }
        return web
    }

    /// The `dsh web` another device started here, if it is still running. Nothing is started.
    static func runningWeb(_ session: RemoteSSHSession) async throws -> Web? {
        let script = #"""
        f="$HOME/.excalidrawz/dsh/web.json"; [ -s "$f" ] || exit 0
        pid=$(sed -n 's/.*"pid":\([0-9]*\).*/\1/p' "$f"); [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && cat "$f"
        """#
        let result = try await session.run(script, timeoutSeconds: 20)
        guard let line = result.stdout.split(separator: "\n").last(where: { $0.hasPrefix("{") }) else { return nil }
        return try? JSONDecoder().decode(Web.self, from: Data(line.utf8))
    }

    /// Same files, same model, same key → same `dsh web`. The key goes in only as a hash.
    static func fingerprint(model: Model, dsh: String) -> String {
        let text = [filesVersion, dsh, model.baseURL, model.model, model.key].joined(separator: "\n")
        return SHA256.hash(data: Data(text.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    static func patch(root: String, model: Model) -> String {
        func quoted(_ value: String) -> String {
            let data = (try? JSONSerialization.data(withJSONObject: [value], options: [.withoutEscapingSlashes])) ?? Data("[\"\"]".utf8)
            return String(String(decoding: data, as: UTF8.self).dropFirst().dropLast())
        }
        return """
        - insert:
            - id: excalidrawz-approvals
              name: \(quoted(root + "/approvals.mjs"))
        - id: agent-default-model
          config:
            provider: deepseek-official
            model: \(quoted(model.model))
        - id: llm-deepseek
          config:
            apiKeyEnv: DEEPSEEK_API_KEY
            baseURL: \(quoted(model.baseURL))
            models:
              - id: \(quoted(model.model))
        - id: permission
          config:
            presets:
              locked:
                sandbox: read-only
                approval: never
              read-only:
                sandbox: read-only
                approval: ask
              workspace-write:
                sandbox: workspace-write
                approval: ask
              danger-full-access:
                sandbox: danger-full-access
                approval: never
            defaultPreset: read-only

        """
    }

    // MARK: - Files

    /// start.sh <dsh> <fingerprint>. Prints web.json once `dsh web` answers.
    static let startScript = #"""
    #!/usr/bin/env bash
    root="$HOME/.excalidrawz/dsh"
    cd "$root" || exit 1
    umask 077
    dsh="$1"; fp="$2"
    alive() { [ -n "$1" ] && kill -0 "$1" 2>/dev/null; }
    field() { sed -n "s/.*\"$1\":\"\{0,1\}\([^\",}]*\).*/\1/p" web.json; }
    if [ -s web.json ]; then
      pid=$(field pid); old=$(field fp)
      if alive "$pid" && [ "$old" = "$fp" ]; then rm -f key.tmp; cat web.json; exit 0; fi
      if alive "$pid"; then
        kill -- "-$pid" 2>/dev/null || kill "$pid"
        for _ in 1 2 3 4 5 6 7 8 9 10; do alive "$pid" || break; sleep 0.5; done
        alive "$pid" && kill -9 "$pid"
      fi
      rm -f web.json
    fi
    [ -s key.tmp ] || { echo "no model key" >&2; exit 3; }
    key=$(cat key.tmp); rm -f key.tmp
    free() { ! (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }
    pick() { p=$1; while [ "$p" -lt $(($1 + 200)) ]; do if free "$p" && [ "$p" != "$2" ]; then echo "$p"; return; fi; p=$((p + 1)); done; }
    wp=$(pick 28791); bp=$(pick 28991 "$wp")
    [ -n "$wp" ] && [ -n "$bp" ] || { echo "no free port" >&2; exit 4; }
    bt=$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')
    launcher=""; command -v setsid >/dev/null 2>&1 && launcher="setsid"
    PATH="$(dirname "$dsh"):$PATH" DSH_HOME="$root/home" DEEPSEEK_API_KEY="$key" EXZ_BROKER_PORT="$bp" EXZ_BROKER_TOKEN="$bt" \
      nohup $launcher "$dsh" --profile web --patch "$root/patch.yml" --host 127.0.0.1 --port "$wp" --no-open > web.log 2>&1 < /dev/null &
    pid=$!
    unset key
    for _ in $(seq 1 120); do
      alive "$pid" || break
      token=$(grep -o "http://127\.0\.0\.1:$wp[^ ]*token=[^ &]*" web.log | head -n 1 | sed 's/.*token=//')
      if [ -n "$token" ] && ! free "$bp"; then
        printf '{"pid":%s,"fp":"%s","webPort":%s,"token":"%s","brokerPort":%s,"brokerToken":"%s"}\n' "$pid" "$fp" "$wp" "$token" "$bp" "$bt" > web.json
        cat web.json
        exit 0
      fi
      sleep 0.5
    done
    echo "dsh web did not start:" >&2
    tail -c 1500 web.log >&2
    alive "$pid" && kill "$pid"
    exit 5
    """#

    /// A first-party dsh plugin. Every approval and every question the Agent asks waits here
    /// instead of going to whichever client happens to be first in line, so each device connected
    /// to this machine can see it and the first answer counts. Devices reach it on loopback
    /// through their SSH tunnel.
    static let approvalsPlugin = #"""
    // ExcalidrawZ: holds each approval and question until a connected device answers it.
    import { createServer } from 'node:http'
    import { randomUUID, timingSafeEqual } from 'node:crypto'

    export const name = 'excalidrawz-approvals'

    const MAX_ARGS = 200

    export function apply(ctx) {
      const port = Number(process.env.EXZ_BROKER_PORT)
      const token = process.env.EXZ_BROKER_TOKEN ?? ''
      if (!port || !token) return
      const pending = new Map()
      const args = new Map()

      // The card on another device has no transcript: it shows the call from here.
      ctx.on('session/event', (_session, event) => {
        if (event?.type !== 'tool/call') return
        const data = event.data ?? {}
        if (typeof data.callId !== 'string') return
        args.set(data.callId, typeof data.arguments === 'string' ? data.arguments : JSON.stringify(data.arguments ?? {}))
        if (args.size > MAX_ARGS) args.delete(args.keys().next().value)
      })

      ctx.on('approval/request', (request) => new Promise((resolve) => {
        const id = randomUUID()
        const display = request.displayReason ?? {}
        const entry = {
          id,
          kind: 'approval',
          sessionId: request.agent?.id ?? '',
          toolName: request.toolName ?? '',
          callId: request.callId ?? null,
          arguments: request.callId ? args.get(request.callId) ?? null : null,
          reason: display.zh ?? display.en ?? request.reason ?? '',
          createdAt: Date.now(),
        }
        const settle = (outcome) => { if (pending.delete(id)) resolve(outcome) }
        pending.set(id, { entry, settle })
        request.signal?.addEventListener('abort', () => settle('cancelled'), { once: true })
      }), { prepend: true })

      ctx.on('user-questions/request', (request) => new Promise((resolve, reject) => {
        const id = randomUUID()
        const entry = {
          id,
          kind: 'question',
          sessionId: request.agent?.id ?? '',
          questions: JSON.parse(JSON.stringify(request.questions ?? [])),
          createdAt: Date.now(),
        }
        const settle = (answers) => {
          if (!pending.delete(id)) return
          if (answers === undefined) reject(new Error('the question was withdrawn'))
          else resolve({ answers })
        }
        pending.set(id, { entry, settle })
        request.signal?.addEventListener('abort', () => settle(undefined), { once: true })
      }), { prepend: true })

      const expected = Buffer.from(`Bearer ${token}`)
      const authorized = (header) => {
        const given = Buffer.from(header ?? '')
        return given.length === expected.length && timingSafeEqual(given, expected)
      }
      const reply = (res, status, body) => {
        res.writeHead(status, { 'content-type': 'application/json' })
        res.end(JSON.stringify(body))
      }

      const server = createServer((req, res) => {
        if (!authorized(req.headers.authorization)) return reply(res, 401, { ok: false })
        if (req.method === 'GET' && req.url === '/pending') {
          return reply(res, 200, { items: [...pending.values()].map((item) => item.entry) })
        }
        if (req.method === 'POST' && req.url === '/answer') {
          let body = ''
          req.on('data', (chunk) => { body += chunk; if (body.length > 262144) req.destroy() })
          req.on('end', () => {
            let answer
            try { answer = JSON.parse(body) } catch { return reply(res, 400, { ok: false }) }
            const item = pending.get(answer?.id)
            if (item === undefined) return reply(res, 404, { ok: false })
            if (item.entry.kind === 'question') {
              if (!Array.isArray(answer.answers)) return reply(res, 400, { ok: false })
              item.settle(answer.answers)
            } else {
              item.settle(answer.allow === true ? 'allowed-once' : 'rejected')
            }
            reply(res, 200, { ok: true })
          })
          return
        }
        reply(res, 404, { ok: false })
      })
      server.listen(port, '127.0.0.1')
      ctx.on('dispose', () => {
        server.close()
        for (const item of [...pending.values()]) item.settle(item.entry.kind === 'question' ? undefined : 'cancelled')
      })
    }
    """#
}
