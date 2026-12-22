//
//  WorkbenchHandoffFlow.swift
//  ExcalidrawZ
//
//  新对话选在哪里运行:云端的同步文件夹(dsh),或一台远程主机。选主机之后:检查那台机器上的
//  dsh(没装就给出安装命令)→ 用设置 › 模型的地址和 Key 起 dsh web → 开新会话,第一条消息
//  起第一轮。以前的对话在 Claude Code 里跑,它的安装和登录步骤留着,新对话不再走。
//  只管流程和弹窗状态;远程操作在 DshRemote / ClaudeCodeRemote,记录和监控在 HandoffStore。
//

#if os(iOS)
import SwiftUI
import LLMCore

@MainActor
final class WorkbenchHandoffFlow: ObservableObject {
    static let shared = WorkbenchHandoffFlow()

    enum Step: Equatable {
        case none
        /// The capsule's menu: where a new conversation can run, or what a synced task can do.
        case location
        case pick
        case checking(UUID)
        case needsInstall(UUID, ClaudeCodeRemote.Probe)
        case installing(UUID, log: String)
        case installFailed(UUID, log: String)
        case needsLogin(UUID, ClaudeCodeRemote.Probe)
        /// No dsh on the machine (or a Node too old for it).
        case needsDsh(UUID, DshRemote.Probe)
        case failed(String)

        var hostID: UUID? {
            switch self {
                case .checking(let id), .installing(let id, _), .installFailed(let id, _): return id
                case .needsInstall(let id, _), .needsLogin(let id, _), .needsDsh(let id, _): return id
                default: return nil
            }
        }

        /// Shown in the fixed card (the picker is a popover).
        var isSheet: Bool {
            switch self {
                case .none, .pick, .location: return false
                default: return true
            }
        }
    }

    @Published var step: Step = .none
    @Published var apiKey = ""
    @Published var baseURL = ""
    /// The key field was filled from Settings › Model; the card says so.
    @Published private(set) var keyFromSettings = false
    /// The saved key did not pass the test request; the user may still go on with it.
    @Published private(set) var keyUnverified = false
    /// A remote operation (connect, install, copy) is in flight; the card can't be tapped away.
    @Published private(set) var isBusy = false
    @Published private(set) var errorText: String?

    private weak var controller: WorkbenchAgentController?
    private var task: Task<Void, Never>?
    private var continuing: Task<Void, Never>?

    func attach(controller: WorkbenchAgentController) {
        self.controller = controller
    }

    /// The popover under the capsule: its menu, or the machines to pick from.
    var showsPicker: Bool {
        get { step == .pick || step == .location }
        set { if !newValue, step == .pick || step == .location { step = .none } }
    }

    var showsSheet: Bool {
        get { step.isSheet }
        set { if !newValue, step.isSheet, !isBusy { cancel() } }
    }

    /// Where a new conversation runs when there is nothing to pick: no saved host and one
    /// connected drive. Nil while the menu has to ask.
    var onlyPlace: CloudWorkspace? {
        Self.onlyPlace(hostCount: RemoteHostStore.shared.hosts.count, workspaces: CloudHub.shared.workspaces)
    }

    /// Hidden or disconnected hosts still count: a new conversation can be started on them.
    nonisolated static func onlyPlace(hostCount: Int, workspaces: [CloudWorkspace]) -> CloudWorkspace? {
        guard hostCount == 0, workspaces.count == 1 else { return nil }
        return workspaces.first
    }

    // MARK: - Entry points

    /// The capsule was tapped, or a new conversation's first message waits for a place to run.
    func showLocationMenu() {
        guard step == .none, !isBusy else { return }
        errorText = nil
        step = .location
    }

    /// "在远程主机上运行": the saved machines.
    func startRemote() {
        errorText = nil
        step = .pick
    }

    func cancel() {
        task?.cancel()
        task = nil
        isBusy = false
        step = .none
    }

    /// Hosts the picker offers: saved ones; ones whose host key was never checked are shown but can't be picked.
    struct HostChoice: Identifiable {
        let host: RemoteHost
        let info: WorkbenchHostInfo
        let disabledReason: String?
        var id: UUID { host.id }
    }

    func hostChoices() -> [HostChoice] {
        RemoteHostStore.shared.hosts.map { host in
            let info = WorkbenchHostInfo.remote(host)
            var reason: String?
            if host.pinnedHostKey == nil {
                reason = String(localizable: .handoffHostNotTrusted)
            }
            return HostChoice(host: host, info: info, disabledReason: reason)
        }
    }

    // MARK: - Check, install, log in

    func pick(_ hostID: UUID) {
        check(hostID)
    }

    func check(_ hostID: UUID) {
        step = .checking(hostID)
        run {
            // Settings › Model first: without it there is nothing to start dsh with.
            _ = try DshHostBackend.currentModel()
            let probe = try await DshHostBackend.shared.probe(hostID: hostID)
            guard case .checking = self.step else { return }
            if !probe.isInstalled || probe.nodeTooOld {
                self.step = .needsDsh(hostID, probe)
            } else {
                try await self.start(hostID, probe: probe)
            }
        }
    }

    func install(_ hostID: UUID) {
        step = .installing(hostID, log: "")
        run {
            let session = try await RemoteConnectionManager.shared.connectedSession(for: hostID)
            let probe = try await ClaudeCodeRemote.probe(session)
            _ = try await ClaudeCodeRemote.startInstall(session, home: probe.home)
            while true {
                try await Task.sleep(nanoseconds: 2_000_000_000)
                let progress = try await ClaudeCodeRemote.installProgress(session, home: probe.home)
                guard case .installing = self.step else { return }
                self.step = .installing(hostID, log: progress.log)
                if let code = progress.exitCode {
                    if code == 0 {
                        self.check(hostID)
                    } else {
                        self.step = .installFailed(hostID, log: progress.log)
                    }
                    return
                }
            }
        }
    }

    /// The key and endpoint from Settings › Model, offered for the remote machine.
    private func prefillKeyFromSettings() {
        keyUnverified = false
        let settings = ModelSettings.shared
        guard apiKey.isEmpty, let key = settings.apiKey, !key.isEmpty else { return }
        apiKey = key
        keyFromSettings = true
        let endpoint = settings.trimmedBaseURL
        if baseURL.isEmpty, !endpoint.isEmpty, endpoint != "https://api.anthropic.com" { baseURL = endpoint }
    }

    /// Saves the key on the remote machine and sends one small request through it.
    func saveKey(_ hostID: UUID) {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        keyUnverified = false
        run {
            let session = try await RemoteConnectionManager.shared.connectedSession(for: hostID)
            let probe = try await ClaudeCodeRemote.probe(session)
            try await ClaudeCodeRemote.saveAPIKey(session, home: probe.home, key: key, baseURL: self.baseURL)
            let check = try await ClaudeCodeRemote.verifyKey(session, home: probe.home, claudePath: probe.claudePath ?? "claude")
            guard case .needsLogin = self.step else { return }
            if check.ok {
                self.apiKey = ""
                self.keyFromSettings = false
                self.check(hostID)
            } else {
                self.keyUnverified = true
                self.errorText = String(localizable: .handoffLoginVerifyError(check.message))
            }
        }
    }

    /// The test request failed but the user wants to go on with the saved key anyway.
    func useKeyAnyway(_ hostID: UUID) {
        apiKey = ""
        keyFromSettings = false
        keyUnverified = false
        check(hostID)
    }

    /// Runs a step's work; a failure shows in the card instead of closing it.
    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        task?.cancel()
        isBusy = true
        errorText = nil
        task = Task { [weak self] in
            do {
                try await work()
            } catch is CancellationError {
            } catch {
                let text = (error as? CloudError)?.message ?? RemoteSSHSession.describe(error)
                self?.errorText = text
                if case .checking = self?.step { self?.step = .failed(text) }
            }
            self?.isBusy = false
        }
    }

    // MARK: - Starting

    /// dsh is ready on the machine: a new session there, opened; the first message starts
    /// its first turn.
    private func start(_ hostID: UUID, probe: DshRemote.Probe) async throws {
        guard let controller, let host = RemoteHostStore.shared.host(id: hostID) else { return }
        let id = UUID().uuidString
        try await HandoffStore.shared.startOnHostDsh(host, probe: probe, conversationID: id)
        do {
            _ = try await controller.makeConversation(id: id)
        } catch {
            HandoffStore.shared.forget(id)
            throw error
        }
        step = .none
    }

    // MARK: - Cloud tasks

    /// Reads a task where it is; nothing moves until the user carries it on.
    func openTask(_ task: CloudTask) {
        guard let controller else { return }
        Task {
            do {
                controller.showCloudConversation(try await HandoffStore.shared.viewCloudTask(task))
            } catch {
                self.step = .failed((error as? CloudError)?.message ?? RemoteSSHSession.describe(error))
            }
        }
    }

    /// "在云端继续": starts the drive's sandbox. A missing model is asked about first.
    func continueTask(conversationID: String) {
        let store = HandoffStore.shared
        let resume = CloudResume.continueTask(conversationID: conversationID)
        guard store.record(for: conversationID)?.cloud != nil else { return }
        continuing?.cancel()
        continuing = Task { [weak self] in
            do {
                try await store.continueInCloud(conversationID)
            } catch {
                self?.ask(about: error, resume: resume)
            }
        }
    }

    /// A new task on the drive. Started from a folder, the first message names that folder; the
    /// Agent still sees the whole drive. `sendingDraft`: what the composer holds goes as the
    /// first message once the task is there.
    func newCloudTask(workspaceID: String, folder: String? = nil, sendingDraft: Bool = false) {
        guard let controller else { return }
        let resume = CloudResume.newTask(workspaceID: workspaceID)
        step = .none
        task?.cancel()
        isBusy = true
        task = Task { [weak self] in
            defer { self?.isBusy = false }
            do {
                controller.showCloudConversation(try await HandoffStore.shared.createCloudSession(workspaceID: workspaceID), isNew: true)
                if let folder, controller.draft.isEmpty { controller.draft = String(localizable: .driveTaskInFolder(folder)) }
                if sendingDraft { controller.send() }
            } catch {
                if self?.ask(about: error, resume: resume) == false {
                    self?.step = .failed((error as? CloudError)?.message ?? RemoteSSHSession.describe(error))
                }
            }
        }
    }

    /// Back to what was waiting, once its question is answered.
    func resume(_ action: CloudResume) {
        switch action {
            case .continueTask(let id): continueTask(conversationID: id)
            case .newTask(let id): newCloudTask(workspaceID: id)
        }
    }

    /// The refusal a person can answer: no model yet. False for anything else.
    @discardableResult
    private func ask(about error: Error, resume: CloudResume) -> Bool {
        guard let error = error as? CloudError else { return false }
        if error.isModelMissing {
            CloudHub.shared.prompt = .model(then: resume)
            return true
        }
        return false
    }

    /// A conversation an older build failed to move: its record goes, the history stays readable.
    func giveUp(conversationID: String?) {
        if let conversationID { HandoffStore.shared.forget(conversationID) }
        cancel()
    }
}
#endif
