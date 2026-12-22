//
//  DshTranscript.swift
//  ExcalidrawZ
//
//  Turns dsh session events into the chat messages the Agent pane already knows how to show.
//  Sequence numbers make it safe to see an event twice: a reconnect replays a snapshot.
//

#if os(iOS)
import Foundation
import LLMCore

/// Where a conversation stands in a dsh session's event log.
protocol DshSessionCursor {
    var sessionID: String { get }
    /// Highest session event already in the transcript.
    var lastSeq: Int { get set }
    /// Prompts this App sent. It shows them itself, so their events are skipped.
    var ownRequestIDs: [String] { get set }
    /// A `turn/end` arrived since the last prompt.
    var sawTurnEnd: Bool { get set }
}

/// A conversation's link to a dsh session in a synced workspace.
struct CloudBinding: Codable, Equatable, Sendable, DshSessionCursor {
    var workspaceID: String
    var workspacePath: String
    var sessionID: String
    /// Highest session event already in the transcript.
    var lastSeq: Int = -1
    /// Prompts this App sent. It shows them itself, so their events are skipped.
    var ownRequestIDs: [String] = []
    /// A `turn/end` arrived since the last prompt.
    var sawTurnEnd = false
    /// The conversation began on the iPad's own Agent (an older build) and moved here.
    var movedFromDevice: Bool?
    /// The opening prompt such a moved conversation still owes, sent with the next message.
    var heldOpening: String?
    /// Set once this App carried a task on in the cloud: where the transcript says so.
    var handedOverAt: Date?
    /// The permission preset last set on the session, and the sandbox it was set in (its web token):
    /// a new sandbox starts the session over at dsh's default.
    var preset: DshRemote.Preset?
    var presetToken: String?
}

enum DshTranscript {
    struct Update {
        var messages: [ChatMessageContent] = []
        var error: String?
    }

    static func displayName(for tool: String) -> String {
        switch tool {
            case "read": return "fs_read"
            case "write": return "fs_write"
            case "edit": return "fs_edit"
            case "glob": return "fs_glob"
            case "grep": return "fs_grep"
            default: return tool
        }
    }

    /// Every session event inside a follow frame, in order. Snapshots carry records; live frames
    /// carry one event. Assistant presentation frames have neither.
    static func events(in frame: [String: Any]) -> [[String: Any]] {
        if let records = (frame["records"] ?? (frame["page"] as? [String: Any])?["records"]) as? [[String: Any]] {
            return records.compactMap { $0["event"] as? [String: Any] }
        }
        if let nested = frame["event"] as? [String: Any] { return [nested] }
        if let nested = (frame["record"] as? [String: Any])?["event"] as? [String: Any] { return [nested] }
        return []
    }

    /// Applies follow frames to the binding and returns what the transcript gains.
    /// `onComputer`: read from the log while the folder was on the computer, so the rows
    /// don't claim to have run in the cloud.
    /// `mount`: a remote host's folder under /remote, so the rows can open the files a call names.
    static func apply<Cursor: DshSessionCursor>(frames: [[String: Any]], to binding: inout Cursor, onComputer: Bool = false, mount: String? = nil) -> Update {
        var update = Update()
        let prefix = onComputer ? ClaudeStream.computerPrefix : "remote-dsh-"
        for frame in frames {
            for event in events(in: frame) {
                guard let seq = event["seq"] as? Int, seq > binding.lastSeq else { continue }
                binding.lastSeq = seq
                let data = event["data"] as? [String: Any] ?? [:]
                switch event["type"] as? String {
                    case "user/message":
                        if let message = userMessage(data, id: id(prefix, binding.sessionID, seq), own: binding.ownRequestIDs) {
                            update.messages.append(message)
                        }
                    case "assistant/message":
                        if let message = assistantMessage(data, id: id(prefix, binding.sessionID, seq)) {
                            update.messages.append(message)
                        }
                    case "tool/call":
                        if let message = toolCall(data, id: id(prefix, binding.sessionID, seq), mount: mount) { update.messages.append(message) }
                    case "tool/result":
                        if let message = toolResult(data, id: id(prefix, binding.sessionID, seq)) { update.messages.append(message) }
                    case "turn/end":
                        binding.sawTurnEnd = true
                        let reason = data["reason"] as? [String: Any]
                        switch reason?["kind"] as? String {
                            case "error":
                                let failure = reason?["error"] as? [String: Any]
                                let message = failure?["message"] as? String ?? String(localizable: .handoffErrorTurnFailed)
                                if failure?["status"] as? Int == 402 || failure?["code"] as? String == "QUOTA" {
                                    update.error = String(localizable: .cloudErrorNoBalance(message))
                                } else {
                                    update.error = message
                                }
                            case "blocked":
                                update.error = String(localizable: .cloudErrorBlocked)
                            default:
                                update.error = nil
                        }
                    default:
                        break
                }
            }
        }
        return update
    }

    private static func id(_ prefix: String, _ session: String, _ seq: Int) -> String { "\(prefix)\(session.suffix(12))-\(seq)" }

    /// A session's main line got shorter than this transcript: both sides wrote turns, and the
    /// ones shown here went to a branch task. The transcript becomes the main line as it is now,
    /// read from the whole log, keeping only rows that never came from this session (an older
    /// on-device start). This App's own prompts show from the log from then on.
    static func rebuilt<Cursor: DshSessionCursor>(_ existing: [ChatMessage], log events: [[String: Any]], cursor binding: inout Cursor, onComputer: Bool) -> [ChatMessage] {
        let session = binding.sessionID.suffix(12)
        let fromSession = ["remote-dsh-\(session)-", "\(ClaudeStream.computerPrefix)\(session)-", "remote-user-"]
        let kept = existing.filter { message in !fromSession.contains { message.id.hasPrefix($0) } }
        binding.lastSeq = -1
        binding.ownRequestIDs = []
        let update = apply(frames: [["records": events.map { ["event": $0] }]], to: &binding, onComputer: onComputer)
        return kept + update.messages.map { .content($0) }
    }

    private static func text(_ content: Any?) -> String {
        guard let blocks = content as? [[String: Any]] else { return content as? String ?? "" }
        return blocks.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined(separator: "\n\n")
    }

    /// Only what a person typed: dsh also logs runtime context as user messages.
    private static func userMessage(_ data: [String: Any], id: String, own: [String]) -> ChatMessageContent? {
        guard let source = data["source"] as? [String: Any], source["kind"] as? String == "user" else { return nil }
        if let request = source["rpcId"] as? String, own.contains(request) { return nil }
        let body = text(data["content"])
        guard !body.isEmpty else { return nil }
        return ChatMessageContent(id: id, role: .user, content: body)
    }

    private static func assistantMessage(_ data: [String: Any], id: String) -> ChatMessageContent? {
        let message = data["message"] as? [String: Any] ?? [:]
        let body = text(message["content"])
        guard !body.isEmpty else { return nil }
        return ChatMessageContent(id: id, role: .assistant, content: body)
    }

    private static func toolCall(_ data: [String: Any], id: String, mount: String?) -> ChatMessageContent? {
        guard let call = data["callId"] as? String, let name = data["name"] as? String else { return nil }
        let raw = data["arguments"] as? String ?? "{}"
        let input = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] ?? [:]
        var shown = ClaudeStream.displayInput(input, mount: mount)
        shown["sandbox_permissions"] = nil
        shown["justification"] = nil
        let encoded = (try? JSONSerialization.data(withJSONObject: shown, options: [.sortedKeys])) ?? Data("{}".utf8)
        return ChatMessageContent(
            id: id,
            role: .assistant,
            content: nil,
            toolCalls: [ToolCall(id: call, name: displayName(for: name), arguments: String(decoding: encoded, as: UTF8.self))]
        )
    }

    private static func toolResult(_ data: [String: Any], id: String) -> ChatMessageContent? {
        let message = data["message"] as? [String: Any] ?? [:]
        guard let call = message["toolCallId"] as? String else { return nil }
        var body = text(message["content"])
        if message["isError"] as? Bool == true, !body.lowercased().hasPrefix("error") { body = "Error: " + body }
        return ChatMessageContent(id: id, role: .tool, content: body, toolCallId: call)
    }

    /// What an approval's reason says to a person. dsh words it around the permission it asks
    /// for ("允许本次操作使用 danger-full-access 权限：做测试"); only the Agent's own reason means
    /// anything here, and the card already shows what the call does.
    static func plainReason(_ reason: String) -> String? {
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.contains("danger-full-access") || trimmed.contains("workspace-write") else { return trimmed }
        guard let separator = trimmed.range(of: "：", options: .backwards) ?? trimmed.range(of: ": ", options: .backwards) else { return nil }
        let rest = trimmed[separator.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        return rest.isEmpty ? nil : rest
    }
}
#endif
