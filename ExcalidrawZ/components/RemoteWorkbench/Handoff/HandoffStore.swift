//
//  HandoffStore.swift
//  ExcalidrawZ
//
//  在远程主机(dsh,以前的对话是 Claude Code)或云端(dsh)运行的对话,在 iPad 这边的管家:记录每个对话
//  跑在哪,盯着远程那轮的日志把每一步追加进对话,转发它的审批问题,断线了就退避重连
//  (远程那边的进程不受影响,日志从上次读到的位置接着读)。
//  记录存在 AgentData/<对话>/state/handoff.json,重启后接着盯。
//  以前从 iPad 本机迁过去的对话,记录里还带着当时的文件清单,只读不用。
//

#if os(iOS)
import Foundation
import Combine
import UIKit
import LLMCore
import Logging

@MainActor
final class HandoffStore: ObservableObject {
    static let shared = HandoffStore()

    /// The iPad's link to the remote machine, for the strip above the composer.
    enum Link: Equatable {
        /// Reading the log as it grows.
        case live
        /// The last read failed; trying again. The remote turn keeps running meanwhile.
        case reconnecting(since: Date, reason: String)
        /// Nothing to watch (no turn running).
        case idle
    }

    @Published private(set) var records: [String: HandoffRecord] = [:]
    @Published private(set) var links: [String: Link] = [:]
    @Published private(set) var approvals: [RemoteApproval] = []
    /// What the cloud Agent is asking, waiting for an answer.
    @Published private(set) var questions: [RemoteQuestion] = []
    /// The model Claude Code reported for a conversation's session.
    @Published private(set) var models: [String: String] = [:]

    private weak var llmState: LLMStateObject?
    private var monitors: [String: Task<Void, Never>] = [:]
    private var readers: [String: ClaudeStreamReader] = [:]
    private var loaded = false
    private var observers: Set<AnyCancellable> = []
    private let logger = Logger(label: "HandoffStore")

    static let indexKey = "RemoteWorkbench.handoffConversationIDs"
    static let fileName = "handoff.json"

    private init() {
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.kickMonitors() }
            .store(in: &observers)
    }

    func attach(llmState: LLMStateObject) {
        self.llmState = llmState
        guard !loaded else { return }
        loaded = true
        load()
    }

    // MARK: - Records

    func record(for conversationID: String?) -> HandoffRecord? {
        guard let conversationID else { return nil }
        return records[conversationID]
    }

    func location(for conversationID: String?) -> WorkbenchRunLocation {
        guard let record = record(for: conversationID), record.status != .pulledBack else { return .local }
        return .remote(record)
    }

    func isRemote(_ conversationID: String?) -> Bool { location(for: conversationID).isRemote }

    func isTurnActive(_ conversationID: String?) -> Bool {
        guard case .remote(let record) = location(for: conversationID) else { return false }
        return record.isTurnActive
    }

    func link(for conversationID: String?) -> Link {
        guard let conversationID else { return .idle }
        return links[conversationID] ?? .idle
    }

    func approvals(for conversationID: String?) -> [RemoteApproval] {
        approvals.filter { $0.conversationID == conversationID }
    }

    func questions(for conversationID: String?) -> [RemoteQuestion] {
        questions.filter { $0.conversationID == conversationID }
    }

    /// The model a conversation's turns run on: the cloud's for a synced task, Settings › Model's
    /// for a host's dsh, the one Claude Code reported for a remote machine; nil before anything said.
    func modelName(for conversationID: String?) -> String? {
        guard case .remote(let record) = location(for: conversationID) else { return nil }
        if let cloud = record.cloud { return CloudHub.shared.modelName(forWorkspace: cloud.workspaceID) }
        if record.dsh != nil { return ModelSettings.shared.trimmedModel }
        return models[record.conversationID]
    }

    /// A task of a drive this device no longer has: it can be read, not worked on.
    func isReadOnly(_ record: HandoffRecord?) -> Bool {
        guard let cloud = record?.cloud, record?.status != .pulledBack else { return false }
        return CloudSettings.shared.drive(forWorkspace: cloud.workspaceID) == nil
    }

    /// How the next turn's approvals go, from the composer's mode: Ask (app-wide) reads
    /// only, Agent Auto (this conversation) lets everything through, Agent forwards.
    func permission(for conversationID: String?, autoForNew: Bool = false) -> HandoffRecord.Permission {
        if AIChatPreferences.shared.interactionMode == .ask { return .ask }
        let auto = conversationID.map { llmState?.isAutoApproving($0) == true } ?? autoForNew
        return auto ? .bypass : .forward
    }

    /// The host's folder name under /remote, for paths the rows can open.
    func mountName(for record: HandoffRecord) -> String? {
        RemoteHostStore.shared.mountNames()[record.hostID]
    }

    nonisolated private static func fileURL(for conversationID: String) -> URL {
        AgentDataStore.shared.stateDirectory(for: conversationID).appendingPathComponent(fileName)
    }

    private func load() {
        let ids = UserDefaults.standard.stringArray(forKey: Self.indexKey) ?? []
        for id in ids {
            guard let data = try? Data(contentsOf: Self.fileURL(for: id)),
                  var record = try? JSONDecoder().decode(HandoffRecord.self, from: data),
                  record.version == HandoffRecord.currentVersion else { continue }
            // Interrupted while connecting a synced task: nothing was lost, it can just carry on.
            if record.status == .migrating, record.cloud != nil, record.cloud?.movedFromDevice != true {
                record.status = .idle
            }
            // Interrupted while setting up: nothing ran on the remote machine yet.
            if record.status == .migrating {
                record.status = .failed
                record.lastError = String(localizable: .handoffErrorInterrupted)
            }
            records[id] = record
            if record.status == .running { startMonitor(id) }
        }
        if Set(ids) != Set(records.keys) {
            UserDefaults.standard.set(Array(records.keys), forKey: Self.indexKey)
        }
    }

    func save(_ record: HandoffRecord) {
        records[record.conversationID] = record
        var ids = UserDefaults.standard.stringArray(forKey: Self.indexKey) ?? []
        if !ids.contains(record.conversationID) {
            ids.append(record.conversationID)
            UserDefaults.standard.set(ids, forKey: Self.indexKey)
        }
        Task.detached(priority: .utility) { [record] in
            do {
                try await AgentDataStore.shared.prepareDirectories(for: record.conversationID)
                let data = try JSONEncoder().encode(record)
                try data.write(to: Self.fileURL(for: record.conversationID), options: .atomic)
            } catch {
                // The record stays in memory; losing it on disk only costs the badge after a relaunch.
            }
        }
    }

    /// Drops a conversation's record (the conversation was deleted, or the handoff given up).
    func forget(_ conversationID: String) {
        monitors[conversationID]?.cancel()
        monitors[conversationID] = nil
        readers[conversationID] = nil
        records[conversationID] = nil
        links[conversationID] = nil
        approvals.removeAll { $0.conversationID == conversationID }
        questions.removeAll { $0.conversationID == conversationID }
        var ids = UserDefaults.standard.stringArray(forKey: Self.indexKey) ?? []
        ids.removeAll { $0 == conversationID }
        UserDefaults.standard.set(ids, forKey: Self.indexKey)
        try? FileManager.default.removeItem(at: Self.fileURL(for: conversationID))
    }

    // MARK: - Starting

    /// A new conversation on a remote machine whose Claude Code is ready: its folder there and
    /// the record. Nothing runs until the first message.
    func startOnHost(_ host: RemoteHost, probe: ClaudeCodeRemote.Probe, conversationID: String) async throws {
        let session = try await RemoteConnectionManager.shared.connectedSession(for: host.id)
        try await ClaudeCodeRemote.ensureScripts(session, home: probe.home)
        let (dir, work) = try await ClaudeCodeRemote.prepareConversation(session, home: probe.home, conversationID: conversationID)
        save(HandoffRecord(
            conversationID: conversationID,
            hostID: host.id,
            hostName: host.name,
            remoteRoot: ClaudeCodeRemote.root(home: probe.home),
            conversationDir: dir,
            workDir: work,
            localFolder: nil,
            sessionID: UUID().uuidString.lowercased(),
            claudePath: probe.claudePath ?? "claude",
            claudeVersion: probe.version,
            permission: permission(for: conversationID),
            syncBack: false,
            status: .idle,
            sessionStarted: false,
            migratedAt: Date()
        ))
    }

    // MARK: - Turns

    /// Sends a message to the remote session: shown at once, started now or queued
    /// behind the running turn.
    func send(_ prompt: String, conversationID: String) {
        guard var record = records[conversationID], record.status != .pulledBack else { return }
        let message = ChatMessageContent(id: "remote-user-" + UUID().uuidString, role: .user, content: prompt)
        Task { await llmState?.appendExternalMessages([message], to: conversationID) }
        if record.isTurnActive {
            record.queued.append(prompt)
            save(record)
            return
        }
        Task {
            do {
                try await startTurn(prompt: prompt, conversationID: conversationID)
            } catch {
                fail(conversationID, error: error)
            }
        }
    }

    func removeQueued(at index: Int, conversationID: String) {
        guard var record = records[conversationID], record.queued.indices.contains(index) else { return }
        record.queued.remove(at: index)
        save(record)
    }

    private func startTurn(prompt: String, conversationID: String) async throws {
        guard var record = records[conversationID] else { return }
        if record.cloud != nil {
            try await sendCloudTurn(prompt: prompt, conversationID: conversationID)
            return
        }
        if record.dsh != nil {
            try await startHostTurn(prompt: prompt, conversationID: conversationID)
            return
        }
        let session = try await RemoteConnectionManager.shared.connectedSession(for: record.hostID)
        let turn = record.turn + 1
        // The mode picked in the composer now decides this turn's approvals.
        record.permission = permission(for: conversationID)
        let pid = try await ClaudeCodeRemote.startTurn(session, record: record, turn: turn, prompt: prompt)
        record.turn = turn
        record.turnOffset = 0
        record.turnPID = pid
        record.turnStartedAt = Date()
        record.status = .running
        record.lastError = nil
        record.sessionStarted = true
        readers[conversationID] = ClaudeStreamReader()
        save(record)
        startMonitor(conversationID)
    }

    /// Stops the running turn; what it did so far stays in the transcript.
    func stop(_ conversationID: String) {
        guard var record = records[conversationID], record.isTurnActive else { return }
        record.queued.removeAll()
        save(record)
        Task {
            if let cloud = record.cloud {
                await stopCloudTurn(cloud)
            } else if record.dsh != nil {
                await stopHostTurn(record)
            } else if let session = try? await RemoteConnectionManager.shared.connectedSession(for: record.hostID) {
                try? await ClaudeCodeRemote.stopTurn(session, record: record, turn: record.turn)
            }
            guard var current = records[conversationID], current.status == .running else { return }
            current.status = .idle
            save(current)
            approvals.removeAll { $0.conversationID == conversationID }
            links[conversationID] = .idle
        }
    }

    /// After a failed turn: carry on in the same session.
    func retry(_ conversationID: String) {
        guard let record = records[conversationID], record.status == .failed else { return }
        if !record.sessionStarted {
            // Nothing ever ran: there is no session to resume; the next message starts one.
            return
        }
        Task {
            do {
                try await startTurn(prompt: "Continue the task from where it stopped.", conversationID: conversationID)
            } catch {
                fail(conversationID, error: error)
            }
        }
    }

    private func fail(_ conversationID: String, error: Error) {
        guard var record = records[conversationID] else { return }
        record.status = .failed
        record.lastError = (error as? CloudError)?.message ?? RemoteSSHSession.describe(error)
        save(record)
        links[conversationID] = .idle
    }

    // MARK: - Approvals

    func answer(_ approval: RemoteApproval, allow: Bool) {
        guard let record = records[approval.conversationID] else { return }
        approvals.removeAll { $0.id == approval.id }
        Task {
            do {
                if let cloud = record.cloud {
                    try await answerCloud(approval, cloud: cloud, allow: allow)
                    return
                }
                if record.dsh != nil {
                    try await answerHost(approval, record: record, allow: allow)
                    return
                }
                let session = try await RemoteConnectionManager.shared.connectedSession(for: record.hostID)
                try await ClaudeCodeRemote.answerApproval(session, record: record, id: approval.id, allow: allow)
            } catch {
                // The next poll lists it again, so the card comes back and the user can retry.
                logger.warning("Could not answer approval \(approval.id): \(error)")
            }
        }
    }

    func answer(_ question: RemoteQuestion, answers: [RemoteQuestion.Answer]) {
        guard let record = records[question.conversationID], record.cloud != nil || record.dsh != nil else { return }
        questions.removeAll { $0.id == question.id }
        Task {
            do {
                if let cloud = record.cloud {
                    try await answerCloud(question, cloud: cloud, answers: answers)
                } else {
                    try await answerHost(question, record: record, answers: answers)
                }
            } catch {
                // The next poll lists it again, so the card comes back and the user can retry.
                logger.warning("Could not answer question \(question.id): \(error)")
            }
        }
    }

    // MARK: - Cloud support

    func insertExternalConversation(id: String, title: String) async throws {
        try await llmState?.insertConversation(Conversation(
            id: id,
            type: .regular,
            agentConfig: ExcalidrawAgentConfig.defaultConfig(),
            title: title
        ))
    }

    func appendToConversation(_ messages: [ChatMessageContent], _ conversationID: String) async {
        await llmState?.appendExternalMessages(messages, to: conversationID)
    }

    func replaceConversationMessages(_ messages: [ChatMessage], _ conversationID: String) async {
        await llmState?.replaceExternalMessages(messages, in: conversationID)
    }

    func conversation(_ id: String) -> Conversation? {
        llmState?.getConversation(by: id)
    }

    func setQuestions(_ pending: [RemoteQuestion], for conversationID: String) {
        let others = questions.filter { $0.conversationID != conversationID }
        if questions.filter({ $0.conversationID == conversationID }) != pending {
            questions = others + pending
        }
    }

    func setApprovals(_ pending: [RemoteApproval], for conversationID: String) {
        let others = approvals.filter { $0.conversationID != conversationID }
        if approvals.filter({ $0.conversationID == conversationID }) != pending {
            approvals = others + pending
        }
    }

    func logCloudFailure(_ message: String) {
        logger.warning("\(message)")
    }

    // MARK: - Monitoring

    func startMonitor(_ conversationID: String) {
        guard monitors[conversationID] == nil else { return }
        if readers[conversationID] == nil { readers[conversationID] = ClaudeStreamReader() }
        monitors[conversationID] = Task { [weak self] in
            await self?.monitor(conversationID)
        }
    }

    /// The app is active again: let every watcher try at once instead of finishing its wait.
    private func kickMonitors() {
        for id in Array(monitors.keys) {
            monitors[id]?.cancel()
            monitors[id] = nil
            if records[id]?.status == .running { startMonitor(id) }
        }
    }

    private static let pollSeconds: Double = 1.5
    private static let maxBackoffSeconds: Double = 30

    private func monitor(_ conversationID: String) async {
        var backoff: Double = 2
        var reconnectingSince: Date?
        while !Task.isCancelled {
            guard let record = records[conversationID], record.status == .running else { break }
            do {
                if record.cloud != nil {
                    try await pollCloud(conversationID)
                } else if record.dsh != nil {
                    try await pollHost(conversationID)
                } else {
                    let session = try await RemoteConnectionManager.shared.connectedSession(for: record.hostID)
                    try await poll(session, conversationID: conversationID)
                }
                if reconnectingSince != nil { reconnectingSince = nil }
                links[conversationID] = .live
                backoff = 2
                try await Task.sleep(nanoseconds: UInt64(Self.pollSeconds * 1_000_000_000))
            } catch is CancellationError {
                break
            } catch {
                let since = reconnectingSince ?? Date()
                reconnectingSince = since
                links[conversationID] = .reconnecting(since: since, reason: RemoteSSHSession.describe(error))
                try? await Task.sleep(nanoseconds: UInt64(backoff * 1_000_000_000))
                backoff = min(Self.maxBackoffSeconds, backoff * 2)
            }
        }
        if records[conversationID]?.status != .running { links[conversationID] = .idle }
        monitors[conversationID] = nil
    }

    /// One round: new log lines into the transcript, open questions into cards, and the
    /// turn's end once its exit code is there.
    private func poll(_ session: RemoteSSHSession, conversationID: String) async throws {
        guard var record = records[conversationID], record.status == .running else { return }
        let chunk = try await ClaudeCodeRemote.readLog(session, path: record.logPath(turn: record.turn), offset: record.turnOffset)
        if !chunk.isEmpty {
            record.turnOffset += Int64(chunk.count)
            var reader = readers[conversationID] ?? ClaudeStreamReader()
            let lines = reader.lines(appending: chunk)
            readers[conversationID] = reader
            try await apply(lines, to: &record)
            save(record)
            // Keep reading while there is more; questions and the exit can wait a round.
            if chunk.count >= 512 * 1024 { return }
        }
        guard records[conversationID]?.status == .running else { return }

        var pending = try await ClaudeCodeRemote.pendingApprovals(session, record: record)
        // Switched to Agent Auto while the turn waits: let its questions through, as on the iPad.
        if permission(for: conversationID) == .bypass, !pending.isEmpty {
            for approval in pending {
                try await ClaudeCodeRemote.answerApproval(session, record: record, id: approval.id, allow: true)
            }
            pending = []
        }
        let others = approvals.filter { $0.conversationID != conversationID }
        if approvals.filter({ $0.conversationID == conversationID }) != pending {
            approvals = others + pending
        }

        let state = try await ClaudeCodeRemote.turnState(session, record: record, turn: record.turn)
        if let code = state.exitCode {
            // Whatever is left in the log, then the end.
            let tail = try await ClaudeCodeRemote.readLog(session, path: record.logPath(turn: record.turn), offset: record.turnOffset)
            if !tail.isEmpty {
                record.turnOffset += Int64(tail.count)
                var reader = readers[conversationID] ?? ClaudeStreamReader()
                var lines = reader.lines(appending: tail)
                if let rest = reader.flush() { lines.append(rest) }
                readers[conversationID] = reader
                try await apply(lines, to: &record)
            }
            try await finishTurn(session, record: &record, exitCode: code, stderr: state.stderrTail)
        } else if !state.alive, record.turnStartedAt.map({ Date().timeIntervalSince($0) > 20 }) == true {
            // No process and no exit code: the machine rebooted or killed it.
            record.status = .failed
            record.lastError = String(localizable: .handoffErrorProcessGone)
            approvals.removeAll { $0.conversationID == conversationID }
            save(record)
        }
    }

    private func apply(_ lines: [String], to record: inout HandoffRecord) async throws {
        guard let llmState else { return }
        let mount = mountName(for: record)
        var messages: [ChatMessageContent] = []
        for line in lines {
            guard let event = ClaudeStream.parse(line: line, mount: mount) else { continue }
            switch event {
                case .initSession(let id, let version, let model):
                    if record.sessionID != id { record.sessionID = id }
                    if let version { record.claudeVersion = version }
                    if let model { models[record.conversationID] = model }
                case .message(let content):
                    messages.append(content)
                case .result(let isError, let text, let cost, _):
                    if let cost { record.costUSD = cost }
                    if isError {
                        record.lastError = text.isEmpty ? String(localizable: .handoffErrorTurnFailed) : text
                    }
                case .apiError(let text):
                    record.lastError = text
                case .ignored:
                    break
            }
        }
        if !messages.isEmpty {
            await llmState.appendExternalMessages(messages, to: record.conversationID)
        }
    }

    private func finishTurn(_ session: RemoteSSHSession, record: inout HandoffRecord, exitCode: Int, stderr: String) async throws {
        approvals.removeAll { $0.conversationID == record.conversationID }
        if exitCode != 0 || record.lastError != nil {
            record.status = .failed
            if record.lastError == nil {
                let detail = stderr.split(separator: "\n").last.map(String.init) ?? ""
                record.lastError = detail.isEmpty
                    ? String(localizable: .handoffErrorExit(String(exitCode)))
                    : detail
            }
            save(record)
            return
        }
        record.status = .idle
        record.turnPID = nil
        save(record)
        if !record.queued.isEmpty {
            let next = record.queued.removeFirst()
            save(record)
            try await startTurn(prompt: next, conversationID: record.conversationID)
        }
    }
}
#endif
