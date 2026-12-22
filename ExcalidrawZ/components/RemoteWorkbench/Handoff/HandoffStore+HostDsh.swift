//
//  HandoffStore+HostDsh.swift
//  ExcalidrawZ
//
//  A conversation bound to a dsh session on a remote host. Turns go through `dsh web`'s
//  Remote API like a synced task's; approvals and the Agent's questions wait in the host's own
//  plugin, so every device connected to the host can answer them. Before each turn the session is switched to the
//  preset the host's access level and the composer's mode allow.
//

#if os(iOS)
import Foundation
import LLMCore

extension HandoffStore {
    /// What a turn may do, from the host's access level and the composer's mode; the host's
    /// level is a ceiling the mode can't lift:
    ///
    /// | host \ mode      | Ask    | Agent           | Agent Auto         |
    /// |------------------|--------|-----------------|--------------------|
    /// | 完全访问          | locked | workspace-write | danger-full-access |
    /// | 执行前确认        | locked | read-only       | read-only          |
    /// | 只读              | locked | locked          | locked             |
    func dshPreset(for conversationID: String, hostID: UUID) -> DshRemote.Preset {
        let access = RemoteHostStore.shared.host(id: hostID)?.agentAccess ?? .confirmCommands
        return Self.dshPreset(access: access, permission: permission(for: conversationID))
    }

    nonisolated static func dshPreset(access: RemoteHost.AgentAccess, permission: HandoffRecord.Permission) -> DshRemote.Preset {
        if permission == .ask { return .locked }
        switch access {
            case .readOnly: return .locked
            case .confirmCommands: return .readOnly
            case .full: return permission == .bypass ? .fullAccess : .workspaceWrite
        }
    }

    /// Whether Agent Auto lets a conversation's questions through: not on a host or drive set to
    /// confirm first (or read only), where its level wins.
    func autoLetsThrough(_ record: HandoffRecord?) -> Bool {
        if let cloud = record?.cloud {
            return CloudSettings.shared.drive(forWorkspace: cloud.workspaceID)?.access == .full
        }
        guard let record, record.dsh != nil else { return true }
        return RemoteHostStore.shared.host(id: record.hostID)?.agentAccess == .full
    }

    /// A new conversation in a fresh dsh session on the host, in its home folder. Nothing runs
    /// until the first message.
    func startOnHostDsh(_ host: RemoteHost, probe: DshRemote.Probe, conversationID: String) async throws {
        let link = try await DshHostBackend.shared.link(hostID: host.id)
        let home = link.home.isEmpty ? probe.home : link.home
        let sessionID = try await link.client.createSession(cwd: home)
        var record = HandoffRecord(
            conversationID: conversationID,
            hostID: host.id,
            hostName: host.name,
            remoteRoot: DshRemote.root(home: home),
            conversationDir: home,
            workDir: home,
            localFolder: nil,
            sessionID: sessionID,
            claudePath: "",
            claudeVersion: probe.version.map(Self.shortVersion),
            permission: permission(for: conversationID),
            syncBack: false,
            status: .idle,
            sessionStarted: true,
            migratedAt: Date()
        )
        record.dsh = HostDshBinding(sessionID: sessionID, cwd: home)
        save(record)
    }

    /// "dsh 0.2.2-rc.1" or "0.2.2-rc.1" → "0.2.2-rc.1".
    nonisolated static func shortVersion(_ raw: String) -> String {
        raw.split(separator: " ").last.map(String.init) ?? raw
    }

    func startHostTurn(prompt: String, conversationID: String) async throws {
        guard var record = records[conversationID], var binding = record.dsh else { return }
        // All before the first wait: a message sent meanwhile queues instead of starting a turn
        // of its own, and the id is known before its event can come back.
        let requestID = UUID().uuidString
        binding.ownRequestIDs.append(requestID)
        binding.sawTurnEnd = false
        record.dsh = binding
        record.permission = permission(for: conversationID)
        record.turn += 1
        record.turnStartedAt = Date()
        record.status = .running
        record.lastError = nil
        save(record)
        let link = try await DshHostBackend.shared.link(hostID: record.hostID)
        let preset = dshPreset(for: conversationID, hostID: record.hostID)
        if binding.preset != preset {
            try await link.client.command(sessionID: binding.sessionID, line: "/permission \(preset.rawValue)")
            if var current = records[conversationID] {
                current.dsh?.preset = preset
                save(current)
            }
        }
        try await link.client.follow(binding.sessionID)
        try await link.client.prompt(sessionID: binding.sessionID, text: prompt, requestID: requestID)
        startMonitor(conversationID)
    }

    func stopHostTurn(_ record: HandoffRecord) async {
        guard let binding = record.dsh, let link = try? await DshHostBackend.shared.link(hostID: record.hostID) else { return }
        try? await link.client.cancel(sessionID: binding.sessionID)
    }

    func answerHost(_ approval: RemoteApproval, record: HandoffRecord, allow: Bool) async throws {
        let link = try await DshHostBackend.shared.link(hostID: record.hostID)
        try await DshHostBackend.shared.answer(link, id: approval.id, allow: allow)
    }

    func answerHost(_ question: RemoteQuestion, record: HandoffRecord, answers: [RemoteQuestion.Answer]) async throws {
        let link = try await DshHostBackend.shared.link(hostID: record.hostID)
        try await DshHostBackend.shared.answer(link, id: question.id, answers: answers)
    }

    /// One round of the watcher, as for a synced task: new events into the transcript, waiting
    /// approvals and questions into cards, and the turn's end.
    func pollHost(_ conversationID: String) async throws {
        guard let start = records[conversationID], let sessionID = start.dsh?.sessionID else { return }
        let backend = DshHostBackend.shared
        let link: DshHostBackend.Link
        do {
            link = try await backend.link(hostID: start.hostID)
            try await link.client.follow(sessionID)
        } catch {
            // Rebuilt from scratch next round: the tunnel or dsh web itself may be gone.
            backend.drop(start.hostID)
            throw error
        }
        let frames = await link.client.takeFollowItems(sessionID).map(\.dict)
        guard var record = records[conversationID], var binding = record.dsh else { return }
        let update = DshTranscript.apply(frames: frames, to: &binding, mount: mountName(for: record))
        record.dsh = binding
        if let error = update.error { record.lastError = error }
        save(record)
        if !update.messages.isEmpty { await appendToConversation(update.messages, conversationID) }

        let pending = try await backend.pending(link)
        var waiting = pending.approvals.filter { $0.sessionId == sessionID }
        // Switched to Agent Auto while the turn waits: let its questions through, where the host allows it.
        if permission(for: conversationID) == .bypass, autoLetsThrough(records[conversationID]), !waiting.isEmpty {
            for approval in waiting { try await backend.answer(link, id: approval.id, allow: true) }
            waiting = []
        }
        setApprovals(waiting.map { Self.remoteApproval($0, conversationID: conversationID, fallbackInput: toolArguments(callID: $0.callId, in: conversationID)) }, for: conversationID)
        setQuestions(pending.questions.filter { $0.sessionID == sessionID }.map {
            RemoteQuestion(id: $0.eventID, conversationID: conversationID, items: $0.items)
        }, for: conversationID)

        guard records[conversationID]?.status == .running, records[conversationID]?.dsh?.sawTurnEnd == true,
              try await !link.client.isRunning(sessionID: sessionID),
              var finished = records[conversationID], finished.status == .running, finished.dsh?.sawTurnEnd == true else { return }
        setApprovals([], for: conversationID)
        setQuestions([], for: conversationID)
        finished.status = finished.lastError == nil ? .idle : .failed
        save(finished)
        guard var next = records[conversationID], next.status == .idle, !next.queued.isEmpty else { return }
        let prompt = next.queued.removeFirst()
        save(next)
        try await startHostTurn(prompt: prompt, conversationID: conversationID)
    }

    /// The card for an approval waiting in the host's plugin. Its arguments come from the host
    /// (the plugin saw the call), or from this transcript.
    nonisolated static func remoteApproval(_ waiting: DshHostApproval, conversationID: String, fallbackInput: String?) -> RemoteApproval {
        RemoteApproval(
            id: waiting.id,
            conversationID: conversationID,
            toolName: DshTranscript.displayName(for: waiting.toolName),
            input: waiting.arguments ?? fallbackInput ?? "{}",
            createdAt: Date(timeIntervalSince1970: waiting.createdAt / 1000),
            reason: DshTranscript.plainReason(waiting.reason)
        )
    }
}
#endif
