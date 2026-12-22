//
//  WorkbenchAgentController.swift
//  ExcalidrawZ
//
//  工作台 Agent 的输入和对话切换。对话不在 iPad 上跑:每个对话要么在一台远程主机的
//  Claude Code 上(HandoffStore),要么是云端文件夹里的任务(dsh);消息发给它们,
//  回来的步骤追加进对话。还没选好在哪里运行的新对话不能发送。
//
//  - 工作台记住自己最后一个会话,重启后接着用;
//  - 「Agent / Agent Auto / Ask」决定远程那一轮怎么审批(Auto 只管当前这个对话);
//  - 「发给 Agent」把文件作为引用附在消息后面,而不是改写输入框;
//  - 以前 iPad 本机 Agent 的对话只能看。
//

import SwiftUI
import Logging
import LLMCore

/// A file the user attached with "发给 Agent", by the path the agent sees.
struct WorkbenchMention: Identifiable, Hashable {
    var id: String { path }
    let name: String
    /// `/remote/<host>/…`, or a synced folder's path.
    let path: String
}

/// The composer's mode menu. Auto is Agent that grants every approval itself,
/// for the open conversation only.
enum WorkbenchAgentMode: CaseIterable {
    case agent, auto, ask

    /// Shift-Tab order.
    var next: WorkbenchAgentMode {
        switch self {
            case .agent: return .auto
            case .auto: return .ask
            case .ask: return .agent
        }
    }
}

@MainActor
final class WorkbenchAgentController: ObservableObject {
    @Published var draft = ""
    @Published private(set) var mentions: [WorkbenchMention] = []
    /// Bumped to move focus into the composer.
    @Published private(set) var focusRequest = 0
    /// The workbench's own conversations, newest first.
    @Published private(set) var historyIDs: [String] = UserDefaults.standard.stringArray(forKey: historyKey) ?? []
    /// "Agent Auto" picked while no conversation is open; the next conversation takes it.
    @Published private(set) var autoForNewConversation = false
    /// The conversation on screen; nil for a new one that hasn't picked where it runs.
    @Published private(set) var conversationID: String?

    private weak var llmState: LLMStateObject?
    private weak var workbench: RemoteWorkbenchState?

    private static let conversationKey = "RemoteWorkbench.conversationID"
    private static let historyKey = "RemoteWorkbench.conversationIDs"
    private let logger = Logger(label: "WorkbenchAgentController")

    /// Mentions are appended to the message as lines starting with this marker,
    /// so the transcript can show them as chips again.
    nonisolated static let mentionPrefix = "@"

    func attach(llmState: LLMStateObject, workbench: RemoteWorkbenchState) {
        let isFirst = self.llmState == nil
        self.llmState = llmState
        self.workbench = workbench
        HandoffStore.shared.attach(llmState: llmState)
        WorkbenchHandoffFlow.shared.attach(controller: self)
        if isFirst { restoreConversation() }
    }

    /// Where the open conversation's turns run.
    var runLocation: WorkbenchRunLocation { HandoffStore.shared.location(for: conversationID) }
    var isRemote: Bool { runLocation.isRemote }

    /// A conversation from before turns ran elsewhere, or one whose remote session was
    /// given up: it can be read, not carried on.
    var isReadOnlyHistory: Bool {
        guard let id = conversationID, !isRemote else { return false }
        return llmState?.getConversation(by: id)?.messages.isEmpty == false
    }

    /// A new empty conversation for a remote session to fill, opened at once.
    func makeConversation(id: String = UUID().uuidString) async throws -> String {
        guard let llmState else { throw CancellationError() }
        try await llmState.insertConversation(Conversation(
            id: id,
            type: .regular,
            agentConfig: ExcalidrawAgentConfig.defaultConfig(),
            title: "New conversation"
        ))
        // Agent Auto picked while nothing was open belongs to this conversation now.
        if autoForNewConversation {
            llmState.setAutoApprove(true, conversationID: id)
        }
        remember(id)
        showConversation(id)
        return id
    }

    // MARK: - Mode

    var mode: WorkbenchAgentMode {
        if AIChatPreferences.shared.interactionMode == .ask { return .ask }
        guard let id = conversationID else { return autoForNewConversation ? .auto : .agent }
        return llmState?.isAutoApproving(id) == true ? .auto : .agent
    }

    /// From the menu, the approval card or Shift-Tab; Auto turns on without asking.
    /// Ask stays the app-wide preference it always was; Auto belongs to the open conversation.
    func choose(_ mode: WorkbenchAgentMode) {
        AIChatPreferences.shared.interactionMode = mode == .ask ? .ask : .agent
        if let id = conversationID, let llmState {
            llmState.setAutoApprove(mode == .auto, conversationID: id)
        } else {
            autoForNewConversation = mode == .auto
        }
    }

    // MARK: - Composer actions

    /// A file from the tree (`/remote/<host>/<path>`). A conversation already running on a
    /// machine can only use that machine's files; it gets them by their real path when sent.
    func mention(_ mention: WorkbenchMention) {
        if let record = HandoffStore.shared.record(for: conversationID), HandoffStore.shared.isRemote(conversationID) {
            let onThisHost = record.cloud == nil && Self.hostPath(mention.path, record: record) != nil
            guard onThisHost else {
                workbench?.alert = WorkbenchAlert(title: mention.name, message: String(localizable: .agentMentionOtherMachine(record.hostName)))
                return
            }
        }
        if !mentions.contains(mention) { mentions.append(mention) }
        focusRequest += 1
    }

    /// `/remote/<record's host>/home/u/a.md` → `/home/u/a.md`; nil for anything else.
    private static func hostPath(_ path: String, record: HandoffRecord) -> String? {
        guard let mount = HandoffStore.shared.mountName(for: record) else { return nil }
        let prefix = "/remote/" + mount
        guard path.hasPrefix(prefix + "/") else { return nil }
        return String(path.dropFirst(prefix.count))
    }

    /// A synced file, by its path, for a task that works in that folder; other conversations
    /// can't reach it.
    func mention(_ ref: SyncedFileRef) {
        guard HandoffStore.shared.record(for: conversationID)?.cloud?.workspaceID == ref.workspaceID else {
            workbench?.alert = WorkbenchAlert(title: ref.node.name, message: String(localizable: .cloudMentionOtherFolder(ref.folderName)))
            return
        }
        mention(WorkbenchMention(name: ref.node.name, path: ref.node.path))
    }

    func removeMention(_ mention: WorkbenchMention) {
        mentions.removeAll { $0 == mention }
    }

    func focusComposer(with text: String? = nil) {
        if let text { draft = text }
        focusRequest += 1
    }

    var canSend: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !mentions.isEmpty
    }

    /// Sends the composer's text with its mentions to where the conversation runs (queued
    /// there while a turn runs). With nowhere picked yet, it asks where first and keeps the text;
    /// with only one drive to go to, it goes there and is sent once the task is up.
    func send() {
        guard canSend else { return }
        guard let id = conversationID, HandoffStore.shared.isRemote(id) else {
            let flow = WorkbenchHandoffFlow.shared
            if conversationID == nil, let workspace = flow.onlyPlace {
                flow.newCloudTask(workspaceID: workspace.id, sendingDraft: true)
            } else {
                flow.showLocationMenu()
            }
            return
        }
        // Claude Code on the machine knows the file by its own path.
        let record = HandoffStore.shared.record(for: id)
        let sent = mentions.map { mention in
            record.flatMap { Self.hostPath(mention.path, record: $0) }.map { WorkbenchMention(name: mention.name, path: $0) } ?? mention
        }
        let prompt = Self.compose(draft.trimmingCharacters(in: .whitespacesAndNewlines), mentions: sent)
        draft = ""
        mentions = []
        HandoffStore.shared.send(prompt, conversationID: id)
    }

    func removeQueued(at index: Int) {
        guard let id = conversationID else { return }
        HandoffStore.shared.removeQueued(at: index, conversationID: id)
    }

    var isRunning: Bool {
        HandoffStore.shared.isTurnActive(conversationID)
    }

    func stop() {
        guard let id = conversationID else { return }
        HandoffStore.shared.stop(id)
    }

    /// The history list's conversations that still exist and have messages, latest first.
    func history(in llmState: LLMStateObject) -> [Conversation] {
        historyIDs.compactMap { llmState.getConversation(by: $0) }
            .filter { !$0.messages.isEmpty }
            .sorted { $0.lastChatAt > $1.lastChatAt }
    }

    func loadHistory() async {
        guard let llmState, llmState.conversations.value == nil else { return }
        await llmState.refreshConversations()
    }

    /// Shows a conversation that was just opened from the task list, or created (`isNew`): a new
    /// one keeps the Agent Auto picked before it existed, as `makeConversation` does.
    func showCloudConversation(_ id: String, isNew: Bool = false) {
        if isNew, autoForNewConversation {
            llmState?.setAutoApprove(true, conversationID: id)
        }
        remember(id)
        showConversation(id)
    }

    /// Switches to a conversation from the history; the composer keeps its draft.
    func openConversation(_ id: String) {
        guard id != conversationID else { return }
        showConversation(id)
    }

    /// A conversation can be deleted unless a remote turn is still running in it.
    func canDelete(_ id: String) -> Bool {
        !HandoffStore.shared.isTurnActive(id)
    }

    /// Deletes a conversation for good; deleting the open one leaves an empty pane.
    func deleteConversation(_ id: String) {
        guard let llmState, canDelete(id) else { return }
        if id == conversationID {
            showConversation(nil)
        }
        historyIDs.removeAll { $0 == id }
        UserDefaults.standard.set(historyIDs, forKey: Self.historyKey)
        HandoffStore.shared.forget(id)
        Task { [logger] in
            do {
                try await llmState.deleteConversation(id)
            } catch {
                logger.warning("Failed to delete conversation \(id): \(error)")
                // Show what is really stored.
                await llmState.refreshConversations()
            }
        }
    }

    /// Starts over with an empty conversation; the old one stays in the history.
    func newConversation() {
        showConversation(nil)
        draft = ""
        mentions = []
    }

    private func showConversation(_ id: String?) {
        conversationID = id
        if let id {
            UserDefaults.standard.set(id, forKey: Self.conversationKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.conversationKey)
        }
        // Auto is for one conversation; another one starts in Agent.
        autoForNewConversation = false
    }

    // MARK: - Helpers

    private func restoreConversation() {
        guard conversationID == nil,
              let saved = UserDefaults.standard.string(forKey: Self.conversationKey) else { return }
        Task { [weak self] in
            guard let llmState = self?.llmState else { return }
            if llmState.conversations.value == nil {
                await llmState.refreshConversations()
            }
            guard llmState.getConversation(by: saved) != nil,
                  self?.conversationID == nil else { return }
            self?.conversationID = saved
            // Conversations from before the history list existed.
            self?.remember(saved)
        }
    }

    private func remember(_ id: String) {
        guard !historyIDs.contains(id) else { return }
        historyIDs.insert(id, at: 0)
        UserDefaults.standard.set(historyIDs, forKey: Self.historyKey)
    }

    nonisolated static func compose(_ text: String, mentions: [WorkbenchMention]) -> String {
        guard !mentions.isEmpty else { return text }
        let lines = mentions.map { mentionPrefix + $0.path }
        return ([text].filter { !$0.isEmpty } + [lines.joined(separator: "\n")]).joined(separator: "\n\n")
    }

    /// Splits a stored user message back into its text and mentioned paths.
    nonisolated static func splitMentions(_ text: String) -> (text: String, paths: [String]) {
        var lines = text.components(separatedBy: "\n")
        var paths: [String] = []
        while let last = lines.last, last.hasPrefix(mentionPrefix + "/") {
            paths.insert(String(last.dropFirst(mentionPrefix.count)), at: 0)
            lines.removeLast()
        }
        guard !paths.isEmpty else { return (text, []) }
        return (lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines), paths)
    }
}
