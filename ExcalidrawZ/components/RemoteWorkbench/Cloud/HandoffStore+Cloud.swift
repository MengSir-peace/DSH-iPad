//
//  HandoffStore+Cloud.swift
//  ExcalidrawZ
//
//  A conversation bound to a dsh session runs through the same record, transcript and approval
//  cards as a Claude Code handoff. The differences live here: turns go through the Remote API,
//  and progress comes from the session's event stream.
//

#if os(iOS)
import Foundation
import LLMCore

extension HandoffStore {
    private func cloudRecord(conversationID: String, workspace: CloudWorkspace, sessionID: String) -> HandoffRecord {
        var record = HandoffRecord(
            conversationID: conversationID,
            hostID: UUID(uuidString: workspace.id) ?? UUID(),
            hostName: String(localizable: .cloudHostName),
            remoteRoot: workspace.path,
            conversationDir: workspace.path,
            workDir: workspace.path + "/ipad-files",
            localFolder: nil,
            sessionID: sessionID,
            claudePath: "",
            permission: permission(for: conversationID),
            syncBack: false,
            status: .idle,
            sessionStarted: true,
            migratedAt: Date()
        )
        record.cloud = CloudBinding(workspaceID: workspace.id, workspacePath: workspace.path, sessionID: sessionID)
        return record
    }

    /// Opens a task for reading. Nothing starts: the history comes from the latest revision until
    /// the user carries it on in the cloud.
    func viewCloudTask(_ task: CloudTask) async throws -> String {
        if let existing = records.values.first(where: { $0.cloud?.sessionID == task.session.id && $0.status != .pulledBack }) {
            await refreshCloud(existing.conversationID)
            return existing.conversationID
        }
        let conversationID = UUID().uuidString
        try await insertExternalConversation(id: conversationID, title: task.title)
        save(cloudRecord(conversationID: conversationID, workspace: task.workspace, sessionID: task.session.id))
        await refreshCloud(conversationID)
        return conversationID
    }

    /// Starts the drive's sandbox and connects. What the user types meanwhile is queued and sent on
    /// arrival. Throws what the caller must ask about: no model yet.
    func continueInCloud(_ conversationID: String) async throws {
        guard var record = records[conversationID], let cloud = record.cloud else { return }
        reconnectDrive(of: cloud)
        record.status = .migrating
        record.migratedAt = Date()
        record.lastError = nil
        save(record)
        do {
            try await DshCloudBackend.shared.ensureInCloud(workspaceID: cloud.workspaceID)
            await CloudHub.shared.refresh(workspaceID: cloud.workspaceID)
        } catch {
            // Replaced by a new attempt (the user chose to interrupt): that one owns the status now.
            if Task.isCancelled { throw CancellationError() }
            guard var current = records[conversationID] else { return }
            current.status = .idle
            let asks = (error as? CloudError)?.isModelMissing ?? false
            if !asks, !(error is CancellationError) {
                current.lastError = (error as? CloudError)?.message ?? RemoteSSHSession.describe(error)
            }
            save(current)
            throw error
        }
        // Still "migrating" here: anything sent meanwhile queues, so only one turn starts.
        await refreshCloud(conversationID)
        guard var ready = records[conversationID] else { return }
        ready.status = .idle
        guard !ready.queued.isEmpty else {
            save(ready)
            await refreshCloud(conversationID)
            return
        }
        let next = ready.queued.removeFirst()
        save(ready)
        do {
            try await startCloudTurn(prompt: next, conversationID: conversationID)
        } catch {
            guard var failed = records[conversationID] else { return }
            failed.status = .failed
            failed.lastError = (error as? CloudError)?.message ?? RemoteSSHSession.describe(error)
            save(failed)
        }
    }

    /// A new conversation whose session starts in the cloud.
    func createCloudSession(workspaceID: String) async throws -> String {
        let workspace = try await DshCloudBackend.shared.ensureInCloud(workspaceID: workspaceID)
        let link = try await DshCloudBackend.shared.link(workspaceID: workspaceID)
        let sessionID = try await link.client.createSession(cwd: workspace.path)
        let conversationID = UUID().uuidString
        try await insertExternalConversation(id: conversationID, title: workspace.name)
        save(cloudRecord(conversationID: conversationID, workspace: workspace, sessionID: sessionID))
        return conversationID
    }

    /// A message for a synced task. A cloud at rest starts again first, the way a task carried on in
    /// the cloud does: the message waits in the queue and goes once the cloud is up.
    func sendCloudTurn(prompt: String, conversationID: String) async throws {
        guard let cloud = records[conversationID]?.cloud else { return }
        reconnectDrive(of: cloud)
        let workspace = try? await CloudSettings.shared.client(forWorkspace: cloud.workspaceID)?.workspace(cloud.workspaceID)
        guard let workspace, workspace.isInCloud, !DshCloudBackend.isUsable(workspace) else {
            try await startCloudTurn(prompt: prompt, conversationID: conversationID)
            return
        }
        guard var record = records[conversationID] else { return }
        record.queued.insert(prompt, at: 0)
        save(record)
        do {
            try await continueInCloud(conversationID)
        } catch {
            // Not sent: the failure says so, and sending again shouldn't send it twice.
            if var current = records[conversationID], current.queued.first == prompt {
                current.queued.removeFirst()
                save(current)
            }
            throw error
        }
    }

    func startCloudTurn(prompt: String, conversationID: String) async throws {
        guard var record = records[conversationID], var cloud = record.cloud else { return }
        // All before the first wait: a message sent while this connects queues instead of
        // starting a turn of its own, and the id is known before its event can come back.
        let requestID = UUID().uuidString
        let opening = cloud.heldOpening
        cloud.ownRequestIDs.append(requestID)
        cloud.sawTurnEnd = false
        cloud.heldOpening = nil
        record.cloud = cloud
        record.permission = permission(for: conversationID)
        record.turn += 1
        record.turnStartedAt = Date()
        record.status = .running
        record.lastError = nil
        save(record)
        do {
            try await DshCloudBackend.shared.ensureInCloud(workspaceID: cloud.workspaceID)
            let link = try await DshCloudBackend.shared.link(workspaceID: cloud.workspaceID)
            try await applyCloudPreset(conversationID, link: link)
            try await link.client.follow(cloud.sessionID)
            try await link.client.prompt(sessionID: cloud.sessionID, text: opening.map { $0 + "\n\n" + prompt } ?? prompt, requestID: requestID)
            // A drive with no control plane: the sandbox may now run on with nobody here.
            await CloudSettings.shared.solo(forWorkspace: cloud.workspaceID)?.touch(.turnStarted)
        } catch {
            // Not sent: the next attempt still has to carry the exchange.
            if var current = records[conversationID], current.cloud?.heldOpening == nil {
                current.cloud?.heldOpening = opening
                save(current)
            }
            throw error
        }
        startMonitor(conversationID)
    }

    /// What a turn may do, as on a host: the drive's access level is a ceiling the composer's mode
    /// can't lift (see `dshPreset(access:permission:)`).
    func cloudPreset(for conversationID: String, workspaceID: String) -> DshRemote.Preset {
        let access = CloudSettings.shared.drive(forWorkspace: workspaceID)?.access ?? .confirmCommands
        return Self.dshPreset(access: access, permission: permission(for: conversationID))
    }

    /// Sets the session's preset before a turn, unless it's set already in this sandbox.
    private func applyCloudPreset(_ conversationID: String, link: DshCloudBackend.Link) async throws {
        guard let cloud = records[conversationID]?.cloud else { return }
        let preset = cloudPreset(for: conversationID, workspaceID: cloud.workspaceID)
        guard cloud.preset != preset || cloud.presetToken != link.token else { return }
        do {
            try await link.client.command(sessionID: cloud.sessionID, line: "/permission \(preset.rawValue)")
        } catch where preset == .locked {
            // A sandbox started before its dsh knew "locked": read-only, and every question is
            // answered no (see `pollCloud`), which comes to the same.
            try await link.client.command(sessionID: cloud.sessionID, line: "/permission \(DshRemote.Preset.readOnly.rawValue)")
        }
        if var current = records[conversationID] {
            current.cloud?.preset = preset
            current.cloud?.presetToken = link.token
            save(current)
        }
    }

    /// Using a drive's task connects the drive again, as using a host does.
    private func reconnectDrive(of cloud: CloudBinding) {
        guard let drive = CloudSettings.shared.drive(forWorkspace: cloud.workspaceID), !CloudSettings.shared.isConnected(drive.id) else { return }
        CloudSettings.shared.connect(drive.id)
    }

    func stopCloudTurn(_ cloud: CloudBinding) async {
        guard let link = try? await DshCloudBackend.shared.link(workspaceID: cloud.workspaceID) else { return }
        try? await link.client.cancel(sessionID: cloud.sessionID)
    }

    func answerCloud(_ approval: RemoteApproval, cloud: CloudBinding, allow: Bool) async throws {
        let link = try await DshCloudBackend.shared.link(workspaceID: cloud.workspaceID)
        try await link.client.answer(eventID: approval.id, allow: allow)
    }

    func answerCloud(_ question: RemoteQuestion, cloud: CloudBinding, answers: [RemoteQuestion.Answer]) async throws {
        let link = try await DshCloudBackend.shared.link(workspaceID: cloud.workspaceID)
        try await link.client.answerQuestion(eventID: question.id, answers: answers)
    }

    /// One round of the watcher: new events into the transcript, open questions into cards,
    /// and the turn's end. The record is read again after every wait: a message sent meanwhile
    /// changes it, and writing back an older copy would lose that message.
    func pollCloud(_ conversationID: String) async throws {
        guard let binding = records[conversationID]?.cloud else { return }
        let backend = DshCloudBackend.shared
        // The cloud went to rest: its last revision has everything, and nothing runs there now.
        if let workspace = CloudHub.shared.workspace(binding.workspaceID), workspace.isInCloud, workspace.sandbox?.status == "parked" {
            setApprovals([], for: conversationID)
            setQuestions([], for: conversationID)
            await backend.drop(binding.workspaceID)
            if var record = records[conversationID] {
                record.status = .idle
                save(record)
            }
            try await readLog(conversationID)
            return
        }
        let link = try await backend.link(workspaceID: binding.workspaceID)
        try await link.client.follow(binding.sessionID)
        let frames = await link.client.takeFollowItems(binding.sessionID).map(\.dict)
        guard var record = records[conversationID], var cloud = record.cloud else { return }
        let update = DshTranscript.apply(frames: frames, to: &cloud, onComputer: false)
        record.cloud = cloud
        if let error = update.error { record.lastError = error }
        save(record)
        if !update.messages.isEmpty { await appendToConversation(update.messages, conversationID) }

        var pending = await link.client.pendingApprovals(binding.sessionID).map {
            RemoteApproval(
                id: $0.eventID,
                conversationID: conversationID,
                toolName: DshTranscript.displayName(for: $0.toolName),
                input: toolArguments(callID: $0.callID, in: conversationID) ?? "{}",
                createdAt: nil,
                reason: DshTranscript.plainReason($0.reason)
            )
        }
        if cloudPreset(for: conversationID, workspaceID: binding.workspaceID) == .locked, !pending.isEmpty {
            // Read only: anything more is refused without asking.
            for approval in pending { try await link.client.answer(eventID: approval.id, allow: false) }
            pending = []
        } else if permission(for: conversationID) == .bypass, autoLetsThrough(records[conversationID]), !pending.isEmpty {
            for approval in pending { try await link.client.answer(eventID: approval.id, allow: true) }
            pending = []
        }
        setApprovals(pending, for: conversationID)
        setQuestions(await link.client.pendingQuestions(binding.sessionID).map {
            RemoteQuestion(id: $0.eventID, conversationID: conversationID, items: $0.items)
        }, for: conversationID)

        guard records[conversationID]?.status == .running, records[conversationID]?.cloud?.sawTurnEnd == true,
              try await !link.client.isRunning(sessionID: binding.sessionID),
              var finished = records[conversationID], finished.status == .running, finished.cloud?.sawTurnEnd == true else { return }
        setApprovals([], for: conversationID)
        setQuestions([], for: conversationID)
        finished.status = finished.lastError == nil ? .idle : .failed
        finished.turnPID = nil
        save(finished)
        // Nothing runs there now: a sandbox this device started goes soon unless it's used again.
        await CloudSettings.shared.solo(forWorkspace: binding.workspaceID)?.touch(.turnEnded)
        guard var next = records[conversationID], next.status == .idle, !next.queued.isEmpty else { return }
        let prompt = next.queued.removeFirst()
        save(next)
        try await startCloudTurn(prompt: prompt, conversationID: conversationID)
    }

    /// What the transcript already holds for a tool call: what the approval card shows.
    func toolArguments(callID: String?, in conversationID: String) -> String? {
        guard let callID else { return nil }
        for case .content(let content) in conversation(conversationID)?.messages.reversed() ?? [] {
            if let call = content.toolCalls?.first(where: { $0.id == callID }) { return call.arguments }
        }
        return nil
    }

    /// Reads what happened while no turn was being watched: another device may have added to the
    /// session. Waits briefly, since the stream's snapshot arrives asynchronously. While no sandbox
    /// runs this only reads the latest revision's log.
    func refreshCloud(_ conversationID: String) async {
        guard let record = records[conversationID], let cloud = record.cloud else { return }
        do {
            let workspace = try await CloudSettings.shared.client(forWorkspace: cloud.workspaceID)?.workspace(cloud.workspaceID)
            guard workspace?.isInCloud == true, workspace?.sandbox?.isReady == true else {
                try await readLog(conversationID)
                return
            }
            let link = try await DshCloudBackend.shared.link(workspaceID: cloud.workspaceID)
            try await link.client.follow(cloud.sessionID)
            try await Task.sleep(nanoseconds: 800_000_000)
            try await pollCloud(conversationID)
            // Another device's turn may be running: watch it from here too.
            if var current = records[conversationID], current.status == .idle, try await link.client.isRunning(sessionID: cloud.sessionID) {
                current.status = .running
                current.cloud?.sawTurnEnd = false
                save(current)
                startMonitor(conversationID)
            }
        } catch {
            logCloudFailure("Refresh failed: \(error)")
        }
    }

    private func readLog(_ conversationID: String) async throws {
        guard let binding = records[conversationID]?.cloud, let client = CloudSettings.shared.client(forWorkspace: binding.workspaceID) else { return }
        let (events, end) = try await client.sessionLogWithEnd(workspaceID: binding.workspaceID, sessionID: binding.sessionID, after: binding.lastSeq)
        // Read here, nothing runs: this is the whole committed log. Ending before this transcript
        // means the session was split and the main line is shorter now.
        if let end, end < binding.lastSeq {
            try await rebuildFromLog(conversationID)
            return
        }
        guard var record = records[conversationID], var cloud = record.cloud else { return }
        let update = DshTranscript.apply(frames: [["records": events.map { ["event": $0] }]], to: &cloud, onComputer: true)
        record.cloud = cloud
        save(record)
        if !update.messages.isEmpty { await appendToConversation(update.messages, conversationID) }
    }

    private func rebuildFromLog(_ conversationID: String) async throws {
        guard let binding = records[conversationID]?.cloud, let client = CloudSettings.shared.client(forWorkspace: binding.workspaceID) else { return }
        let events = try await client.sessionLog(workspaceID: binding.workspaceID, sessionID: binding.sessionID, after: -1)
        guard var record = records[conversationID], var cloud = record.cloud else { return }
        let existing = conversation(conversationID)?.messages ?? []
        let onComputer = CloudHub.shared.workspace(cloud.workspaceID)?.isInCloud != true
        let messages = DshTranscript.rebuilt(existing, log: events, cursor: &cloud, onComputer: onComputer)
        record.cloud = cloud
        save(record)
        await replaceConversationMessages(messages, conversationID)
        logCloudFailure("Rebuilt \(conversationID) from its session's main line (now ends at \(cloud.lastSeq))")
    }
}
#endif
