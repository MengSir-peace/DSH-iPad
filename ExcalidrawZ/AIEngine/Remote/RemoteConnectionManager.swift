//
//  RemoteConnectionManager.swift
//  ExcalidrawZ
//
//  所有远程主机的连接状态。界面和 agent 工具都从这里拿连接:
//  - connectedSession(for:) 需要时自动连接(主机必须已核对过指纹);
//  - App 进后台时断开,回到前台时重连之前连着的主机;
//  - 前台每 25 秒做一次心跳,断了就标记并重连一次;
//  - 记录在远程主机上执行过的命令(本机审计日志)和上传、下载、主机间复制任务。
//

import Foundation

@MainActor
final class RemoteConnectionManager: ObservableObject {
    static let shared = RemoteConnectionManager()

    enum Status: Equatable {
        case disconnected
        case connecting
        case connected(address: String)
        case failed(String)

        var isConnected: Bool {
            if case .connected = self { return true }
            return false
        }
    }

    struct CommandRecord: Identifiable, Equatable {
        enum Source: Equatable { case agent, user }
        let id = UUID()
        let hostID: UUID
        let hostName: String
        let command: String
        let source: Source
        let startedAt: Date
        var exitCode: Int?
        var duration: TimeInterval?
        var summary: String
    }

    struct Transfer: Identifiable, Equatable {
        /// `relay`: copied from one remote host to another through the iPad.
        enum Direction: Equatable { case download, upload, relay }
        enum State: Equatable {
            case running
            case paused(String)
            case done
            case cancelled
        }
        let id = UUID()
        let direction: Direction
        let hostID: UUID
        let hostName: String
        /// Download: the file read. Upload and relay: where it lands, chosen when it's
        /// added so a resumed one writes to the same place.
        let remotePath: String
        let name: String
        /// Download: where the file lands on the iPad (a folder's name can still change if
        /// it's taken by the time it's done). Upload: the app's own copy of what was picked,
        /// which it reads from (the Files app's permission doesn't outlive a trip to the
        /// background, the copy does).
        var localURL: URL
        var totalBytes: Int64
        var transferredBytes: Int64
        var state: State
        /// A download (or relay) of a whole folder.
        var isFolder = false
        /// Relay: the host and path it copies from; `hostID` is the one it lands on.
        var source: RelaySource?
        /// False for a copy the agent's command runs: it stops with the command, and
        /// can't be carried on from the panel.
        var resumable = true

        struct RelaySource: Equatable {
            let hostID: UUID
            let hostName: String
            let path: String
        }

        var fraction: Double {
            totalBytes > 0 ? min(1, Double(transferredBytes) / Double(totalBytes)) : 0
        }
    }

    static let heartbeatSeconds: UInt64 = 25
    static let downloadChunkBytes = 1024 * 1024
    static let maxCommandRecords = 200

    @Published private(set) var statuses: [UUID: Status] = [:]
    @Published private(set) var commandLog: [CommandRecord] = []
    @Published private(set) var transfers: [Transfer] = []
    /// Login home per host, learned on connect; tells the agent what "~" means under /remote.
    private(set) var homeDirectories: [UUID: String] = [:]

    private var sessions: [UUID: RemoteSSHSession] = [:]
    private var connectTasks: [UUID: Task<RemoteSSHSession, Error>] = [:]
    private var transferTasks: [UUID: Task<Void, Never>] = [:]
    /// Hosts the user or the agent connected; reconnected when the app returns.
    private var wantsConnection: Set<UUID> = []
    private var heartbeat: Task<Void, Never>?
    private var isSuspended = false
    /// Transfers stopped by `suspendAll`; they continue on their own in `resumeAll`.
    private var transfersPausedForBackground: [UUID] = []
    /// What uploads not staged yet read from, by transfer.
    private var uploadSources: [UUID: UploadSource] = [:]
    /// What a folder download or relay fetches, by transfer: listed once, before it starts.
    private var folderPlans: [UUID: [RemoteFolderItem]] = [:]
    /// The hidden partial file a relay is writing, by transfer; removed if it's cancelled.
    private var relayPartials: [UUID: String] = [:]
    /// Local copies of remote files and folders (to share, Quick Look, hand to another
    /// app), by "<host id>|<path>"; reused while the file is unchanged on the server.
    private var localCopies: [String: LocalCopy] = [:]
    private var localCopyTasks: [String: Task<URL, Error>] = [:]

    private struct LocalCopy {
        var url: URL
        var size: Int64
        var modified: Date?
    }

    private struct UploadSource: Sendable {
        var url: URL
        /// The app's own copy (a dropped item): taken as the staged copy, not copied again.
        var moves: Bool
    }

    private init() {
        // Uploads don't outlive the app; copies left from the last run are of no use.
        try? FileManager.default.removeItem(at: Self.uploadStagingURL)
        try? FileManager.default.removeItem(at: Self.localCopiesURL)
    }

    func status(for hostID: UUID) -> Status {
        statuses[hostID] ?? .disconnected
    }

    var connectedHostIDs: [UUID] {
        statuses.compactMap { $0.value.isConnected ? $0.key : nil }
    }

    // MARK: - Connecting

    /// Returns a live session, connecting first if needed.
    func connectedSession(for hostID: UUID) async throws -> RemoteSSHSession {
        if let session = sessions[hostID], await session.isConnected {
            return session
        }
        if let running = connectTasks[hostID] {
            return try await running.value
        }
        guard let host = RemoteHostStore.shared.host(id: hostID) else {
            throw RemoteSSHError.notConnected
        }
        let session = sessions[hostID] ?? RemoteSSHSession(hostID: hostID)
        sessions[hostID] = session
        statuses[hostID] = .connecting
        wantsConnection.insert(hostID)
        let task = Task<RemoteSSHSession, Error> {
            try await session.connect(host: host)
            return session
        }
        connectTasks[hostID] = task
        defer { connectTasks[hostID] = nil }
        do {
            let connected = try await task.value
            let address = await connected.connectedAddress ?? host.primaryAddress
            statuses[hostID] = .connected(address: address)
            if let home = await connected.homeDirectory {
                homeDirectories[hostID] = home
            }
            RemoteHostStore.shared.markConnected(id: hostID)
            startHeartbeatIfNeeded()
            return connected
        } catch {
            statuses[hostID] = .failed(RemoteSSHSession.describe(error))
            throw error
        }
    }

    /// Fire-and-forget connect for buttons.
    func connect(_ hostID: UUID) {
        Task { _ = try? await self.connectedSession(for: hostID) }
    }

    func disconnect(_ hostID: UUID) async {
        wantsConnection.remove(hostID)
        if let session = sessions[hostID] {
            await session.close()
        }
        sessions[hostID] = nil
        statuses[hostID] = .disconnected
    }

    func forget(_ hostID: UUID) async {
        await disconnect(hostID)
        statuses[hostID] = nil
    }

    /// App moved to the background: iOS suspends us soon, so close cleanly.
    func suspendAll() {
        guard !isSuspended else { return }
        isSuspended = true
        heartbeat?.cancel()
        heartbeat = nil
        for (id, task) in transferTasks {
            task.cancel()
            setTransferState(id, .paused(String(localizable: .remoteTransferPausedInBackground)))
            transfersPausedForBackground.append(id)
        }
        transferTasks.removeAll()
        let open = sessions
        sessions.removeAll()
        for (id, session) in open {
            statuses[id] = .disconnected
            Task { await session.close() }
        }
    }

    /// App is active again: reconnect what was connected before.
    func resumeAll() {
        guard isSuspended else { return }
        isSuspended = false
        for id in wantsConnection where RemoteHostStore.shared.host(id: id) != nil {
            connect(id)
        }
        // Each transfer waits for its own connection, so they can start right away.
        let paused = transfersPausedForBackground
        transfersPausedForBackground.removeAll()
        for id in paused {
            if case .paused = transfers.first(where: { $0.id == id })?.state {
                resumeTransfer(id)
            }
        }
    }

    private func startHeartbeatIfNeeded() {
        guard heartbeat == nil else { return }
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.heartbeatSeconds * 1_000_000_000)
                guard let self, !Task.isCancelled else { return }
                await self.checkConnections()
            }
        }
    }

    private func checkConnections() async {
        for (id, session) in sessions where status(for: id).isConnected {
            do {
                try await withPingTimeout { try await session.ping() }
            } catch {
                statuses[id] = .failed(String(localizable: .remoteStatusConnectionLost))
                sessions[id] = nil
                await session.close()
                connect(id)
            }
        }
    }

    private func withPingTimeout(_ operation: @escaping @Sendable () async throws -> Void) async throws {
        try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                try await operation()
                return true
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 10_000_000_000)
                return false
            }
            let finished = try await group.next() ?? false
            group.cancelAll()
            if !finished { throw RemoteSSHError.commandTimedOut(10) }
        }
    }

    // MARK: - Command log

    @discardableResult
    func beginCommand(hostID: UUID, hostName: String, command: String, source: CommandRecord.Source) -> UUID {
        let record = CommandRecord(
            hostID: hostID,
            hostName: hostName,
            command: command,
            source: source,
            startedAt: Date(),
            exitCode: nil,
            duration: nil,
            summary: String(localizable: .remoteCommandRunning)
        )
        commandLog.insert(record, at: 0)
        if commandLog.count > Self.maxCommandRecords {
            commandLog.removeLast(commandLog.count - Self.maxCommandRecords)
        }
        return record.id
    }

    func finishCommand(_ id: UUID, exitCode: Int?, duration: TimeInterval?, summary: String) {
        guard let index = commandLog.firstIndex(where: { $0.id == id }) else { return }
        commandLog[index].exitCode = exitCode
        commandLog[index].duration = duration
        commandLog[index].summary = summary
        // Whatever the agent ran may have changed files the workbench shows.
        if commandLog[index].source == .agent {
            NotificationCenter.default.post(name: .remoteFilesMayHaveChanged, object: commandLog[index].hostID)
        }
    }

    // MARK: - Local copies

    /// Where local copies of remote files go: Caches/WorkbenchRemoteCopies/<id>/<name>.
    static var localCopiesURL: URL {
        AppDirectories.caches.appendingPathComponent("WorkbenchRemoteCopies", isDirectory: true)
    }

    /// A copy of the remote file or folder at `path` on the iPad, fetched now, or the
    /// one fetched before if the file hasn't changed since (same size and date). Asked for
    /// again while it's being fetched, it waits for that same fetch. `progress` gets
    /// 0…1 as it comes in.
    func localCopy(hostID: UUID, path: String, progress: @escaping (Double) -> Void = { _ in }) async throws -> URL {
        let key = Self.copyKey(hostID, path)
        if let running = localCopyTasks[key] { return try await running.value }
        let task = Task { try await self.makeLocalCopy(hostID: hostID, path: path, key: key, progress: progress) }
        localCopyTasks[key] = task
        defer { localCopyTasks[key] = nil }
        return try await task.value
    }

    /// Stops fetching that copy; whoever waits for it gets a `CancellationError`.
    func cancelLocalCopy(hostID: UUID, path: String) {
        localCopyTasks[Self.copyKey(hostID, path)]?.cancel()
    }

    private static func copyKey(_ hostID: UUID, _ path: String) -> String {
        "\(hostID.uuidString)|\(path)"
    }

    private func makeLocalCopy(hostID: UUID, path: String, key: String, progress: @escaping (Double) -> Void) async throws -> URL {
        let session = try await connectedSession(for: hostID)
        let info = try await session.stat(path)
        let fileManager = FileManager.default
        if let copy = localCopies[key], !info.isDirectory, copy.size == info.size, copy.modified == info.modified,
           fileManager.fileExists(atPath: copy.url.path) {
            return copy.url
        }
        let name = RemoteLocalFiles.sanitizedName((path as NSString).lastPathComponent)
        let url = localCopies[key]?.url ?? Self.localCopiesURL
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent(name.isEmpty ? "untitled" : name, isDirectory: info.isDirectory)
        localCopies[key] = nil
        progress(0)
        if info.isDirectory {
            let items = try await Self.scanRemoteFolder(path) { try await session.list($0) }
            let total = max(1, items.reduce(Int64(0)) { $0 + $1.size })
            // Fresh each time: files deleted there since must not linger in the copy.
            try? fileManager.removeItem(at: url)
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
            var finished: Int64 = 0
            for item in items {
                try Task.checkCancellation()
                let local = url.appendingPathComponent(item.relativePath, isDirectory: item.isDirectory)
                if item.isDirectory {
                    try fileManager.createDirectory(at: local, withIntermediateDirectories: true)
                    continue
                }
                let before = finished
                try await Self.fetch(RemoteSSHSession.join(path, item.relativePath), size: item.size, into: local, session: session) { received in
                    progress(Double(before + received) / Double(total))
                }
                finished += item.size
                progress(Double(finished) / Double(total))
            }
        } else {
            let partial = RemoteLocalFiles.partialURL(for: url)
            try? fileManager.removeItem(at: partial)
            try await Self.fetch(path, size: info.size, into: partial, session: session) { received in
                progress(info.size > 0 ? Double(received) / Double(info.size) : 1)
            }
            if fileManager.fileExists(atPath: url.path) { try fileManager.removeItem(at: url) }
            try fileManager.moveItem(at: partial, to: url)
        }
        progress(1)
        localCopies[key] = LocalCopy(url: url, size: info.size, modified: info.modified)
        return url
    }

    // MARK: - Deleting

    /// Deletes a remote file, or a folder with everything in it. A folder goes with one
    /// `rm -rf` (logged as the user's command): over SFTP every file is a round trip.
    /// Where the shell can't do it, SFTP deletes what it can and says why it stopped.
    func removeRemote(_ path: String, isDirectory: Bool, hostID: UUID, session: RemoteSSHSession) async throws {
        guard isDirectory else {
            try await session.remove(path, recursive: false)
            return
        }
        let command = "rm -rf -- " + RemoteSSHSession.shellQuote(path)
        let hostName = RemoteHostStore.shared.host(id: hostID)?.name ?? ""
        let record = beginCommand(hostID: hostID, hostName: hostName, command: command, source: .user)
        do {
            let result = try await session.run(command, timeoutSeconds: Self.removeTimeoutSeconds)
            let lines = result.stderr.split(separator: "\n").count
            finishCommand(
                record,
                exitCode: result.exitCode,
                duration: result.duration,
                summary: String(localizable: .remoteCommandSummary(String(result.exitCode), String(lines)))
            )
            if result.exitCode == 0 { return }
        } catch RemoteSSHError.commandTimedOut(let seconds) {
            // Maybe still running there: don't start a second delete on top of it.
            finishCommand(record, exitCode: nil, duration: nil, summary: RemoteSSHError.commandTimedOut(seconds).localizedDescription)
            throw RemoteSSHError.commandTimedOut(seconds)
        } catch {
            finishCommand(record, exitCode: nil, duration: nil, summary: RemoteSSHSession.describe(error))
        }
        try await session.remove(path, recursive: true)
    }

    static let removeTimeoutSeconds = 300

    // MARK: - Transfers

    /// Downloads a remote file into Downloads on this device, resuming a partial copy.
    @discardableResult
    func download(hostID: UUID, entry: RemoteFileEntry) -> UUID? {
        if let existing = transfers.first(where: {
            $0.direction == .download && $0.hostID == hostID && $0.remotePath == entry.path && $0.state == .running
        }) {
            return existing.id
        }
        guard let host = RemoteHostStore.shared.host(id: hostID) else { return nil }
        let destination = RemoteLocalFiles.uniqueDownloadURL(for: entry.name)
        let transfer = Transfer(
            direction: .download,
            hostID: hostID,
            hostName: host.name,
            remotePath: entry.path,
            name: entry.name,
            localURL: destination,
            totalBytes: entry.size,
            transferredBytes: 0,
            state: .running
        )
        transfers.insert(transfer, at: 0)
        startTransfer(transfer.id)
        return transfer.id
    }

    /// Downloads a remote folder, as `items` listed it (`scanRemoteFolder`), into Downloads
    /// on this device. It's put together hidden and appears whole once done; a resumed one
    /// keeps what's there already.
    @discardableResult
    func downloadFolder(hostID: UUID, path: String, items: [RemoteFolderItem]) -> UUID? {
        if let existing = transfers.first(where: {
            $0.direction == .download && $0.hostID == hostID && $0.remotePath == path && $0.state == .running
        }) {
            return existing.id
        }
        guard let host = RemoteHostStore.shared.host(id: hostID) else { return nil }
        let name = (path as NSString).lastPathComponent
        let destination = RemoteLocalFiles.uniqueDownloadURL(for: name)
        let transfer = Transfer(
            direction: .download,
            hostID: hostID,
            hostName: host.name,
            remotePath: path,
            name: name,
            localURL: destination,
            totalBytes: items.reduce(0) { $0 + $1.size },
            transferredBytes: 0,
            state: .running,
            isFolder: true
        )
        folderPlans[transfer.id] = items
        transfers.insert(transfer, at: 0)
        startTransfer(transfer.id)
        return transfer.id
    }

    /// Uploads files and folders (picked in the Files app, dragged from the tree, or the
    /// app's own copies of dropped items when `movingSources`) into `folder` on the host,
    /// one transfer each. Names already taken there get a number ("name 2"), as on the
    /// iPad. Throws when the host can't be reached or the folder listed; nothing starts then.
    @discardableResult
    func upload(_ urls: [URL], hostID: UUID, into folder: String, movingSources: Bool = false) async throws -> [UUID] {
        guard let host = RemoteHostStore.shared.host(id: hostID) else { throw RemoteSSHError.notConnected }
        let session = try await connectedSession(for: hostID)
        let existing = try await session.list(folder)
        var taken = Set(existing.map(\.name))
        // Ones still being uploaded there count as taken too.
        for transfer in transfers where transfer.hostID == hostID && transfer.direction != .download && transfer.state != .cancelled {
            if (transfer.remotePath as NSString).deletingLastPathComponent == folder { taken.insert(transfer.name) }
        }
        var ids: [UUID] = []
        for url in urls {
            let picked = RemoteLocalFiles.sanitizedName(url.lastPathComponent)
            let name = RemoteLocalFiles.uniqueName(for: picked.isEmpty ? "untitled" : picked) { taken.contains($0) }
            taken.insert(name)
            let transfer = Transfer(
                direction: .upload,
                hostID: hostID,
                hostName: host.name,
                remotePath: RemoteSSHSession.join(folder, name),
                name: name,
                localURL: Self.uploadStagingURL.appendingPathComponent(UUID().uuidString).appendingPathComponent(name),
                totalBytes: 0,
                transferredBytes: 0,
                state: .running
            )
            uploadSources[transfer.id] = UploadSource(url: url, moves: movingSources)
            transfers.insert(transfer, at: 0)
            startTransfer(transfer.id)
            ids.append(transfer.id)
        }
        return ids
    }

    /// Copies a remote file or folder from one host to another, through the iPad: each
    /// piece read from `sourceHostID` is written straight to `hostID`, nothing is kept on
    /// the iPad. It lands in `folder` under a free name ("name 2"), as an upload would. A
    /// folder brings `items`, as `scanRemoteFolder` listed it. Throws when the host it goes
    /// to can't be reached or the folder listed; nothing starts then.
    @discardableResult
    func relay(
        from sourceHostID: UUID,
        path: String,
        isDirectory: Bool,
        items: [RemoteFolderItem] = [],
        to hostID: UUID,
        into folder: String
    ) async throws -> UUID {
        guard let source = RemoteHostStore.shared.host(id: sourceHostID),
              let host = RemoteHostStore.shared.host(id: hostID) else { throw RemoteSSHError.notConnected }
        let session = try await connectedSession(for: hostID)
        var taken = Set(try await session.list(folder).map(\.name))
        for transfer in transfers where transfer.hostID == hostID && transfer.direction != .download && transfer.state != .cancelled {
            if (transfer.remotePath as NSString).deletingLastPathComponent == folder { taken.insert(transfer.name) }
        }
        let picked = RemoteLocalFiles.sanitizedName((path as NSString).lastPathComponent)
        let name = RemoteLocalFiles.uniqueName(for: picked.isEmpty ? "untitled" : picked) { taken.contains($0) }
        let transfer = Transfer(
            direction: .relay,
            hostID: hostID,
            hostName: host.name,
            remotePath: RemoteSSHSession.join(folder, name),
            name: name,
            localURL: Self.uploadStagingURL,
            totalBytes: items.reduce(0) { $0 + $1.size },
            transferredBytes: 0,
            state: .running,
            isFolder: isDirectory,
            source: Transfer.RelaySource(hostID: sourceHostID, hostName: source.name, path: path)
        )
        if isDirectory { folderPlans[transfer.id] = items }
        transfers.insert(transfer, at: 0)
        startTransfer(transfer.id)
        return transfer.id
    }

    /// Continues a paused transfer from where it stopped.
    func resumeTransfer(_ id: UUID) {
        guard let transfer = transfers.first(where: { $0.id == id }), transfer.resumable else { return }
        guard transfer.state != .running, transfer.state != .done else { return }
        setTransferState(id, .running)
        startTransfer(id)
    }

    func cancelTransfer(_ id: UUID) {
        transferTasks[id]?.cancel()
        transferTasks[id] = nil
        guard let transfer = transfers.first(where: { $0.id == id }) else { return }
        guard transfer.state != .done else { return }
        switch transfer.direction {
            case .download:
                folderPlans[id] = nil
                try? FileManager.default.removeItem(at: RemoteLocalFiles.partialURL(for: transfer.localURL))
            case .relay:
                folderPlans[id] = nil
                // The piece being written stays hidden on the server otherwise; a folder
                // keeps what was copied whole.
                if let partial = relayPartials.removeValue(forKey: id), let session = sessions[transfer.hostID] {
                    Task { try? await session.remove(partial, recursive: false) }
                }
            case .upload:
                if let source = uploadSources.removeValue(forKey: id), source.moves {
                    Self.removeIncoming(source.url)
                }
                try? FileManager.default.removeItem(at: transfer.localURL.deletingLastPathComponent())
                // A half-sent file stays hidden on the server otherwise.
                if let session = sessions[transfer.hostID] {
                    let partial = Self.remotePartialPath(for: transfer.remotePath)
                    Task { try? await session.remove(partial, recursive: false) }
                }
        }
        setTransferState(id, .cancelled)
    }

    func clearFinishedTransfers() {
        transfers.removeAll { $0.state == .done || $0.state == .cancelled }
    }

    private func startTransfer(_ id: UUID) {
        guard let transfer = transfers.first(where: { $0.id == id }) else { return }
        transferTasks[id] = Task { [weak self] in
            guard let self else { return }
            do {
                switch transfer.direction {
                    case .download: try await self.runDownload(transfer)
                    case .upload: try await self.runUpload(transfer)
                    case .relay: try await self.runRelay(transfer)
                }
            } catch is CancellationError {
                // Cancelled or paused; the state was already updated.
            } catch {
                // Cancelled while it was failing: stays cancelled.
                if self.transfers.first(where: { $0.id == id })?.state == .running {
                    self.setTransferState(id, .paused(RemoteSSHSession.describeFileError(error)))
                }
            }
            self.transferTasks[id] = nil
        }
    }

    private func runDownload(_ transfer: Transfer) async throws {
        if transfer.isFolder { return try await runFolderDownload(transfer) }
        let session = try await connectedSession(for: transfer.hostID)
        let partial = RemoteLocalFiles.partialURL(for: transfer.localURL)
        let fileManager = FileManager.default
        let total = (try? await session.stat(transfer.remotePath).size) ?? transfer.totalBytes
        updateTransfer(transfer.id) { $0.totalBytes = total }
        try await Self.fetch(transfer.remotePath, size: total, into: partial, session: session) { received in
            self.updateTransfer(transfer.id) { $0.transferredBytes = received }
        }
        if fileManager.fileExists(atPath: transfer.localURL.path) {
            try fileManager.removeItem(at: transfer.localURL)
        }
        try fileManager.moveItem(at: partial, to: transfer.localURL)
        updateTransfer(transfer.id) { $0.state = .done; $0.transferredBytes = max($0.transferredBytes, $0.totalBytes) }
    }

    /// Reads `remote` into `partial` (made if missing), carrying on from what it holds
    /// already; more than `size` means the file changed, and it starts over.
    /// `progress` gets the bytes there so far.
    static func fetch(
        _ remote: String,
        size: Int64,
        into partial: URL,
        session: RemoteSSHSession,
        progress: (Int64) -> Void
    ) async throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: partial.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fileManager.fileExists(atPath: partial.path) {
            fileManager.createFile(atPath: partial.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: partial)
        defer { try? handle.close() }
        var offset = try Int64(handle.seekToEnd())
        if offset > size {
            try handle.truncate(atOffset: 0)
            offset = 0
        }
        progress(offset)
        while offset < size {
            try Task.checkCancellation()
            let chunk = try await session.read(remote, offset: offset, length: downloadChunkBytes)
            if chunk.isEmpty { break }
            try handle.write(contentsOf: chunk)
            offset += Int64(chunk.count)
            progress(offset)
        }
    }

    /// A folder download: put together in a hidden "<name>.partial" folder next to where
    /// it goes, each file through its own partial (so a resumed one skips what's done and
    /// carries on with the one it was on), then renamed into place.
    private func runFolderDownload(_ transfer: Transfer) async throws {
        guard let items = folderPlans[transfer.id] else { throw RemoteSSHError.notConnected }
        let session = try await connectedSession(for: transfer.hostID)
        let fileManager = FileManager.default
        let staging = RemoteLocalFiles.partialURL(for: transfer.localURL)
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
        var finished: Int64 = 0
        for item in items {
            try Task.checkCancellation()
            let local = staging.appendingPathComponent(item.relativePath, isDirectory: item.isDirectory)
            let remote = RemoteSSHSession.join(transfer.remotePath, item.relativePath)
            if item.isDirectory {
                try fileManager.createDirectory(at: local, withIntermediateDirectories: true)
                continue
            }
            if !Self.isDownloaded(local, size: item.size) {
                let partial = RemoteLocalFiles.partialURL(for: local)
                let before = finished
                try await Self.fetch(remote, size: item.size, into: partial, session: session) { received in
                    self.updateTransfer(transfer.id) { $0.transferredBytes = before + received }
                }
                if fileManager.fileExists(atPath: local.path) { try fileManager.removeItem(at: local) }
                try fileManager.moveItem(at: partial, to: local)
            }
            finished += item.size
            updateTransfer(transfer.id) { $0.transferredBytes = finished }
        }
        // Something took the name meanwhile: never overwrite it, take the next free one.
        var destination = transfer.localURL
        if fileManager.fileExists(atPath: destination.path) {
            destination = RemoteLocalFiles.uniqueURL(for: transfer.name, in: destination.deletingLastPathComponent())
        }
        try fileManager.moveItem(at: staging, to: destination)
        folderPlans[transfer.id] = nil
        updateTransfer(transfer.id) {
            $0.localURL = destination
            $0.state = .done
            $0.transferredBytes = $0.totalBytes
        }
    }

    /// A folder download's file that a run before this one finished.
    nonisolated static func isDownloaded(_ url: URL, size: Int64) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              values.isRegularFile == true else { return false }
        return Int64(values.fileSize ?? -1) == size
    }

    /// Too much in a folder to download it in one go.
    struct FolderTooLarge: LocalizedError {
        let limit: Int
        var errorDescription: String? { String(localizable: .workbenchFolderTooManyItems(String(limit))) }
    }

    nonisolated static let folderItemLimit = 10_000

    /// Everything in the remote folder at `root`, each folder before what's in it, listed
    /// with `list`. Symbolic links (the folder they point to may be a loop, or most of the
    /// disk) and special files (a pipe would never end) are left out. More than `limit`
    /// items throws `FolderTooLarge`.
    nonisolated static func scanRemoteFolder(
        _ root: String,
        limit: Int = folderItemLimit,
        list: (String) async throws -> [RemoteFileEntry]
    ) async throws -> [RemoteFolderItem] {
        var items: [RemoteFolderItem] = []
        var pending = [""]
        while !pending.isEmpty {
            let relative = pending.removeFirst()
            let folder = relative.isEmpty ? root : RemoteSSHSession.join(root, relative)
            for entry in try await list(folder) {
                try Task.checkCancellation()
                guard !entry.isSymlink else { continue }
                let path = relative.isEmpty ? entry.name : relative + "/" + entry.name
                if entry.isDirectory {
                    items.append(RemoteFolderItem(relativePath: path, isDirectory: true, size: 0))
                    pending.append(path)
                } else if entry.isRegularFile {
                    items.append(RemoteFolderItem(relativePath: path, isDirectory: false, size: entry.size))
                }
                if items.count > limit { throw FolderTooLarge(limit: limit) }
            }
        }
        return items
    }

    // MARK: Uploads

    /// Where uploads keep their copies of what was picked: Caches/WorkbenchUploads/<id>/<name>.
    static var uploadStagingURL: URL {
        AppDirectories.caches.appendingPathComponent("WorkbenchUploads", isDirectory: true)
    }

    /// Copies a picked file or folder (security-scoped, maybe still in iCloud) to `destination`.
    nonisolated static func stage(_ source: URL, to destination: URL) throws {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        var result: Result<Void, Error> = .success(())
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &coordinationError) { readable in
            result = Result { try FileManager.default.copyItem(at: readable, to: destination) }
        }
        if let coordinationError { throw coordinationError }
        try result.get()
    }

    /// A dropped item's copy is gone (staged, or its upload cancelled): its folder goes
    /// too once nothing else of that drop is left in it.
    nonisolated static func removeIncoming(_ url: URL) {
        let fileManager = FileManager.default
        try? fileManager.removeItem(at: url)
        let folder = url.deletingLastPathComponent()
        if (try? fileManager.contentsOfDirectory(atPath: folder.path))?.isEmpty == true {
            try? fileManager.removeItem(at: folder)
        }
    }

    /// A file being uploaded is written here next to where it goes, hidden, and renamed
    /// once it's all there; a resumed upload carries on from its size.
    static func remotePartialPath(for path: String) -> String {
        let folder = (path as NSString).deletingLastPathComponent
        return RemoteSSHSession.join(folder.isEmpty ? "/" : folder, "." + (path as NSString).lastPathComponent + ".partial")
    }

    /// What's left of a file upload: where to carry on from, given how much of it is on
    /// the server already (nil: nothing). More than the file has means it changed: start over.
    nonisolated static func resumeOffset(sent: Int64?, size: Int64) -> Int64 {
        guard let sent, sent > 0, sent <= size else { return 0 }
        return sent
    }

    private func runUpload(_ transfer: Transfer) async throws {
        let id = transfer.id
        let staged = transfer.localURL
        if let source = uploadSources[id] {
            try await Task.detached {
                let fileManager = FileManager.default
                try? fileManager.removeItem(at: staged.deletingLastPathComponent())
                try fileManager.createDirectory(at: staged.deletingLastPathComponent(), withIntermediateDirectories: true)
                if source.moves {
                    try fileManager.moveItem(at: source.url, to: staged)
                    Self.removeIncoming(source.url)
                } else {
                    try Self.stage(source.url, to: staged)
                }
            }.value
            uploadSources[id] = nil
        }
        try Task.checkCancellation()
        let items = try await Task.detached { try Self.uploadItems(in: staged) }.value
        let total = items.reduce(Int64(0)) { $0 + $1.size }
        updateTransfer(id) { $0.totalBytes = total }

        let session = try await connectedSession(for: transfer.hostID)
        var finished: Int64 = 0
        for item in items {
            try Task.checkCancellation()
            let remote = item.relativePath.isEmpty
                ? transfer.remotePath
                : RemoteSSHSession.join(transfer.remotePath, item.relativePath)
            if item.isDirectory {
                // Made on an earlier try, or now.
                if (try? await session.stat(remote)) == nil {
                    try await session.makeDirectory(remote, recursive: false)
                }
                continue
            }
            // Renamed into place on an earlier try: all there.
            if (try? await session.stat(remote)) == nil {
                try await uploadFile(item.url, size: item.size, to: remote, session: session) { sent in
                    self.updateTransfer(id) { $0.transferredBytes = finished + sent }
                }
            }
            finished += item.size
            updateTransfer(id) { $0.transferredBytes = finished }
        }
        try? FileManager.default.removeItem(at: staged.deletingLastPathComponent())
        updateTransfer(id) { $0.state = .done; $0.transferredBytes = $0.totalBytes }
        NotificationCenter.default.post(
            name: .remoteFilesDidUpload,
            object: transfer.hostID,
            userInfo: ["path": transfer.remotePath]
        )
    }

    private func uploadFile(
        _ url: URL,
        size: Int64,
        to remote: String,
        session: RemoteSSHSession,
        progress: (Int64) -> Void
    ) async throws {
        let partial = Self.remotePartialPath(for: remote)
        var offset = Self.resumeOffset(sent: try? await session.stat(partial).size, size: size)
        if offset == 0 {
            // Empty files need making too; a stale partial starts over.
            try await session.write(partial, data: Data(), append: false)
        }
        progress(offset)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        while offset < size {
            try Task.checkCancellation()
            guard let chunk = try handle.read(upToCount: Self.downloadChunkBytes), !chunk.isEmpty else { break }
            try await session.write(partial, data: chunk, at: offset)
            offset += Int64(chunk.count)
            progress(offset)
        }
        try await session.move(partial, to: remote)
    }

    // MARK: Relays

    private func runRelay(_ transfer: Transfer) async throws {
        guard let source = transfer.source else { return }
        let id = transfer.id
        let from = try await connectedSession(for: source.hostID)
        let to = try await connectedSession(for: transfer.hostID)
        let items: [RemoteFolderItem]
        if transfer.isFolder {
            guard let plan = folderPlans[id] else { throw RemoteSSHError.notConnected }
            items = [RemoteFolderItem(relativePath: "", isDirectory: true, size: 0)] + plan
        } else {
            let size = try await from.stat(source.path).size
            updateTransfer(id) { $0.totalBytes = size }
            items = [RemoteFolderItem(relativePath: "", isDirectory: false, size: size)]
        }
        var finished: Int64 = 0
        for item in items {
            try Task.checkCancellation()
            let target = item.relativePath.isEmpty
                ? transfer.remotePath
                : RemoteSSHSession.join(transfer.remotePath, item.relativePath)
            if item.isDirectory {
                // Made on an earlier try, or now.
                if (try? await to.stat(target)) == nil {
                    try await to.makeDirectory(target, recursive: false)
                }
                continue
            }
            // Renamed into place on an earlier try: all there.
            if (try? await to.stat(target)) == nil {
                let origin = item.relativePath.isEmpty
                    ? source.path
                    : RemoteSSHSession.join(source.path, item.relativePath)
                let before = finished
                relayPartials[id] = Self.remotePartialPath(for: target)
                try await Self.relayFile(origin, size: item.size, from: from, to: target, on: to) { sent in
                    self.updateTransfer(id) { $0.transferredBytes = before + sent }
                }
                relayPartials[id] = nil
            }
            finished += item.size
            updateTransfer(id) { $0.transferredBytes = finished }
        }
        folderPlans[id] = nil
        updateTransfer(id) { $0.state = .done; $0.transferredBytes = $0.totalBytes }
        NotificationCenter.default.post(
            name: .remoteFilesDidUpload,
            object: transfer.hostID,
            userInfo: ["path": transfer.remotePath]
        )
    }

    /// The agent's `cp` from one host to another (bash under /remote): `path` on
    /// `sourceHostID` goes to exactly `destination` on `hostID`, replacing a file there,
    /// a folder with all it holds. Shown in the transfers panel while it runs; returns
    /// when it's done. Cancelling it there, or the command, stops it.
    func relayForAgent(from sourceHostID: UUID, path: String, to hostID: UUID, destination: String) async throws {
        guard let source = RemoteHostStore.shared.host(id: sourceHostID),
              let host = RemoteHostStore.shared.host(id: hostID) else { throw RemoteSSHError.notConnected }
        let from = try await connectedSession(for: sourceHostID)
        let to = try await connectedSession(for: hostID)
        let info = try await from.stat(path)
        var items = [RemoteFolderItem(relativePath: "", isDirectory: info.isDirectory, size: info.isDirectory ? 0 : info.size)]
        if info.isDirectory {
            items += try await Self.scanRemoteFolder(path) { try await from.list($0) }
        }
        let transfer = Transfer(
            direction: .relay,
            hostID: hostID,
            hostName: host.name,
            remotePath: destination,
            name: (destination as NSString).lastPathComponent,
            localURL: Self.uploadStagingURL,
            totalBytes: items.reduce(0) { $0 + $1.size },
            transferredBytes: 0,
            state: .running,
            isFolder: info.isDirectory,
            source: Transfer.RelaySource(hostID: sourceHostID, hostName: source.name, path: path),
            resumable: false
        )
        let id = transfer.id
        transfers.insert(transfer, at: 0)
        let work = Task { [weak self] in
            guard let self else { return }
            var finished: Int64 = 0
            for item in items {
                try Task.checkCancellation()
                let target = item.relativePath.isEmpty ? destination : RemoteSSHSession.join(destination, item.relativePath)
                if item.isDirectory {
                    if (try? await to.stat(target))?.isDirectory != true {
                        try await to.makeDirectory(target, recursive: true)
                    }
                    continue
                }
                let origin = item.relativePath.isEmpty ? path : RemoteSSHSession.join(path, item.relativePath)
                let before = finished
                self.relayPartials[id] = Self.remotePartialPath(for: target)
                try await Self.relayFile(origin, size: item.size, from: from, to: target, on: to, replacing: true) { sent in
                    self.updateTransfer(id) { $0.transferredBytes = before + sent }
                }
                self.relayPartials[id] = nil
                finished += item.size
            }
        }
        // Cancelled from the panel (or the app going to the background) through this.
        transferTasks[id] = Task {
            await withTaskCancellationHandler { _ = await work.result } onCancel: { work.cancel() }
        }
        do {
            try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
            transferTasks[id] = nil
            updateTransfer(id) { $0.state = .done; $0.transferredBytes = $0.totalBytes }
        } catch {
            transferTasks[id] = nil
            if let partial = relayPartials.removeValue(forKey: id), let session = sessions[hostID] {
                Task { try? await session.remove(partial, recursive: false) }
            }
            if transfers.first(where: { $0.id == id })?.state == .running {
                setTransferState(id, error is CancellationError ? .cancelled : .paused(RemoteSSHSession.describeFileError(error)))
            }
            throw error
        }
    }

    /// Copies `origin` on `source` to `target` on `destination`, a piece at a time, into a
    /// hidden partial renamed once it's all there; a resumed one carries on from the
    /// partial's size. `replacing` (the agent's cp): starts afresh, and a file already at
    /// `target` is replaced. The next piece is read while this one is written (two
    /// machines, two connections), so it goes about as fast as the slower side.
    static func relayFile(
        _ origin: String,
        size: Int64,
        from source: RemoteSSHSession,
        to target: String,
        on destination: RemoteSSHSession,
        replacing: Bool = false,
        progress: (Int64) -> Void
    ) async throws {
        let partial = remotePartialPath(for: target)
        var offset = replacing ? 0 : resumeOffset(sent: try? await destination.stat(partial).size, size: size)
        if offset == 0 {
            // Empty files need making too; a stale partial starts over.
            try await destination.write(partial, data: Data(), append: false)
        }
        progress(offset)
        let length = downloadChunkBytes
        @Sendable func piece(at offset: Int64) async throws -> Data {
            offset < size ? try await source.read(origin, offset: offset, length: length) : Data()
        }
        var chunk = try await piece(at: offset)
        while !chunk.isEmpty {
            try Task.checkCancellation()
            let next = offset + Int64(chunk.count)
            async let following = piece(at: next)
            try await destination.write(partial, data: chunk, at: offset)
            offset = next
            progress(offset)
            chunk = try await following
        }
        // An SFTP rename doesn't replace what's there.
        if replacing, let existing = try? await destination.stat(target), !existing.isDirectory {
            try await destination.remove(target, recursive: false)
        }
        try await destination.move(partial, to: target)
    }

    struct RemoteFolderItem: Equatable, Sendable {
        /// Its path inside the folder.
        var relativePath: String
        var isDirectory: Bool
        var size: Int64
    }

    struct UploadItem: Equatable, Sendable {
        /// "" for the picked item itself, else its path inside the picked folder.
        var relativePath: String
        var url: URL
        var isDirectory: Bool
        var size: Int64
    }

    /// The picked item, and for a folder everything in it, each folder before what's in it.
    /// Symbolic links are left out: the server would get the file they point to, or a
    /// loop.
    nonisolated static func uploadItems(in root: URL) throws -> [UploadItem] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
        let values = try root.resourceValues(forKeys: keys)
        guard values.isDirectory == true else {
            return [UploadItem(relativePath: "", url: root, isDirectory: false, size: Int64(values.fileSize ?? 0))]
        }
        var items = [UploadItem(relativePath: "", url: root, isDirectory: true, size: 0)]
        let base = root.standardizedFileURL.resolvingSymlinksInPath().path
        let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys))
        while let url = enumerator?.nextObject() as? URL {
            let values = try url.resourceValues(forKeys: keys)
            if values.isSymbolicLink == true { continue }
            let path = url.standardizedFileURL.resolvingSymlinksInPath().path
            guard path.hasPrefix(base + "/") else { continue }
            items.append(UploadItem(
                relativePath: String(path.dropFirst(base.count + 1)),
                url: url,
                isDirectory: values.isDirectory == true,
                size: values.isDirectory == true ? 0 : Int64(values.fileSize ?? 0)
            ))
        }
        return items
    }

    private func setTransferState(_ id: UUID, _ state: Transfer.State) {
        updateTransfer(id) { $0.state = state }
    }

    private func updateTransfer(_ id: UUID, _ change: (inout Transfer) -> Void) {
        guard let index = transfers.firstIndex(where: { $0.id == id }) else { return }
        change(&transfers[index])
    }
}

extension Notification.Name {
    /// Posted when an upload finished. `object` is the host's id, `userInfo["path"]`
    /// the path of what was uploaded on it.
    static let remoteFilesDidUpload = Notification.Name("RemoteFilesDidUpload")
    /// Posted when the agent wrote, moved or deleted files on a remote host or ran a
    /// command there. `object` is the host's id.
    static let remoteFilesMayHaveChanged = Notification.Name("RemoteFilesMayHaveChanged")
}

/// This device's side of transfers: the app's Documents folder (the Files app shows it on
/// the iPad), with downloads in Documents/Downloads.
enum RemoteLocalFiles {
    /// With symlinks resolved, so every path the workbench compares has the same
    /// prefix (on a device the container can show up as /var/… or /private/var/…).
    /// Fixed for the life of the process, and read on every tree render.
    static let rootURL: URL = {
        AppDirectories.documents.standardizedFileURL.resolvingSymlinksInPath()
    }()

    /// `url` in the same form as `rootURL` and the tree's paths. Only the parent is
    /// resolved, so a symlink keeps its own name instead of turning into its target.
    static func canonical(_ url: URL) -> URL {
        let standardized = url.standardizedFileURL
        let parent = standardized.deletingLastPathComponent().resolvingSymlinksInPath()
        let candidate = parent.appendingPathComponent(standardized.lastPathComponent)
        let root = rootURL
        // The root itself resolves through its parent, which may differ from `rootURL`.
        if candidate.path == root.path || standardized.resolvingSymlinksInPath().path == root.path {
            return root
        }
        return candidate
    }

    static func isInside(_ path: String) -> Bool {
        let root = rootURL.path
        return path == root || path.hasPrefix(root + "/")
    }

    static var downloadsURL: URL {
        let url = rootURL.appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func partialURL(for destination: URL) -> URL {
        destination.deletingLastPathComponent()
            .appendingPathComponent("." + destination.lastPathComponent + ".partial")
    }

    /// "name.ext", then "name 2.ext", "name 3.ext"… so downloads never overwrite.
    static func uniqueDownloadURL(for name: String) -> URL {
        uniqueURL(for: name, in: downloadsURL)
    }

    /// A free name in `directory`: "name.ext", then "name 2.ext"… Folders count too.
    static func uniqueURL(for name: String, in directory: URL) -> URL {
        directory.appendingPathComponent(uniqueName(for: name) {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
        })
    }

    /// No path separators; a leading dot would hide the file from the tree.
    static func sanitizedName(_ name: String) -> String {
        var cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        return cleaned
    }

    /// "name.ext" unless `isTaken`, then "name 2.ext", "name 3.ext"…
    static func uniqueName(for name: String, isTaken: (String) -> Bool) -> String {
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var candidate = name
        var index = 2
        while isTaken(candidate) {
            candidate = ext.isEmpty ? "\(base) \(index)" : "\(base) \(index).\(ext)"
            index += 1
        }
        return candidate
    }
}
