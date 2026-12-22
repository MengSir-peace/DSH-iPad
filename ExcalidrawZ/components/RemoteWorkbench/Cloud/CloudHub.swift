//
//  CloudHub.swift
//  ExcalidrawZ
//
//  What the App knows about each connected drive: whether its Agent's sandbox runs, its tasks, its
//  folders, and its file table. The sidebar, the task list, the status bar and the location
//  menu all read this. Looking at anything here never moves the Agent or starts the cloud.
//

#if os(iOS)
import Combine
import Foundation
import UIKit

/// A session as the interface shows it.
struct CloudTask: Identifiable, Equatable, Sendable {
    let workspace: CloudWorkspace
    let session: CloudSessionInfo

    var id: String { session.id }
    var title: String { session.title?.isEmpty == false ? session.title! : String(localizable: .workbenchUntitledConversation) }
    var needsYou: Bool { workspace.needsYou(session.id) }
    var isRunning: Bool { workspace.isRunning(session.id) }
}

/// A top-level folder of the drive.
struct CloudFolder: Identifiable, Equatable, Sendable {
    let name: String

    var id: String { name }
}

/// A folder's latest revision as a tree. Rows are the same nodes the other trees use, with
/// paths as they are on the computer.
struct CloudTree: Equatable, Sendable {
    var rev: Int
    var syncedAt: Double?
    /// By the folder's path relative to the root ("" is the root).
    var children: [String: [WorkbenchNode]] = [:]
    /// By relative path.
    var shas: [String: String] = [:]

    init(revision: CloudRevision, root: String) {
        rev = revision.rev
        syncedAt = revision.createdAt
        var folders: Set<String> = [""]
        var entries: [String: [WorkbenchNode]] = [:]
        for (path, entry) in revision.files {
            // A link shows as the file it points at; one pointing nowhere known isn't shown.
            var file = entry
            if entry.type == "link" {
                guard let target = entry.target, let resolved = Self.resolve(target, from: path), let found = revision.files[resolved], found.sha != nil else { continue }
                file = found
            }
            guard let sha = file.sha else { continue }
            shas[path] = sha
            let parts = path.split(separator: "/").map(String.init)
            for depth in 1..<max(parts.count, 1) {
                let folder = parts[..<depth].joined(separator: "/")
                if folders.insert(folder).inserted {
                    let parent = parts[..<(depth - 1)].joined(separator: "/")
                    entries[parent, default: []].append(WorkbenchNode(name: parts[depth - 1], path: root + "/" + folder, isDirectory: true, size: 0, modified: nil))
                }
            }
            let parent = parts.dropLast().joined(separator: "/")
            entries[parent, default: []].append(WorkbenchNode(name: parts.last ?? path, path: root + "/" + path, isDirectory: false, size: file.size ?? 0, modified: nil))
        }
        children = entries.mapValues { nodes in
            nodes.sorted {
                if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        }
    }

    private static func resolve(_ target: String, from path: String) -> String? {
        var parts = path.split(separator: "/").dropLast().map(String.init)
        for part in target.split(separator: "/").map(String.init) {
            if part == ".." {
                guard !parts.isEmpty else { return nil }
                parts.removeLast()
            } else if part != "." {
                parts.append(part)
            }
        }
        return parts.joined(separator: "/")
    }
}

/// The small cards the cloud features open, one at a time.
enum CloudPrompt: Identifiable, Equatable {
    /// A drive's settings: its devices, folders and model.
    case settings(driveID: String)
    /// A new folder in a drive; nil asks which one when there are several.
    case newFolder(driveID: String?)
    /// Then carries on with what was waiting for the model.
    case model(then: CloudResume?)
    /// A drive in the person's own bucket.
    case addDrive

    var id: String {
        switch self {
            case .settings(let driveID): return "settings|" + driveID
            case .newFolder: return "newFolder"
            case .model: return "model"
            case .addDrive: return "addDrive"
        }
    }

    var size: CGSize {
        switch self {
            case .settings: return CGSize(width: 580, height: 640)
            case .newFolder: return CGSize(width: 480, height: 400)
            case .model: return CGSize(width: 500, height: 520)
            case .addDrive: return CGSize(width: 500, height: 680)
        }
    }
}

/// A drive's connection, as a host's is shown: the dot and the words on its card.
enum CloudDriveConnection: Equatable {
    case connected
    case connecting
    case failed(String)
    case disconnected
}

/// Something a card can pick up again once it's dealt with.
enum CloudResume: Equatable {
    case continueTask(conversationID: String)
    case newTask(workspaceID: String)
}

@MainActor
final class CloudHub: ObservableObject {
    static let shared = CloudHub()

    /// What was last read of one drive.
    struct DriveState: Equatable {
        var workspace: CloudWorkspace?
        /// How full the drive is; nil until it has been asked.
        var usage: CloudUsage?
        /// Why the last refresh failed; the lists keep what they last had.
        var error: String?
        /// The model the drive's tasks run on.
        var modelName: String?
        var modelCheckedAt: Date?
        /// Read once at least, or failed: no longer "connecting".
        var answered = false
    }

    /// By drive id: the connected drives only.
    @Published private(set) var states: [String: DriveState] = [:]
    /// By workspace id.
    @Published private(set) var trees: [String: CloudTree] = [:]
    @Published var prompt: CloudPrompt?
    @Published private(set) var collapsed: Set<String> = []
    @Published private(set) var expanded: Set<String> = []

    /// One per connected drive, while the workbench is on screen.
    private var watchers: [String: Task<Void, Never>] = [:]
    private var isStarted = false
    private var settingsObserver: AnyCancellable?
    private var loadingTrees: Set<String> = []

    private var settings: CloudSettings { CloudSettings.shared }

    /// Keeps the lists fresh while the workbench is on screen: each connected drive refreshes after
    /// every event in its bucket. Drives connected, disconnected, added or removed meanwhile follow.
    func start() {
        guard !isStarted else { return }
        isStarted = true
        watchAppForSolo()
        settingsObserver = settings.$drives.combineLatest(settings.$disconnectedDriveIDs)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _ in self?.reconcile() }
        reconcile()
    }

    func stop() {
        isStarted = false
        settingsObserver = nil
        for watcher in watchers.values { watcher.cancel() }
        watchers = [:]
    }

    /// A watcher for every connected drive and none for the rest; what's known of a drive that's
    /// gone or disconnected goes, and so does the link to its sandbox.
    private func reconcile() {
        let connected = Set(settings.connectedDrives.map(\.id))
        for (id, watcher) in watchers where !connected.contains(id) {
            watcher.cancel()
            watchers[id] = nil
        }
        for id in states.keys where !connected.contains(id) { forget(id) }
        guard isStarted else { return }
        for id in connected where watchers[id] == nil { watchers[id] = watch(id) }
    }

    private func forget(_ driveID: String) {
        guard let workspaceID = states[driveID]?.workspace?.id else {
            states[driveID] = nil
            return
        }
        states[driveID] = nil
        trees[workspaceID] = nil
        Task { await DshCloudBackend.shared.drop(workspaceID) }
    }

    private func watch(_ driveID: String) -> Task<Void, Never> {
        Task { [weak self] in
            var seq = 0
            while !Task.isCancelled {
                guard let self, let client = self.settings.client(for: driveID) else { return }
                await self.refresh(driveID)
                do {
                    seq = try await client.waitForEvents(after: seq, waitMs: 20_000)
                } catch is CancellationError {
                    return
                } catch {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                }
            }
        }
    }

    private var soloObservers: [NSObjectProtocol] = []

    /// A drive with no control plane has nobody else to end its sandbox: going to the background
    /// shortens its time unless a turn runs, and coming back stops sandboxes left over.
    private func watchAppForSolo() {
        guard soloObservers.isEmpty else { return }
        let center = NotificationCenter.default
        soloObservers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                let solos = CloudSettings.shared.connectedSolos
                guard !solos.isEmpty else { return }
                let task = UIApplication.shared.beginBackgroundTask(withName: "solo-timeout")
                for solo in solos { await solo.touch(.background) }
                UIApplication.shared.endBackgroundTask(task)
            }
        })
        soloObservers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                for solo in CloudSettings.shared.connectedSolos { await solo.cleanUp() }
            }
        })
        Task { for solo in settings.connectedSolos { await solo.cleanUp() } }
    }

    // MARK: Refreshing

    /// Every connected drive.
    func refresh() async {
        for drive in settings.connectedDrives { await refresh(drive.id) }
    }

    /// The drive a workspace belongs to.
    func refresh(workspaceID: String) async {
        guard let drive = settings.drive(forWorkspace: workspaceID) else { return }
        await refresh(drive.id)
    }

    func refresh(_ driveID: String) async {
        guard settings.isConnected(driveID), let client = settings.client(for: driveID) else {
            if settings.drive(id: driveID) != nil, settings.isConnected(driveID) {
                states[driveID] = DriveState(error: CloudError.notConfigured.message, answered: true)
            } else if states[driveID] != nil {
                forget(driveID)
            }
            return
        }
        do {
            // The drive is the one workspace: its folders are directories in it.
            let fresh = try await client.drive()
            let used = try? await client.usage()
            // Disconnected while this was on its way: what it read isn't wanted.
            guard settings.isConnected(driveID) else { return }
            var state = states[driveID] ?? DriveState()
            state.workspace = fresh
            if let used { state.usage = used }
            state.error = nil
            state.answered = true
            if state != states[driveID] { states[driveID] = state }
            await refreshModel(driveID)
            loadTree(fresh)
        } catch is CancellationError {
        } catch {
            guard settings.isConnected(driveID) else { return }
            var state = states[driveID] ?? DriveState()
            state.error = (error as? CloudError)?.message ?? RemoteSSHSession.describe(error)
            state.answered = true
            states[driveID] = state
        }
    }

    /// Every connected drive's model; asked again after a while, or right away when it was just changed here.
    func refreshModel(force: Bool = false) async {
        for drive in settings.connectedDrives { await refreshModel(drive.id, force: force) }
    }

    func refreshModel(_ driveID: String, force: Bool = false) async {
        guard let client = settings.client(for: driveID), states[driveID] != nil else { return }
        if !force, let checked = states[driveID]?.modelCheckedAt, Date().timeIntervalSince(checked) < 300 { return }
        states[driveID]?.modelCheckedAt = Date()
        if let model = await client.modelSettings().model, states[driveID]?.modelName != model { states[driveID]?.modelName = model }
    }

    // MARK: Reading

    /// The connected drives' workspaces, in the order the drives were added.
    var workspaces: [CloudWorkspace] { settings.connectedDrives.compactMap { states[$0.id]?.workspace } }

    func workspace(_ id: String?) -> CloudWorkspace? {
        guard let id else { return nil }
        return states.values.lazy.compactMap(\.workspace).first { $0.id == id }
    }

    /// A drive's one workspace, once read.
    func workspace(ofDrive driveID: String) -> CloudWorkspace? { states[driveID]?.workspace }

    func usage(ofDrive driveID: String) -> CloudUsage? { states[driveID]?.usage }

    /// The model a workspace's tasks run on.
    func modelName(forWorkspace workspaceID: String) -> String? {
        settings.drive(forWorkspace: workspaceID).flatMap { states[$0.id]?.modelName }
    }

    /// Connected and read; connecting until the first answer; failed with why; or disconnected here.
    func connection(_ drive: CloudDrive) -> CloudDriveConnection {
        guard settings.isConnected(drive.id) else { return .disconnected }
        guard let state = states[drive.id], state.answered else { return .connecting }
        if let error = state.error { return .failed(error) }
        return .connected
    }

    /// What to call a workspace: by the name its drive has on this device.
    func name(of workspace: CloudWorkspace) -> String {
        settings.drive(forWorkspace: workspace.id)?.name ?? workspace.name
    }

    /// A drive's folders: made ones, and every top-level directory with files.
    func folders(in workspace: CloudWorkspace) -> [CloudFolder] {
        var names = Set(workspace.folders ?? [])
        for node in trees[workspace.id]?.children[""] ?? [] where node.isDirectory { names.insert(node.name) }
        return names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map(CloudFolder.init(name:))
    }

    /// Files at a drive's top level, outside any folder: an Agent working on the whole drive may leave some.
    func looseFiles(in workspace: CloudWorkspace) -> [WorkbenchNode] {
        (trees[workspace.id]?.children[""] ?? []).filter { !$0.isDirectory }
    }

    /// "云端 · 休息中，发消息时自动唤醒", "云端 · 工作中".
    func statusText(for workspace: CloudWorkspace) -> String { workspace.statusText }

    // MARK: Tasks

    /// Every connected drive's tasks, the ones waiting on a person first, then the latest.
    var tasks: [CloudTask] { Self.sortedTasks(workspaces) }

    nonisolated static func sortedTasks(_ workspaces: [CloudWorkspace]) -> [CloudTask] {
        workspaces.flatMap { workspace in workspace.sortedSessions.map { CloudTask(workspace: workspace, session: $0) } }
            .sorted {
                if $0.needsYou != $1.needsYou { return $0.needsYou }
                return ($0.session.updatedAt ?? 0) > ($1.session.updatedAt ?? 0)
            }
    }

    var needsYouCount: Int { tasks.filter(\.needsYou).count }

    // MARK: Tree

    func isCollapsed(_ key: String) -> Bool { collapsed.contains(key) }

    func setCollapsed(_ key: String, _ isCollapsed: Bool) {
        if isCollapsed {
            collapsed.insert(key)
        } else {
            collapsed.remove(key)
            if let workspace = workspace(key) { loadTree(workspace) }
        }
    }

    /// A folder of a drive shown open in "文件": closed until a person opens it.
    func isOpen(_ workspaceID: String) -> Bool { isExpanded(workspaceID, "") }
    func setOpen(_ workspaceID: String, _ open: Bool) {
        if open != isOpen(workspaceID) { toggleExpanded(workspaceID, "") }
        if open, let workspace = workspace(workspaceID) { loadTree(workspace) }
    }

    /// A drive's own section, folded away as a whole.
    nonisolated static func sectionKey(_ driveID: String) -> String { "drive|" + driveID }

    func isExpanded(_ workspaceID: String, _ relative: String) -> Bool {
        expanded.contains(workspaceID + "|" + relative)
    }

    func toggleExpanded(_ workspaceID: String, _ relative: String) {
        let key = workspaceID + "|" + relative
        if !expanded.insert(key).inserted { expanded.remove(key) }
    }

    private func loadTree(_ workspace: CloudWorkspace) {
        guard workspace.rev > 0, trees[workspace.id]?.rev != workspace.rev, !loadingTrees.contains(workspace.id),
              let client = settings.client(forWorkspace: workspace.id) else { return }
        loadingTrees.insert(workspace.id)
        let (id, root) = (workspace.id, workspace.path)
        Task { [weak self] in
            let tree = try? await Task.detached(priority: .userInitiated) {
                CloudTree(revision: try await client.revision(workspaceID: id), root: root)
            }.value
            guard let self else { return }
            self.loadingTrees.remove(id)
            if let tree, self.workspace(id) != nil { self.trees[id] = tree }
        }
    }

    // MARK: Files named in chat

    /// The tab for a file an Agent named in a cloud task's chat: a path inside the folder
    /// ("output/a.pptx"), or the folder's path where the Agent ran plus one. Reads the folder's
    /// latest revision when the tree here is older. nil when it isn't among the folder's files.
    func fileTab(workspaceID: String, link: String) async -> WorkbenchTab? {
        guard let workspace = workspace(workspaceID), let relative = Self.relativePath(link, in: workspace) else { return nil }
        var tree = trees[workspaceID]
        if tree?.rev != workspace.rev, let client = settings.client(forWorkspace: workspaceID),
           let revision = try? await client.revision(workspaceID: workspaceID) {
            let fresh = CloudTree(revision: revision, root: workspace.path)
            trees[workspaceID] = fresh
            tree = fresh
        }
        guard let tree, let sha = tree.shas[relative] else { return nil }
        let node = WorkbenchNode(name: (relative as NSString).lastPathComponent, path: workspace.path + "/" + relative, isDirectory: false, size: 0, modified: nil)
        let parent = (relative as NSString).deletingLastPathComponent
        let listed = tree.children[parent]?.first { $0.path == node.path } ?? node
        return .syncedFile(SyncedFileRef(workspaceID: workspace.id, folderName: workspace.name, sha: sha, node: listed, syncedAt: tree.syncedAt, isLatestInCloud: workspace.isInCloud))
    }

    /// A link's path inside the drive: relative as written, or absolute under the drive's path in
    /// the sandbox. nil for anything else.
    nonisolated static func relativePath(_ link: String, in workspace: CloudWorkspace) -> String? {
        var path = link.removingPercentEncoding ?? link
        if let cut = path.firstIndex(where: { $0 == "#" || $0 == "?" }) { path = String(path[..<cut]) }
        if path.hasPrefix("file://") { path.removeFirst("file://".count) }
        if path.hasPrefix("/") {
            guard path.hasPrefix(workspace.path + "/") else { return nil }
            path.removeFirst(workspace.path.count + 1)
        }
        while path.hasPrefix("./") { path.removeFirst(2) }
        return path.isEmpty || path.hasPrefix("../") ? nil : path
    }

    // MARK: Notices

    func resolve(_ notice: CloudNotice, in workspaceID: String, action: String) {
        guard let client = settings.client(forWorkspace: workspaceID), let driveID = settings.drive(forWorkspace: workspaceID)?.id else { return }
        Task {
            do {
                try await client.resolveNotice(workspaceID: workspaceID, noticeID: notice.id, action: action)
            } catch {
                self.states[driveID]?.error = (error as? CloudError)?.message ?? RemoteSSHSession.describe(error)
            }
            await self.refresh(driveID)
        }
    }
}

/// File bodies from the control plane, kept on disk by hash: what a preview or a share reads.
actor CloudBlobStore {
    static let shared = CloudBlobStore()

    private var pending: [String: Task<URL, Error>] = [:]

    private nonisolated var folder: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("WorkbenchSyncedFiles", isDirectory: true)
    }

    /// A file of a drive's workspace, by its hash.
    func fileURL(sha: String, workspaceID: String) async throws -> URL {
        let url = folder.appendingPathComponent(sha)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        if let running = pending[sha] { return try await running.value }
        let folder = folder
        let task = Task<URL, Error> {
            guard let client = await CloudSettings.shared.client(forWorkspace: workspaceID) else { throw CloudError.notConfigured }
            let data = try await client.blob(sha: sha)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return url
        }
        pending[sha] = task
        defer { pending[sha] = nil }
        return try await task.value
    }

    /// A copy under the file's own name, for what needs one (Quick Look, sharing).
    func namedCopy(sha: String, name: String, workspaceID: String) async throws -> URL {
        let source = try await fileURL(sha: sha, workspaceID: workspaceID)
        let directory = folder.appendingPathComponent("named-" + sha.prefix(16), isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.copyItem(at: source, to: url)
        }
        return url
    }
}
#endif
