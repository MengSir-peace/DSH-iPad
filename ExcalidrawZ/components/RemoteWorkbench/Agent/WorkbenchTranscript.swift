//
//  WorkbenchTranscript.swift
//  ExcalidrawZ
//
//  把会话里的消息整理成工作台对话的行:用户消息(带引用的文件)、Agent 的文字、
//  工具行(调用和结果合成一行,右边是结果摘要)、ssh_exec 的命令输出卡片、错误。
//  只读消息,不做任何视图。
//

import Foundation
import LLMCore

enum WorkbenchChatItem: Identifiable {
    case user(id: String, text: String, mentions: [String])
    case text(id: String, text: String)
    case tool(WorkbenchToolItem)
    case output(WorkbenchOutputItem)
    case notice(id: String, text: String)
    case error(id: String, text: String)

    var id: String {
        switch self {
            case .user(let id, _, _), .text(let id, _), .notice(let id, _), .error(let id, _): return id
            case .tool(let item): return "tool:" + item.id
            case .output(let item): return "output:" + item.id
        }
    }

    /// Changes whenever the row's visible content grows, for following the stream.
    var growthKey: Int {
        switch self {
            case .user(_, let text, _), .text(_, let text), .notice(_, let text), .error(_, let text): return text.count
            case .tool(let item): return item.state.hashValue &+ (item.summary?.count ?? 0)
            case .output(let item): return item.body.count
        }
    }
}

struct WorkbenchToolItem: Identifiable {
    enum State: Hashable {
        case running, done, failed, denied, stopped
    }

    let id: String
    let name: String
    let subject: String?
    let state: State
    /// Right-hand summary: "41 行", "exit 0", "已拒绝".
    let summary: String?
    /// A file the row can open as a tab (`/remote/…`).
    let openPath: String?
    /// Ran without asking because the conversation was in Agent Auto.
    var isAutoApproved = false
    /// Ran by Claude Code on this remote machine (a handed-over conversation).
    var remoteHost: String? = nil
}

struct WorkbenchOutputItem: Identifiable {
    let id: String
    let title: String
    let exitCode: Int?
    let body: String
}

/// A transcript row: a message item, or the handoff card and divider placed where the
/// conversation moved to a remote machine.
/// A question and what came back for it, up to the next question.
struct WorkbenchTurn: Equatable {
    let questionID: String
    /// The turn's last row; its action bar goes right after it.
    let lastItemID: String
    /// The agent's text in the turn, as typed (Markdown), for copying.
    let replyText: String
}

enum WorkbenchTranscriptRow: Identifiable {
    case item(WorkbenchChatItem)
    case handoffCard(HandoffRecord)
    case handoffDivider(String)
    /// Over the card of a synced task: where what's above it happened.
    case handoffAbove(String)
    /// Copy under a finished turn.
    case turnActions(WorkbenchTurn)

    var id: String {
        switch self {
            case .item(let item): return item.id
            case .handoffCard: return "handoff-card"
            case .handoffDivider: return "handoff-divider"
            case .handoffAbove: return "handoff-above"
            case .turnActions(let turn): return "turn-actions:" + turn.questionID
        }
    }
}

enum WorkbenchTranscript {
    /// Items with the handoff card before the first row the remote machine produced
    /// (or at the end while nothing came back yet), and a divider after the card, for a
    /// conversation an older build moved there from the iPad's own Agent. One that started
    /// remotely (or a synced task this App never moved) reads straight through.
    static func rows(_ items: [WorkbenchChatItem], record: HandoffRecord?, dividerText: String, aboveText: String? = nil) -> [WorkbenchTranscriptRow] {
        guard let record, record.dsh == nil else { return items.map { .item($0) } }
        if let cloud = record.cloud, cloud.movedFromDevice != true, cloud.handedOverAt == nil {
            return items.map { .item($0) }
        }
        if record.cloud == nil, items.first.map(isRemoteItem) ?? (record.status != .migrating && record.status != .failed) {
            return items.map { .item($0) }
        }
        let firstRemote = items.firstIndex(where: isRemoteItem) ?? items.count
        var rows: [WorkbenchTranscriptRow] = items[..<firstRemote].map { .item($0) }
        if let aboveText, firstRemote > 0 { rows.append(.handoffAbove(aboveText)) }
        rows.append(.handoffCard(record))
        if firstRemote < items.count {
            rows.append(.handoffDivider(dividerText))
            rows += items[firstRemote...].map { .item($0) }
        }
        return rows
    }

    /// The turns in order. Rows before the first question (none in practice) belong
    /// to no turn.
    static func turns(_ items: [WorkbenchChatItem]) -> [WorkbenchTurn] {
        var turns: [WorkbenchTurn] = []
        var question: String?
        var last = ""
        var texts: [String] = []
        func close() {
            if let question { turns.append(WorkbenchTurn(questionID: question, lastItemID: last, replyText: texts.joined(separator: "\n\n"))) }
        }
        for item in items {
            if case .user(let id, _, _) = item {
                close()
                question = id
                texts = []
            } else if case .text(_, let text) = item {
                texts.append(text)
            }
            last = item.id
        }
        close()
        return turns
    }

    /// Puts each listed turn's action bar after its last row.
    static func decorate(_ rows: [WorkbenchTranscriptRow], actionsFor turns: [WorkbenchTurn]) -> [WorkbenchTranscriptRow] {
        let byLastItem = Dictionary(turns.map { ($0.lastItemID, $0) }, uniquingKeysWith: { first, _ in first })
        var result: [WorkbenchTranscriptRow] = []
        for row in rows {
            result.append(row)
            if case .item(let item) = row, let turn = byLastItem[item.id] {
                result.append(.turnActions(turn))
            }
        }
        return result
    }

    /// Rows that came from the remote session: messages by their id, tool rows by the
    /// host tag their message gave them.
    static func isRemoteItem(_ item: WorkbenchChatItem) -> Bool {
        switch item {
            case .tool(let tool): return tool.remoteHost != nil
            default: return ClaudeStream.isRemoteMessage(item.id) && !ClaudeStream.ranOnComputer(item.id)
        }
    }

    static func items(
        from messages: [ChatMessage],
        isRunning: Bool,
        autoApproved: (String) -> Bool = { _ in false },
        remoteHost: String? = nil
    ) -> [WorkbenchChatItem] {
        var results: [String: String] = [:]
        for message in messages {
            if case .content(let content) = message, content.role == .tool, let callID = content.toolCallId {
                results[callID] = content.content ?? ""
            }
        }

        var items: [WorkbenchChatItem] = []
        for group in groupMessages(messages) {
            switch group {
                case .user(let content):
                    let split = WorkbenchAgentController.splitMentions(content.content ?? "")
                    items.append(.user(id: content.id, text: split.text, mentions: split.paths))
                case .assistantRound(_, let roundMessages):
                    for message in roundMessages {
                        switch message {
                            case .content(let content) where content.role == .assistant:
                                appendAssistant(content, results: results, isRunning: isRunning, autoApproved: autoApproved, remoteHost: remoteHost, to: &items)
                            case .error(let id, let text):
                                items.append(.error(id: id.uuidString, text: text))
                            default:
                                break
                        }
                    }
                case .loading:
                    break
                case .error(let id, let text):
                    items.append(.error(id: id.uuidString, text: text))
                case .compactSummary(let content):
                    items.append(.notice(id: content.id, text: String(localizable: .workbenchAgentCompacted)))
            }
        }
        return items
    }

    private static func appendAssistant(
        _ content: ChatMessageContent,
        results: [String: String],
        isRunning: Bool,
        autoApproved: (String) -> Bool,
        remoteHost: String?,
        to items: inout [WorkbenchChatItem]
    ) {
        if let text = content.content?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            items.append(.text(id: content.id, text: text))
        }
        for call in content.toolCalls ?? [] {
            if call.name == "final_answer" {
                let answer = parseFinalAnswerArgs(call.arguments).trimmingCharacters(in: .whitespacesAndNewlines)
                if !answer.isEmpty { items.append(.text(id: call.id, text: answer)) }
                continue
            }
            let result = results[call.id]
            let state = state(of: result, isRunning: isRunning)
            let arguments = decode(call.arguments)
            items.append(.tool(WorkbenchToolItem(
                id: call.id,
                name: call.name,
                subject: subject(of: call.name, arguments: arguments),
                state: state,
                summary: summary(of: call.name, result: result, state: state),
                openPath: state == .done ? openPath(of: call.name, arguments: arguments) : nil,
                isAutoApproved: autoApproved(call.id),
                remoteHost: ClaudeStream.isRemoteMessage(content.id) && !ClaudeStream.ranOnComputer(content.id) ? remoteHost : nil
            )))
            if call.name == "ssh_exec", state == .done, let result, let output = remoteOutput(result, id: call.id) {
                items.append(.output(output))
            }
        }
    }

    // MARK: Tool rows

    private static func state(of result: String?, isRunning: Bool) -> WorkbenchToolItem.State {
        guard let result else { return isRunning ? .running : .stopped }
        if result.hasPrefix("User denied execution of") { return .denied }
        if result.hasPrefix("Tool call cancelled") || result.hasPrefix("Not executed") { return .stopped }
        let head = result.prefix(80).lowercased()
        if head.hasPrefix("error") || head.hasPrefix("failed") || head.hasPrefix("permission denied") { return .failed }
        if exitedNonzero(result) { return .failed }
        return .done
    }

    /// dsh ends a failed command's output with "[exit code: 1]" without calling it an error.
    static func exitedNonzero(_ result: String) -> Bool {
        let marker = "[exit code: "
        for line in result.split(separator: "\n").suffix(4) where line.hasPrefix(marker) && line.hasSuffix("]") {
            return line.dropFirst(marker.count).dropLast() != "0"
        }
        return false
    }

    private static func decode(_ arguments: String) -> [String: Any] {
        guard let data = arguments.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return json
    }

    private static func subject(of name: String, arguments: [String: Any]) -> String? {
        func string(_ key: String) -> String? {
            (arguments[key] as? String)?.replacingOccurrences(of: "\n", with: " ")
        }
        switch name {
            case "ssh_exec":
                let parts = [string("host"), string("command")].compactMap { $0 }
                return parts.isEmpty ? nil : parts.joined(separator: " · ")
            case "bash":
                return string("command")
            case "sync_to_ipad":
                return (arguments["files"] as? [String])?.joined(separator: ", ")
            case "fs_glob", "fs_grep":
                let parts = [string("pattern"), string("path")].compactMap { $0 }
                return parts.isEmpty ? nil : parts.joined(separator: " · ")
            default:
                return string("path") ?? string("file_path") ?? string("query") ?? string("url")
        }
    }

    private static func summary(of name: String, result: String?, state: WorkbenchToolItem.State) -> String? {
        switch state {
            case .running: return nil
            case .denied: return String(localizable: .workbenchToolDenied)
            case .stopped: return String(localizable: .workbenchToolStopped)
            case .failed: return String(localizable: .workbenchToolFailed)
            case .done: break
        }
        guard let result else { return nil }
        switch name {
            case "ssh_exec":
                return exitCode(in: result).map { "exit \($0)" }
            case "fs_read":
                return String(localizable: .workbenchToolLines(String(lineCount(result))))
            case "fs_list", "fs_glob", "fs_grep":
                return String(localizable: .workbenchToolEntries(String(lineCount(result))))
            case "fs_write":
                return String(localizable: .workbenchToolWritten)
            case "fs_edit":
                return String(localizable: .workbenchToolEdited)
            case "sync_to_ipad":
                return String(localizable: .handoffToolSynced(String(lineCount(result))))
            default:
                return nil
        }
    }

    private static func lineCount(_ text: String) -> Int {
        text.split(separator: "\n", omittingEmptySubsequences: true).count
    }

    private static func openPath(of name: String, arguments: [String: Any]) -> String? {
        guard ["fs_read", "fs_write", "fs_edit"].contains(name),
              let path = (arguments["path"] as? String) ?? (arguments["file_path"] as? String),
              path.hasPrefix("/remote/") else { return nil }
        return path
    }

    // MARK: Command output

    /// Parses ssh_exec's `<remote_output host=… exit_code=…>` block.
    static func remoteOutput(_ result: String, id: String) -> WorkbenchOutputItem? {
        guard result.hasPrefix("<remote_output") else { return nil }
        var lines = result.components(separatedBy: "\n")
        lines.removeFirst()
        let command = lines.first.map { $0.hasPrefix("$ ") ? $0 : "$ " + $0 } ?? "$"
        if !lines.isEmpty { lines.removeFirst() }
        var body: [String] = []
        for line in lines {
            if line == "</remote_output>" { break }
            if line == "[stdout]" { continue }
            body.append(line)
        }
        return WorkbenchOutputItem(id: id, title: command, exitCode: exitCode(in: result), body: body.joined(separator: "\n"))
    }

    private static func exitCode(in result: String) -> Int? {
        guard let range = result.range(of: "exit_code=\"") else { return nil }
        let digits = result[range.upperBound...].prefix { $0 == "-" || $0.isNumber }
        return Int(digits)
    }
}
