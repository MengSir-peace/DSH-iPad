//
//  RemoteWorkbenchState.swift
//  ExcalidrawZ
//
//  远程工作台(iPad)的界面状态:左侧显示中的远程主机和它们的文件树、中间的标签页、底部面板。
//  iPad 自己的文件不在树里;从远程下载的文件在 Documents/Downloads(「文件」App 里看得到),
//  可以在标签里打开。
//

import SwiftUI
import Combine
import UniformTypeIdentifiers

/// A machine the sidebar can show: a remote host.
enum WorkbenchHostSelection: Hashable {
    case remote(UUID)
}

/// A row's place: which machine's tree, and the path in it. Two machines can both have
/// an `/etc`, so a path alone doesn't name a row.
struct WorkbenchTreeLocation: Hashable {
    var host: WorkbenchHostSelection
    var path: String

    /// The row's id in the tree (also the listing cache key).
    var key: String { RemoteWorkbenchState.key(host, path) }

    init(host: WorkbenchHostSelection, path: String) {
        self.host = host
        self.path = path
    }

    /// Back from `key` ("<host id>|/…"), as a dragged row carries it.
    init?(key: String) {
        guard let bar = key.firstIndex(of: "|"), let id = UUID(uuidString: String(key[..<bar])) else { return nil }
        host = .remote(id)
        path = String(key[key.index(after: bar)...])
    }
}

/// What dropping something on the tree does, by where it came from and where it lands.
enum WorkbenchDropAction: Equatable {
    /// From another app: uploaded to the host.
    case add(into: WorkbenchTreeLocation)
    /// A row onto another folder of the same machine.
    case move(WorkbenchTreeLocation, into: String)
    /// A remote row onto another remote host's folder: a copy goes there through the
    /// iPad, the original stays.
    case relay(WorkbenchTreeLocation, into: WorkbenchTreeLocation)
}

/// A tree row as shown: the node, whose machine it's on, plus its indent level.
struct WorkbenchVisibleRow: Identifiable {
    var host: WorkbenchHostSelection
    var node: WorkbenchNode
    var depth: Int
    var id: String { RemoteWorkbenchState.key(host, node.path) }
}

/// One row of the file tree.
struct WorkbenchNode: Identifiable, Hashable {
    var id: String { path }
    var name: String
    var path: String
    var isDirectory: Bool
    var size: Int64
    var modified: Date?
}

enum WorkbenchTab: Identifiable, Hashable {
    case remoteFile(hostID: UUID, node: WorkbenchNode)
    /// A file downloaded to the iPad (Documents/Downloads).
    case localFile(node: WorkbenchNode)
    /// A synced folder's file as of its latest revision: read-only.
    case syncedFile(SyncedFileRef)

    var id: String {
        switch self {
            case .remoteFile(let hostID, let node): return "remote:\(hostID.uuidString):\(node.path)"
            case .localFile(let node): return "local:\(node.path)"
            case .syncedFile(let ref): return "synced:\(ref.workspaceID):\(ref.node.path)"
        }
    }

    var title: String {
        switch self {
            case .remoteFile(_, let node), .localFile(let node): return node.name
            case .syncedFile(let ref): return ref.node.name
        }
    }

    var node: WorkbenchNode? {
        switch self {
            case .remoteFile(_, let node), .localFile(let node): return node
            case .syncedFile(let ref): return ref.node
        }
    }
}

/// Something running on a row (a remote delete or move, a file fetched to share): the
/// row dims and shows a spinner, or how far along it is when that's known.
struct WorkbenchRowActivity: Equatable {
    var fraction: Double?
}

/// A remote file being fetched to the iPad to share or Quick Look, with how far along.
struct WorkbenchPreparing: Equatable {
    var location: WorkbenchTreeLocation
    var name: String
    var fraction: Double?
}

/// An open remote file's size and date, to tell when it changed on the server.
struct RemoteFileStamp: Equatable {
    var size: Int64
    var modified: Date?

    static let gone = RemoteFileStamp(size: -1, modified: nil)
}

/// Why an import, an upload or a new folder didn't work.
struct WorkbenchAlert: Identifiable, Equatable {
    let id = UUID()
    var title: String
    var message: String
}

/// A question before something big starts (a large folder download): `perform` on yes.
struct WorkbenchConfirmation: Identifiable {
    let id = UUID()
    var title: String
    var message: String
    var actionTitle: String
    var perform: () -> Void
}

@MainActor
final class RemoteWorkbenchState: ObservableObject {
    enum Segment: Hashable { case files, hosts }
    enum PanelTab: Hashable { case commands, transfers }
    enum RemoteRoot: Hashable { case home, root }
    /// How the window's width is used. Wide: sidebar, tabs and the agent side by side.
    /// Medium (portrait, half of a split): the sidebar becomes a drawer. Narrow (a third of
    /// a split, Slide Over): one of sidebar, tabs and agent at a time.
    enum Layout: Hashable { case wide, medium, narrow }
    /// What a narrow window shows.
    enum Pane: Hashable { case browse, editor, agent }

    @Published var segment: Segment = .files
    /// Set by the view from the window's width.
    @Published var layout: Layout = .wide {
        didSet { if layout != .medium { isSidebarDrawerOpen = false } }
    }
    /// The sidebar slid over the tabs and the agent, in a medium window.
    @Published var isSidebarDrawerOpen = false
    @Published var narrowPane: Pane = .agent
    /// The machines whose trees the sidebar shows, restored on launch. Read it through
    /// `shownHosts`, which puts them in order and drops deleted hosts.
    @Published private(set) var shown: Set<WorkbenchHostSelection> = RemoteWorkbenchState.restoredShown() {
        didSet { Self.storeShown(shown) }
    }
    /// Machines whose section in the tree is folded up.
    @Published private(set) var collapsedHosts: Set<WorkbenchHostSelection> = []
    /// Where each remote host's tree starts; `~` unless chosen otherwise.
    @Published private(set) var remoteRoots: [UUID: RemoteRoot] = [:]
    @Published var showsHiddenFiles = false
    @Published private(set) var tabs: [WorkbenchTab] = [] {
        didSet {
            // Nothing left to edit: back to the files the next one is picked from.
            if tabs.isEmpty, narrowPane == .editor { narrowPane = .browse }
        }
    }
    @Published private(set) var activeTabID: String?
    /// Bumped when an open file changed, so its preview reads it again.
    @Published private(set) var revisions: [String: Int] = [:]
    @Published var isPanelOpen = false
    @Published var panelTab: PanelTab = .commands
    @Published var isAddHostPresented = false

    @Published private(set) var expanded: Set<String> = []
    @Published private(set) var listings: [String: [WorkbenchNode]] = [:]
    @Published private(set) var listingErrors: [String: String] = [:]
    @Published private(set) var loading: Set<String> = []
    /// Remote files added while the user looked elsewhere (uploads, new folders), by row
    /// key; they show a "新" badge.
    @Published private(set) var freshRemoteKeys: Set<String> = []
    @Published private(set) var remoteHomes: [UUID: String] = [:]
    /// The selected row: the folder or file tapped last, or what an upload landed in. nil is
    /// the top of the trees ("+" then adds to the top of each host).
    @Published private(set) var selected: WorkbenchTreeLocation?
    /// The row whose long-press menu is up, or what its action opened (share sheet, delete
    /// confirmation, name prompt, file picker): lit instead of the selection until it's done.
    @Published private(set) var menuRow: WorkbenchTreeLocation?
    /// The tree row being dragged, for the drop highlight. The drop itself reads the row
    /// from the drag, so a cancelled drag leaving this behind is harmless.
    @Published var dragging: WorkbenchTreeLocation?
    /// The folder a drag over the tree would drop into; the tree highlights it together
    /// with what's shown inside it. nil: no drag, or nowhere it can go.
    @Published private(set) var dropTarget: WorkbenchTreeLocation?
    /// The folder the file picker imports (or uploads) into; nil while it's closed.
    @Published var importTarget: WorkbenchTreeLocation?
    /// The folder a new folder goes into; nil while the name prompt is closed.
    @Published var newFolderParent: WorkbenchTreeLocation?
    @Published var alert: WorkbenchAlert?
    @Published var confirmation: WorkbenchConfirmation?
    /// The remote file being fetched to share or Quick Look (one at a time).
    @Published private(set) var preparing: WorkbenchPreparing?
    private var preparingTask: Task<Void, Never>?
    /// Rows with something running on them, by row key.
    @Published private(set) var rowActivity: [String: WorkbenchRowActivity] = [:]

    /// Remote hosts whose tree isn't kept fresh by itself (the section's options).
    @Published private(set) var autoRefreshOff: Set<UUID> = RemoteWorkbenchState.restoredAutoRefreshOff() {
        didSet { UserDefaults.standard.set(autoRefreshOff.map(\.uuidString).sorted(), forKey: Self.autoRefreshOffKey) }
    }
    /// Remote folders' modification dates as of their last listing, by row key (nil
    /// inside: the server didn't say).
    private var folderStamps: [String: Date?] = [:]
    /// Folders whose listing just changed (or was just made): listed once more next
    /// round, as a change in the same second wouldn't move the whole-second date.
    private var recheck: Set<String> = []
    /// Open remote files as of when their preview last read them, by tab id.
    private var remoteTabStamps: [String: RemoteFileStamp] = [:]
    private var pollLoop: Task<Void, Never>?
    private var isPolling = false
    private var pollsAgain = false
    /// Rounds in a row that found nothing new: the gap between rounds grows with it.
    private var quietRounds = 0
    private var observers: Set<AnyCancellable> = []

    init() {
        let center = NotificationCenter.default
        // The agent changed files there: look now.
        center.publisher(for: .remoteFilesMayHaveChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshSoon() }
            .store(in: &observers)
        // Not in the background (connections are closed there anyway); right away on return.
        center.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in self?.stopAutoRefresh() }
            .store(in: &observers)
        center.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.refreshSoon() }
            .store(in: &observers)
        startAutoRefresh()
    }

    // MARK: - Shown machines

    static let shownHostsKey = "RemoteWorkbench.shownHosts"
    /// Before several machines could be shown at once, the one machine shown was kept here.
    static let legacySelectedHostKey = "RemoteWorkbench.selectedHost"

    private static func restoredShown() -> Set<WorkbenchHostSelection> {
        let defaults = UserDefaults.standard
        if let raw = defaults.stringArray(forKey: shownHostsKey) {
            return Set(raw.compactMap(selection(from:)))
        }
        // Upgrading: keep the machine that was shown.
        var shown: Set<WorkbenchHostSelection> = []
        if let raw = defaults.string(forKey: legacySelectedHostKey), let id = UUID(uuidString: raw) {
            shown.insert(.remote(id))
        }
        return shown
    }

    private static func storeShown(_ shown: Set<WorkbenchHostSelection>) {
        UserDefaults.standard.set(shown.map(string(for:)).sorted(), forKey: shownHostsKey)
        UserDefaults.standard.removeObject(forKey: legacySelectedHostKey)
    }

    private static func string(for host: WorkbenchHostSelection) -> String {
        switch host {
            case .remote(let id): return id.uuidString
        }
    }

    /// Saved hosts only; "local" (the iPad's own files, shown by older builds) is dropped.
    private static func selection(from raw: String) -> WorkbenchHostSelection? {
        UUID(uuidString: raw).map { .remote($0) }
    }

    static let hostsHiddenKey = "RemoteWorkbench.hostsHiddenForDrives"
    /// Every host was hidden by hand while a drive stayed shown.
    @Published private(set) var hostsHidden = UserDefaults.standard.bool(forKey: RemoteWorkbenchState.hostsHiddenKey) {
        didSet { UserDefaults.standard.set(hostsHidden, forKey: Self.hostsHiddenKey) }
    }

    /// The shown machines in the order of the host list. Hosts deleted meanwhile drop out;
    /// with none shown but some saved, the first one is, unless every host was hidden by hand
    /// and a drive is shown instead.
    var shownHosts: [WorkbenchHostSelection] {
        let hosts = RemoteHostStore.shared.hosts.map { WorkbenchHostSelection.remote($0.id) }
        let shown = hosts.filter { self.shown.contains($0) }
        return Self.shownHosts(shown, saved: hosts, allHidden: hostsHidden && !CloudSettings.shared.shownDrives.isEmpty)
    }

    nonisolated static func shownHosts(_ shown: [WorkbenchHostSelection], saved: [WorkbenchHostSelection], allHidden: Bool) -> [WorkbenchHostSelection] {
        shown.isEmpty && !allHidden ? Array(saved.prefix(1)) : shown
    }

    /// Whether something shown in "文件" may be hidden: the last machine or drive shown stays.
    nonisolated static func canHide(isShown: Bool, hostsShown: Int, drivesShown: Int) -> Bool {
        !isShown || hostsShown + drivesShown > 1
    }

    func isShown(_ host: WorkbenchHostSelection) -> Bool {
        shownHosts.contains(host)
    }

    /// Shows or hides a machine's tree. The last one shown (counting drives) can't be hidden.
    func setShown(_ host: WorkbenchHostSelection, _ isShown: Bool) {
        if isShown {
            // A host shown only as the fallback stays when another one joins.
            shown.formUnion(shownHosts)
            shown.insert(host)
            collapsedHosts.remove(host)
            hostsHidden = false
        } else {
            guard shownHosts.contains(host), Self.canHide(isShown: true, hostsShown: shownHosts.count, drivesShown: CloudSettings.shared.shownDrives.count) else { return }
            shown = Set(shownHosts)
            shown.remove(host)
            // The last host hidden by hand, a drive still shown: no host stands in.
            if shown.isEmpty { hostsHidden = true }
            if selected?.host == host { selected = nil }
            if menuRow?.host == host { menuRow = nil }
        }
    }

    func show(_ host: WorkbenchHostSelection) { setShown(host, true) }
    func hide(_ host: WorkbenchHostSelection) { setShown(host, false) }

    /// The host was deleted: its tree goes.
    func hostRemoved(_ id: UUID) {
        let host = WorkbenchHostSelection.remote(id)
        shown.remove(host)
        collapsedHosts.remove(host)
        remoteRoots[id] = nil
        if selected?.host == host { selected = nil }
        if menuRow?.host == host { menuRow = nil }
        let prefix = key(host, "")
        freshRemoteKeys = freshRemoteKeys.filter { !$0.hasPrefix(prefix) }
    }

    func isCollapsed(_ host: WorkbenchHostSelection) -> Bool {
        collapsedHosts.contains(host)
    }

    func setCollapsed(_ host: WorkbenchHostSelection, _ collapsed: Bool) {
        if collapsed {
            collapsedHosts.insert(host)
        } else {
            collapsedHosts.remove(host)
        }
    }

    func remoteRoot(for id: UUID) -> RemoteRoot {
        remoteRoots[id] ?? .home
    }

    /// `~` or `/` for one remote host; its selection belonged to the old tree.
    func setRemoteRoot(_ root: RemoteRoot, for id: UUID) {
        guard remoteRoot(for: id) != root else { return }
        remoteRoots[id] = root
        if selected?.host == .remote(id) { selected = nil }
    }

    var activeTab: WorkbenchTab? {
        tabs.first { $0.id == activeTabID }
    }

    var hasTabs: Bool { !tabs.isEmpty }

    nonisolated static func layout(forWidth width: CGFloat) -> Layout {
        if width >= 1000 { return .wide }
        if width >= 640 { return .medium }
        return .narrow
    }

    /// A file just opened: the drawer gets out of its way, a narrow window shows it.
    private func bringTabsForward() {
        if isSidebarDrawerOpen {
            // A frame later: the first file resizes the conversation in this one, and a slide
            // started with it would start late and jump.
            Task { @MainActor in self.isSidebarDrawerOpen = false }
        }
        if layout == .narrow { narrowPane = .editor }
    }

    // MARK: - Tabs

    func open(_ tab: WorkbenchTab) {
        endStaleDrop()
        if !tabs.contains(where: { $0.id == tab.id }) {
            tabs.append(tab)
        }
        activeTabID = tab.id
        selectIfShown(tab)
        noteRecent(tab)
        bringTabsForward()
        if case .remoteFile(let hostID, let node) = tab {
            freshRemoteKeys.remove(key(.remote(hostID), node.path))
        }
    }

    /// A new revision came in: open synced files show it, or say they're the latest in the cloud.
    func syncedFolderChanged(_ workspace: CloudWorkspace, tree: CloudTree) {
        let updated: [WorkbenchTab] = tabs.map { tab in
            guard case .syncedFile(var ref) = tab, ref.workspaceID == workspace.id else { return tab }
            let relative = String(ref.node.path.dropFirst(workspace.path.count + 1))
            ref.syncedAt = tree.syncedAt
            ref.isLatestInCloud = workspace.isInCloud
            if let sha = tree.shas[relative], sha != ref.sha {
                ref.sha = sha
                let parent = (relative as NSString).deletingLastPathComponent
                ref.node = tree.children[parent]?.first { $0.path == ref.node.path } ?? ref.node
                bumpRevision(tab.id)
            }
            return .syncedFile(ref)
        }
        if updated != tabs { tabs = updated }
    }

    func revision(of tab: WorkbenchTab) -> Int {
        revisions[tab.id] ?? 0
    }

    private func bumpRevision(_ tabID: String) {
        revisions[tabID, default: 0] += 1
    }

    func select(_ id: String) {
        guard let tab = tabs.first(where: { $0.id == id }) else { return }
        activeTabID = id
        selectIfShown(tab)
    }

    /// Selects the tab's file in the tree when its machine is shown.
    private func selectIfShown(_ tab: WorkbenchTab) {
        if case .remoteFile(let hostID, let node) = tab, isShown(.remote(hostID)) {
            selected = WorkbenchTreeLocation(host: .remote(hostID), path: node.path)
        }
    }

    func close(_ id: String) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs.remove(at: index)
        revisions[id] = nil
        if activeTabID == id {
            activeTabID = tabs.isEmpty ? nil : tabs[min(index, tabs.count - 1)].id
        }
    }

    /// Opens a file by the path the agent's rows carry (`/remote/<host>/…`), for the open
    /// button on its tool rows.
    func openAgentPath(_ path: String) {
        guard path.hasPrefix("/remote/") else { return }
        let rest = path.dropFirst("/remote/".count)
        guard let slash = rest.firstIndex(of: "/") else { return }
        let mount = rest[..<slash].lowercased()
        let remotePath = String(rest[slash...])
        guard let id = RemoteHostStore.shared.mountNames().first(where: { $0.value.lowercased() == mount })?.key else { return }
        // The preview reads the real size itself.
        let tab = WorkbenchTab.remoteFile(hostID: id, node: WorkbenchNode(
            name: (remotePath as NSString).lastPathComponent, path: remotePath, isDirectory: false, size: 0, modified: nil
        ))
        // The agent just wrote it: an open tab reads it again.
        if tabs.contains(where: { $0.id == tab.id }) { bumpRevision(tab.id) }
        open(tab)
    }

    /// Recently opened files, newest first, for the full-width chat.
    @Published private(set) var recentFiles: [WorkbenchTab] = []

    func noteRecent(_ tab: WorkbenchTab) {
        recentFiles.removeAll { $0.id == tab.id }
        recentFiles.insert(tab, at: 0)
        if recentFiles.count > 6 { recentFiles.removeLast(recentFiles.count - 6) }
    }

    // MARK: - Tree

    nonisolated static func key(_ host: WorkbenchHostSelection, _ path: String) -> String {
        switch host {
            case .remote(let id): return "\(id.uuidString)|\(path)"
        }
    }

    func key(_ host: WorkbenchHostSelection, _ path: String) -> String {
        Self.key(host, path)
    }

    func rootPath(for host: WorkbenchHostSelection) -> String {
        switch host {
            case .remote(let id):
                if remoteRoot(for: id) == .root { return "/" }
                return remoteHomes[id] ?? "/"
        }
    }

    func isExpanded(_ node: WorkbenchNode, in host: WorkbenchHostSelection) -> Bool {
        expanded.contains(key(host, node.path))
    }

    func toggle(_ node: WorkbenchNode, in host: WorkbenchHostSelection) {
        endStaleDrop()
        let nodeKey = key(host, node.path)
        if expanded.contains(nodeKey) {
            expanded.remove(nodeKey)
        } else {
            expanded.insert(nodeKey)
            // Looked at now: no longer "新".
            freshRemoteKeys.remove(nodeKey)
            if listings[nodeKey] == nil {
                Task { await self.load(host, node.path) }
            }
        }
        selected = WorkbenchTreeLocation(host: host, path: node.path)
    }

    func beginMenuHighlight(_ row: WorkbenchTreeLocation) {
        endStaleDrop()
        menuRow = row
    }

    /// Unlights `row` (another row's menu may have taken over); nil: whichever is lit.
    func endMenuHighlight(_ row: WorkbenchTreeLocation? = nil) {
        if row == nil || menuRow == row { menuRow = nil }
    }

    func setDropTarget(_ folder: WorkbenchTreeLocation?) {
        if dropTarget != folder { dropTarget = folder }
    }

    /// A drag from another app that was called off over the tree (it turned into
    /// something else there, like a new window) may never say it left: the next touch
    /// on the tree, or coming back to the app, puts out its highlight.
    func endStaleDrop() {
        setDropTarget(nil)
    }

    /// Back to the top of the trees: "+" adds to the top of each machine again.
    func clearSelection() {
        endStaleDrop()
        selected = nil
    }

    /// Where a machine's "+" (import, new folder) puts things: the selected folder, the
    /// selected file's folder, or the top when nothing (or nothing still there, or a row of
    /// another machine) is selected.
    func targetFolder(for host: WorkbenchHostSelection) -> String {
        let root = rootPath(for: host)
        guard let selected, selected.host == host, selected.path != root else { return root }
        let parent = (selected.path as NSString).deletingLastPathComponent
        return Self.remoteTargetFolder(selected: selected.path, root: root, siblings: listings[key(host, parent)])
    }

    /// The remote half of `targetFolder`: only a row the tree still lists (among
    /// `siblings`, its folder's listing) and only inside the tree shown now counts.
    nonisolated static func remoteTargetFolder(selected: String, root: String, siblings: [WorkbenchNode]?) -> String {
        guard selected.hasPrefix(root == "/" ? "/" : root + "/"),
              let node = siblings?.first(where: { $0.path == selected }) else { return root }
        return dropFolder(for: node)
    }

    func children(of path: String, in host: WorkbenchHostSelection) -> [WorkbenchNode]? {
        listings[key(host, path)]?.filter { showsHiddenFiles || !$0.name.hasPrefix(".") }
    }

    func error(for path: String, in host: WorkbenchHostSelection) -> String? {
        listingErrors[key(host, path)]
    }

    func isLoading(_ path: String, in host: WorkbenchHostSelection) -> Bool {
        loading.contains(key(host, path))
    }

    /// One machine's visible rows, depth-first, with their indent level.
    func visibleRows(for host: WorkbenchHostSelection) -> [WorkbenchVisibleRow] {
        var rows: [WorkbenchVisibleRow] = []
        func walk(_ path: String, depth: Int) {
            for child in children(of: path, in: host) ?? [] {
                rows.append(WorkbenchVisibleRow(host: host, node: child, depth: depth))
                if child.isDirectory, isExpanded(child, in: host) {
                    walk(child.path, depth: depth + 1)
                }
            }
        }
        walk(rootPath(for: host), depth: 0)
        return rows
    }

    /// The folder a drop at `y` (in the tree's scroll view) goes into, given the rows and
    /// section headers on screen: a folder row itself, a file row its folder, a section
    /// header its machine's top. Off every row it's the top of the last section
    /// (`lastRoot`, nil while that top isn't known). nil: nowhere.
    nonisolated static func dropTarget(atY y: CGFloat, spots: [WorkbenchRowSpot], lastRoot: WorkbenchTreeLocation?) -> WorkbenchTreeLocation? {
        if let hit = spots.first(where: { $0.frame.minY <= y && y < $0.frame.maxY }) {
            return WorkbenchTreeLocation(host: hit.host, path: hit.dropFolder)
        }
        return lastRoot
    }

    /// What a drop does: `source` is the tree row dragged (nil: something from another
    /// app). nil: it can't go there (onto itself, into its own subfolders or where it is
    /// already).
    nonisolated static func dropAction(from source: WorkbenchTreeLocation?, into target: WorkbenchTreeLocation) -> WorkbenchDropAction? {
        guard let source else { return .add(into: target) }
        switch (source.host, target.host) {
            case (.remote(let from), .remote(let to)):
                guard from == to else { return .relay(source, into: target) }
                return canMove(source.path, into: target.path) ? .move(source, into: target.path) : nil
        }
    }

    /// Carries out a drop; `providers` are what another app dropped (for `.add`).
    @discardableResult
    func performDrop(_ action: WorkbenchDropAction, providers: [NSItemProvider] = []) -> Bool {
        switch action {
            case .add(let folder):
                guard case .remote(let id) = folder.host else { return false }
                return uploadDropped(providers, hostID: id, into: folder)
            case .move(let source, let folder):
                moveRemote(source, into: folder)
            case .relay(let source, let folder):
                relay(source, into: folder)
        }
        return true
    }

    func isFresh(_ node: WorkbenchNode, in host: WorkbenchHostSelection) -> Bool {
        freshRemoteKeys.contains(key(host, node.path))
    }

    /// Deletes a file or folder (with everything in it) on a remote host, then drops the
    /// tabs that showed it; the row spins meanwhile. Why it failed is shown.
    func deleteRemote(_ node: WorkbenchNode, on host: WorkbenchHostSelection) {
        guard case .remote(let id) = host else { return }
        guard Self.canDeleteRemote(node.path, root: rootPath(for: host), home: remoteHomes[id]) else { return }
        let row = key(host, node.path)
        guard rowActivity[row] == nil else { return }
        rowActivity[row] = WorkbenchRowActivity()
        Task {
            defer { rowActivity[row] = nil }
            do {
                let session = try await RemoteConnectionManager.shared.connectedSession(for: id)
                try await RemoteConnectionManager.shared.removeRemote(node.path, isDirectory: node.isDirectory, hostID: id, session: session)
                forget(host, node.path)
                invalidate(host, (node.path as NSString).deletingLastPathComponent)
            } catch {
                alert = WorkbenchAlert(
                    title: String(localizable: .workbenchDeleteFailed(node.name)),
                    message: RemoteSSHSession.describeFileError(error)
                )
            }
        }
    }

    /// Never the top of the tree, `/` or the home folder (no row shows them, but say so).
    nonisolated static func canDeleteRemote(_ path: String, root: String, home: String?) -> Bool {
        path.hasPrefix("/") && path != "/" && path != root && path != home
    }

    // MARK: - Moving files

    /// Whether `source` can be dropped into `folder` on the same machine: not onto itself,
    /// not into its own subfolders, and not where it already is.
    nonisolated static func canMove(_ source: String, into folder: String) -> Bool {
        source != "/" && folder != source && !folder.hasPrefix(source + "/")
            && (source as NSString).deletingLastPathComponent != folder
    }

    /// Moves a remote file or folder into `folder` on the same host (renamed there, so it's
    /// instant; a clash becomes "name 2"). Its tabs, expanded folders and selection follow
    /// it, and the folder it went into opens.
    private func moveRemote(_ source: WorkbenchTreeLocation, into folder: String) {
        guard case .remote(let id) = source.host, Self.canMove(source.path, into: folder) else { return }
        let name = (source.path as NSString).lastPathComponent
        let row = source.key
        guard rowActivity[row] == nil else { return }
        rowActivity[row] = WorkbenchRowActivity()
        Task {
            defer { rowActivity[row] = nil }
            do {
                let session = try await RemoteConnectionManager.shared.connectedSession(for: id)
                let taken = Set(try await session.list(folder).map(\.name))
                let destination = RemoteSSHSession.join(folder, RemoteLocalFiles.uniqueName(for: name) { taken.contains($0) })
                try await session.move(source.path, to: destination)
                rebase(source.host, from: source.path, to: destination)
                invalidate(source.host, (source.path as NSString).deletingLastPathComponent)
                await revealRemote(WorkbenchTreeLocation(host: source.host, path: folder))
            } catch {
                alert = WorkbenchAlert(
                    title: String(localizable: .workbenchMoveFailed(name)),
                    message: RemoteSSHSession.describeFileError(error)
                )
            }
        }
    }

    /// The file a tab shows, when the tab is of `host`.
    private static func node(of tab: WorkbenchTab, on host: WorkbenchHostSelection) -> WorkbenchNode? {
        switch (tab, host) {
            case (.remoteFile(let id, let node), .remote(let other)) where id == other: return node
            default: return nil
        }
    }

    private static func tab(showing node: WorkbenchNode, on host: WorkbenchHostSelection) -> WorkbenchTab {
        switch host {
            case .remote(let id): return .remoteFile(hostID: id, node: node)
        }
    }

    /// Rewrites every path of `host` at or under `old` to sit under `new` instead.
    func rebase(_ host: WorkbenchHostSelection, from old: String, to new: String) {
        func movedPath(_ path: String) -> String? {
            if path == old { return new }
            return path.hasPrefix(old + "/") ? new + path.dropFirst(old.count) : nil
        }
        func movedNode(_ node: WorkbenchNode) -> WorkbenchNode {
            guard let path = movedPath(node.path) else { return node }
            var node = node
            node.path = path
            node.name = (path as NSString).lastPathComponent
            return node
        }
        let prefix = key(host, "")
        func movedKey(_ nodeKey: String) -> String? {
            guard nodeKey.hasPrefix(prefix), let path = movedPath(String(nodeKey.dropFirst(prefix.count))) else { return nil }
            return key(host, path)
        }

        for (index, tab) in tabs.enumerated() {
            guard let node = Self.node(of: tab, on: host), movedPath(node.path) != nil else { continue }
            let newTab = Self.tab(showing: movedNode(node), on: host)
            // A new id: carry what was kept under the old one.
            revisions[newTab.id] = revisions.removeValue(forKey: tab.id)
            if activeTabID == tab.id { activeTabID = newTab.id }
            tabs[index] = newTab
        }
        recentFiles = recentFiles.map { tab in
            guard let node = Self.node(of: tab, on: host) else { return tab }
            return Self.tab(showing: movedNode(node), on: host)
        }
        freshRemoteKeys = Set(freshRemoteKeys.map { movedKey($0) ?? $0 })
        if let selected, selected.host == host, let path = movedPath(selected.path) {
            self.selected = WorkbenchTreeLocation(host: host, path: path)
        }
        if let menuRow, menuRow.host == host, movedPath(menuRow.path) != nil { self.menuRow = nil }
        expanded = Set(expanded.map { movedKey($0) ?? $0 })
        var rebased: [String: [WorkbenchNode]] = [:]
        for (nodeKey, nodes) in listings {
            guard nodeKey.hasPrefix(prefix) else {
                rebased[nodeKey] = nodes
                continue
            }
            rebased[movedKey(nodeKey) ?? nodeKey] = nodes.map(movedNode)
        }
        // Gone from its old folder now, rather than listed twice until that folder reloads.
        let oldParent = key(host, (old as NSString).deletingLastPathComponent)
        rebased[oldParent]?.removeAll { $0.path == new }
        listings = rebased
        listingErrors = listingErrors.filter { movedKey($0.key) == nil }
    }

    /// Drops the tabs, recent entries, "新" badges, selection, listings and
    /// expansion of `host` at or under `path`, which no longer exists.
    func forget(_ host: WorkbenchHostSelection, _ path: String) {
        func isInside(_ other: String) -> Bool { other == path || other.hasPrefix(path + "/") }
        for tab in tabs {
            if let shown = Self.node(of: tab, on: host), isInside(shown.path) { close(tab.id) }
        }
        recentFiles.removeAll { tab in
            Self.node(of: tab, on: host).map { isInside($0.path) } ?? false
        }
        let prefix = key(host, "")
        func isGone(_ nodeKey: String) -> Bool { nodeKey.hasPrefix(prefix) && isInside(String(nodeKey.dropFirst(prefix.count))) }
        freshRemoteKeys = freshRemoteKeys.filter { !isGone($0) }
        // Otherwise "+" would still add into a folder that is gone.
        if let selected, selected.host == host, isInside(selected.path) { self.selected = nil }
        if let menuRow, menuRow.host == host, isInside(menuRow.path) { self.menuRow = nil }
        // A removed folder's own listings and expansion go with it.
        expanded = expanded.filter { !isGone($0) }
        listings = listings.filter { !isGone($0.key) }
        listingErrors = listingErrors.filter { !isGone($0.key) }
    }

    // MARK: - Adding to a host

    /// The folder a drop on `node` goes into: the folder itself, or a file's folder.
    nonisolated static func dropFolder(for node: WorkbenchNode) -> String {
        node.isDirectory ? node.path : (node.path as NSString).deletingLastPathComponent
    }

    /// Uploads files picked in the Files app into `folder`.
    func importFiles(_ urls: [URL], into folder: WorkbenchTreeLocation) {
        guard case .remote(let id) = folder.host else { return }
        Task { await upload(urls, hostID: id, into: folder, failures: []) }
    }

    /// Starts uploading `urls` into a remote `folder` and shows the transfers; `moving`:
    /// they are the app's own copies (of dropped items), taken instead of copied again.
    /// `failures` are items that didn't make it this far, said together with any others.
    private func upload(_ urls: [URL], hostID: UUID, into folder: WorkbenchTreeLocation, moving: Bool = false, failures: [String]) async {
        var failures = failures
        if !urls.isEmpty {
            do {
                try await RemoteConnectionManager.shared.upload(urls, hostID: hostID, into: folder.path, movingSources: moving)
                // The progress shows in the transfers panel; the files show up when done.
                showTransfers()
                await revealRemote(folder)
            } catch {
                let reason = RemoteSSHSession.describeFileError(error)
                failures += urls.map { "\($0.lastPathComponent): \(reason)" }
            }
        }
        if !failures.isEmpty {
            alert = WorkbenchAlert(
                title: String(localizable: .workbenchImportFailed(String(failures.count))),
                message: failures.joined(separator: "\n")
            )
        }
    }

    /// Items dropped from another app onto a remote folder: received into the app's
    /// upload area first (the drop's files are only lent), then uploaded from there.
    private func uploadDropped(_ providers: [NSItemProvider], hostID: UUID, into folder: WorkbenchTreeLocation) -> Bool {
        let accepted = providers.filter { LocalFileImport.typeIdentifier(for: $0) != nil }
        guard !accepted.isEmpty else { return false }
        let incoming = RemoteConnectionManager.uploadStagingURL
            .appendingPathComponent("incoming-" + UUID().uuidString, isDirectory: true)
        Task {
            var received: [URL] = []
            var failures: [String] = []
            do {
                try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
                for provider in accepted {
                    do {
                        received.append(try await LocalFileImport.copy(provider, into: incoming))
                    } catch {
                        failures.append(Self.failureLine(provider.suggestedName, error))
                    }
                }
            } catch {
                failures.append(Self.failureLine(nil, error))
            }
            await upload(received, hostID: hostID, into: folder, moving: true, failures: failures)
        }
        return true
    }

    /// "下载到 iPad" on a remote row: into Downloads.
    func downloadToIPad(_ node: WorkbenchNode, on host: WorkbenchHostSelection) {
        guard case .remote(let id) = host else { return }
        if node.isDirectory {
            downloadFolder(WorkbenchTreeLocation(host: host, path: node.path))
        } else {
            RemoteConnectionManager.shared.download(hostID: id, entry: RemoteFileEntry(
                name: node.name, path: node.path, isDirectory: false, isSymlink: false,
                size: node.size, modified: node.modified, permissions: nil
            ))
        }
    }

    /// Lists the remote folder (its row spins meanwhile), asks first when that's a lot,
    /// then downloads it into Downloads.
    private func downloadFolder(_ source: WorkbenchTreeLocation) {
        guard case .remote(let id) = source.host else { return }
        let row = source.key
        guard rowActivity[row] == nil else { return }
        rowActivity[row] = WorkbenchRowActivity()
        let name = (source.path as NSString).lastPathComponent
        Task {
            let items: [RemoteConnectionManager.RemoteFolderItem]
            do {
                let session = try await RemoteConnectionManager.shared.connectedSession(for: id)
                items = try await RemoteConnectionManager.scanRemoteFolder(source.path) { try await session.list($0) }
            } catch {
                rowActivity[row] = nil
                alert = WorkbenchAlert(
                    title: String(localizable: .workbenchDownloadFailed(name)),
                    message: RemoteSSHSession.describeFileError(error)
                )
                return
            }
            rowActivity[row] = nil
            let start = { [weak self] in
                guard let self else { return }
                RemoteConnectionManager.shared.downloadFolder(hostID: id, path: source.path, items: items)
                self.showTransfers()
            }
            let files = items.filter { !$0.isDirectory }
            let bytes = files.reduce(Int64(0)) { $0 + $1.size }
            guard Self.asksBeforeDownloading(files: files.count, bytes: bytes) else { return start() }
            confirmation = WorkbenchConfirmation(
                title: String(localizable: .workbenchDownloadFolderConfirm(name)),
                message: String(localizable: .workbenchDownloadFolderSize(
                    String(files.count), bytes.formatted(.byteCount(style: .file))
                )),
                actionTitle: String(localizable: .workbenchDownload),
                perform: start
            )
        }
    }

    /// A remote file or folder dropped on another host's folder: copied there through the
    /// iPad. A folder is listed first (its row spins meanwhile) and asked about when it's
    /// a lot; the copy's progress shows in the transfers panel.
    private func relay(_ source: WorkbenchTreeLocation, into folder: WorkbenchTreeLocation) {
        guard case .remote(let fromID) = source.host, case .remote(let toID) = folder.host else { return }
        let row = source.key
        guard rowActivity[row] == nil else { return }
        rowActivity[row] = WorkbenchRowActivity()
        let name = (source.path as NSString).lastPathComponent
        let failed: (Error) -> Void = { [weak self] error in
            self?.alert = WorkbenchAlert(
                title: String(localizable: .workbenchCopyFailed(name)),
                message: RemoteSSHSession.describeFileError(error)
            )
        }
        Task {
            let isDirectory: Bool
            var items: [RemoteConnectionManager.RemoteFolderItem] = []
            do {
                let session = try await RemoteConnectionManager.shared.connectedSession(for: fromID)
                isDirectory = try await session.stat(source.path).isDirectory
                if isDirectory {
                    items = try await RemoteConnectionManager.scanRemoteFolder(source.path) { try await session.list($0) }
                }
            } catch {
                rowActivity[row] = nil
                return failed(error)
            }
            rowActivity[row] = nil
            let start: () -> Void = { [weak self] in
                Task {
                    do {
                        try await RemoteConnectionManager.shared.relay(
                            from: fromID, path: source.path, isDirectory: isDirectory, items: items,
                            to: toID, into: folder.path
                        )
                    } catch {
                        return failed(error)
                    }
                    // The progress shows in the transfers panel; the copy shows up when done.
                    self?.showTransfers()
                    await self?.revealRemote(folder)
                }
            }
            let files = items.filter { !$0.isDirectory }
            let bytes = files.reduce(Int64(0)) { $0 + $1.size }
            guard Self.asksBeforeDownloading(files: files.count, bytes: bytes) else {
                start()
                return
            }
            confirmation = WorkbenchConfirmation(
                title: String(localizable: .workbenchCopyFolderConfirm(name, WorkbenchHostInfo.info(for: folder.host).name)),
                message: String(localizable: .workbenchDownloadFolderSize(
                    String(files.count), bytes.formatted(.byteCount(style: .file))
                )),
                actionTitle: String(localizable: .workbenchCopy),
                perform: start
            )
        }
    }

    /// A folder this big is asked about before it downloads (or is copied to another host).
    nonisolated static func asksBeforeDownloading(files: Int, bytes: Int64) -> Bool {
        files > 500 || bytes > 1_000_000_000
    }

    private func showTransfers() {
        panelTab = .transfers
        isPanelOpen = true
    }

    func makeFolder(named name: String, in folder: WorkbenchTreeLocation) {
        guard case .remote(let id) = folder.host else { return }
        Task {
            do {
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard LocalFileImport.isValidName(trimmed) else { throw LocalFileImport.Failure.invalidName }
                let session = try await RemoteConnectionManager.shared.connectedSession(for: id)
                let path = RemoteSSHSession.join(folder.path, trimmed)
                if (try? await session.stat(path)) != nil { throw LocalFileImport.Failure.exists(trimmed) }
                try await session.makeDirectory(path, recursive: false)
                freshRemoteKeys.insert(key(folder.host, path))
                await revealRemote(folder)
                selected = WorkbenchTreeLocation(host: folder.host, path: path)
            } catch {
                alert = WorkbenchAlert(
                    title: String(localizable: .workbenchNewFolderFailed),
                    message: RemoteSSHSession.describeFileError(error)
                )
            }
        }
    }

    /// Before a remote host's "+" picks where things go: connected, and its top known
    /// (`~` is only known once connected). false: it couldn't be reached, and why is shown.
    func prepareToAdd(to host: WorkbenchHostSelection) async -> Bool {
        guard case .remote(let id) = host else { return true }
        do {
            _ = try await RemoteConnectionManager.shared.connectedSession(for: id)
        } catch {
            let name = RemoteHostStore.shared.host(id: id)?.name ?? ""
            alert = WorkbenchAlert(
                title: String(localizable: .workbenchCantReachHost(name)),
                message: RemoteSSHSession.describe(error)
            )
            return false
        }
        await ensureRootLoaded(host)
        return remoteHomes[id] != nil
    }

    /// Something was uploaded to a remote host: its folder lists again, and it gets the
    /// "新" badge until looked at.
    func markRemoteFileAdded(_ path: String, on id: UUID) {
        let host = WorkbenchHostSelection.remote(id)
        freshRemoteKeys.insert(key(host, path))
        invalidate(host, (path as NSString).deletingLastPathComponent)
    }

    /// Opens a remote folder's section and the folder itself, listing it afresh.
    private func revealRemote(_ folder: WorkbenchTreeLocation) async {
        segment = .files
        setCollapsed(folder.host, false)
        if folder.path != rootPath(for: folder.host) {
            expanded.insert(folder.key)
        }
        await load(folder.host, folder.path)
    }

    private static func failureLine(_ name: String?, _ error: Error) -> String {
        let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        guard let name, !name.isEmpty else { return reason }
        return "\(name): \(reason)"
    }

    /// Reloads every shown machine's root and expanded folders, all at once.
    func refresh() async {
        await forEachShown { await self.refresh($0) }
    }

    /// Reloads one machine's root and expanded folders.
    func refresh(_ host: WorkbenchHostSelection) async {
        // The root of a remote host is its home, known only once connected.
        guard await resolveHome(for: host) else { return }
        let prefix = key(host, "")
        let keys = Array(listings.keys).filter { $0.hasPrefix(prefix) }
        for stale in keys { listings[stale] = nil }
        await load(host, rootPath(for: host))
        for nodeKey in expanded where nodeKey.hasPrefix(prefix) {
            let path = String(nodeKey.dropFirst(prefix.count))
            await load(host, path)
        }
    }

    func invalidate(_ host: WorkbenchHostSelection, _ path: String) {
        let nodeKey = key(host, path)
        guard listings[nodeKey] != nil else { return }
        Task { await self.load(host, path) }
    }

    /// Lists the root of every shown machine that isn't listed yet, all at once: one
    /// machine that can't be reached doesn't hold up the others.
    func ensureRootLoaded() async {
        await forEachShown { await self.ensureRootLoaded($0) }
    }

    func ensureRootLoaded(_ host: WorkbenchHostSelection) async {
        guard await resolveHome(for: host) else { return }
        let root = rootPath(for: host)
        if listings[key(host, root)] == nil {
            await load(host, root)
        }
    }

    private func forEachShown(_ work: @escaping @MainActor (WorkbenchHostSelection) async -> Void) async {
        await withTaskGroup(of: Void.self) { group in
            for host in shownHosts {
                group.addTask { await work(host) }
            }
        }
    }

    /// Connects if needed and learns the home directory. A failure is shown where the
    /// root would be, and the caller stops instead of connecting a second time.
    private func resolveHome(for host: WorkbenchHostSelection) async -> Bool {
        guard case .remote(let id) = host, remoteHomes[id] == nil else { return true }
        let rootKey = key(host, rootPath(for: host))
        loading.insert(rootKey)
        defer { loading.remove(rootKey) }
        do {
            let session = try await RemoteConnectionManager.shared.connectedSession(for: id)
            remoteHomes[id] = await session.homeDirectory ?? "/"
            return true
        } catch {
            listings[rootKey] = nil
            listingErrors[rootKey] = RemoteSSHSession.describe(error)
            return false
        }
    }

    func load(_ host: WorkbenchHostSelection, _ path: String) async {
        let nodeKey = key(host, path)
        guard !loading.contains(nodeKey) else { return }
        loading.insert(nodeKey)
        defer { loading.remove(nodeKey) }
        do {
            let nodes: [WorkbenchNode]
            switch host {
                case .remote(let id):
                    let session = try await RemoteConnectionManager.shared.connectedSession(for: id)
                    if remoteHomes[id] == nil {
                        remoteHomes[id] = await session.homeDirectory ?? "/"
                    }
                    // Before listing: a change in between makes the next round list it again.
                    let stamp = try? await session.stat(path).modified
                    nodes = try await session.list(path).map {
                        WorkbenchNode(name: $0.name, path: $0.path, isDirectory: $0.isDirectory, size: $0.size, modified: $0.modified)
                    }
                    if listings[nodeKey] != nodes { recheck.insert(nodeKey) }
                    folderStamps[nodeKey] = .some(stamp)
            }
            if listings[nodeKey] != nodes { listings[nodeKey] = nodes }
            listingErrors[nodeKey] = nil
        } catch {
            listingErrors[nodeKey] = RemoteSSHSession.describe(error)
        }
    }

    // MARK: - Remote files for other apps

    /// Fetches a copy of a remote file (or folder) to the iPad, showing how far along on
    /// its row and in `preparing` (which can cancel it), then hands it to `use` (the share
    /// sheet, Quick Look). `otherwise` when it's cancelled or fails (and why is shown).
    func withLocalCopy(
        of location: WorkbenchTreeLocation,
        name: String,
        then use: @escaping (URL) -> Void,
        otherwise: @escaping () -> Void = {}
    ) {
        guard case .remote(let id) = location.host else { return otherwise() }
        cancelPreparing()
        let row = location.key
        guard rowActivity[row] == nil else { return otherwise() }
        rowActivity[row] = WorkbenchRowActivity()
        preparing = WorkbenchPreparing(location: location, name: name)
        preparingTask = Task {
            defer {
                rowActivity[row] = nil
                if preparing?.location == location { preparing = nil }
            }
            do {
                let url = try await RemoteConnectionManager.shared.localCopy(hostID: id, path: location.path) { [weak self] fraction in
                    guard let self, self.preparing?.location == location else { return }
                    self.preparing?.fraction = fraction
                    self.rowActivity[row] = WorkbenchRowActivity(fraction: fraction)
                }
                try Task.checkCancellation()
                use(url)
            } catch is CancellationError {
                otherwise()
            } catch {
                alert = WorkbenchAlert(
                    title: String(localizable: .workbenchPrepareFailed(name)),
                    message: RemoteSSHSession.describeFileError(error)
                )
                otherwise()
            }
        }
    }

    func cancelPreparing() {
        guard let preparing else { return }
        if case .remote(let id) = preparing.location.host {
            RemoteConnectionManager.shared.cancelLocalCopy(hostID: id, path: preparing.location.path)
        }
        preparingTask?.cancel()
        preparingTask = nil
    }

    /// Another app took a dragged remote row: fetches it (the row shows how far along, the
    /// app gets `progress`; cancelling there stops it) and hands over the copy.
    func handOver(
        _ location: WorkbenchTreeLocation,
        progress: Progress,
        completion: @escaping (URL?, Bool, Error?) -> Void
    ) async {
        guard case .remote(let id) = location.host else {
            return completion(URL(fileURLWithPath: location.path), false, nil)
        }
        // The other app is in front now: keep going if this one is sent to the background.
        var background = UIBackgroundTaskIdentifier.invalid
        background = UIApplication.shared.beginBackgroundTask(withName: "WorkbenchDragOut") {
            UIApplication.shared.endBackgroundTask(background)
            background = .invalid
        }
        defer { if background != .invalid { UIApplication.shared.endBackgroundTask(background) } }
        progress.cancellationHandler = {
            Task { @MainActor in RemoteConnectionManager.shared.cancelLocalCopy(hostID: id, path: location.path) }
        }
        let row = location.key
        let showsOnRow = rowActivity[row] == nil
        if showsOnRow { rowActivity[row] = WorkbenchRowActivity() }
        defer { if showsOnRow { rowActivity[row] = nil } }
        do {
            let url = try await RemoteConnectionManager.shared.localCopy(hostID: id, path: location.path) { [weak self] fraction in
                progress.completedUnitCount = Int64(fraction * Double(progress.totalUnitCount))
                if showsOnRow { self?.rowActivity[row] = WorkbenchRowActivity(fraction: fraction) }
            }
            progress.completedUnitCount = progress.totalUnitCount
            completion(url, false, nil)
        } catch {
            completion(nil, false, error)
        }
    }

    // MARK: - Keeping remote trees fresh

    static let autoRefreshOffKey = "RemoteWorkbench.autoRefreshOff"

    private static func restoredAutoRefreshOff() -> Set<UUID> {
        Set((UserDefaults.standard.stringArray(forKey: autoRefreshOffKey) ?? []).compactMap(UUID.init(uuidString:)))
    }

    func autoRefreshes(_ id: UUID) -> Bool {
        !autoRefreshOff.contains(id)
    }

    func setAutoRefresh(_ isOn: Bool, for id: UUID) {
        if isOn {
            autoRefreshOff.remove(id)
            refreshSoon()
        } else {
            autoRefreshOff.insert(id)
        }
    }

    /// Looks over the remote trees on screen and the open remote files every few seconds
    /// (`pollInterval`), while the app is in front.
    func startAutoRefresh() {
        guard pollLoop == nil else { return }
        pollLoop = Task { [weak self] in
            while !Task.isCancelled {
                guard let interval = await self?.pollRound() else { return }
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            }
        }
    }

    func stopAutoRefresh() {
        pollLoop?.cancel()
        pollLoop = nil
    }

    /// Something likely changed (the agent wrote or ran something, the app came back):
    /// look now, and often for a while.
    func refreshSoon() {
        quietRounds = 0
        if isPolling {
            pollsAgain = true
        } else {
            stopAutoRefresh()
            startAutoRefresh()
        }
    }

    /// Seconds to the next round: 5 while things change, slower once they've been still.
    nonisolated static func pollInterval(quietRounds: Int) -> TimeInterval {
        if quietRounds < 3 { return 5 }
        if quietRounds < 6 { return 15 }
        return 30
    }

    /// Whether a folder is listed again: its date moved, the server doesn't give one, it
    /// was never stamped, or it changed last time (`recheck`).
    nonisolated static func needsRelist(stamp: Date??, current: Date?, recheck: Bool) -> Bool {
        guard !recheck, case .some(.some(let stored)) = stamp, let current else { return true }
        return stored != current
    }

    /// One look at every connected remote host: its folders on screen, then its open
    /// files. Returns the seconds to the next round.
    private func pollRound() async -> TimeInterval {
        isPolling = true
        defer { isPolling = false }
        var changed = false
        let manager = RemoteConnectionManager.shared
        for id in manager.connectedHostIDs where autoRefreshes(id) && RemoteHostStore.shared.host(id: id) != nil {
            guard let session = try? await manager.connectedSession(for: id) else { continue }
            let host = WorkbenchHostSelection.remote(id)
            do {
                if isShown(host), !isCollapsed(host), remoteHomes[id] != nil {
                    changed = try await pollFolders(of: host, session: session) || changed
                }
                changed = try await pollTabs(of: id, session: session) || changed
            } catch {
                // Lost the connection: the heartbeat sorts that out.
                continue
            }
        }
        quietRounds = changed ? 0 : quietRounds + 1
        if pollsAgain {
            pollsAgain = false
            return 0.3
        }
        return Self.pollInterval(quietRounds: quietRounds)
    }

    /// The top and the expanded folders shown: a folder lists again when its date moved;
    /// one that's gone drops out. Throws when the host stops answering.
    private func pollFolders(of host: WorkbenchHostSelection, session: RemoteSSHSession) async throws -> Bool {
        let root = rootPath(for: host)
        let folders = [root] + visibleRows(for: host)
            .filter { $0.node.isDirectory && isExpanded($0.node, in: host) }
            .map(\.node.path)
        var changed = false
        for path in folders {
            let nodeKey = key(host, path)
            guard listings[nodeKey] != nil, !loading.contains(nodeKey) else { continue }
            let current: Date?
            do {
                current = try await session.stat(path).modified
            } catch let error where RemoteSSHSession.isNoSuchFile(error) {
                guard path != root else { continue }
                forget(host, path)
                invalidate(host, (path as NSString).deletingLastPathComponent)
                changed = true
                continue
            }
            let wasRechecked = recheck.remove(nodeKey) != nil
            guard Self.needsRelist(stamp: folderStamps[nodeKey], current: current, recheck: wasRechecked) else { continue }
            let before = listings[nodeKey]
            await load(host, path)
            if listings[nodeKey] != before { changed = true }
        }
        return changed
    }

    /// Open files of the host whose size or date moved read again; one deleted there says so.
    private func pollTabs(of id: UUID, session: RemoteSSHSession) async throws -> Bool {
        var changed = false
        for tab in tabs {
            guard case .remoteFile(let hostID, let node) = tab, hostID == id else { continue }
            let stamp: RemoteFileStamp
            do {
                let info = try await session.stat(node.path)
                stamp = RemoteFileStamp(size: info.size, modified: info.modified)
            } catch let error where RemoteSSHSession.isNoSuchFile(error) {
                stamp = .gone
            }
            guard let before = remoteTabStamps[tab.id] else {
                // First look since it opened: what the preview read.
                remoteTabStamps[tab.id] = stamp
                continue
            }
            guard before != stamp else { continue }
            remoteTabStamps[tab.id] = stamp
            if let index = tabs.firstIndex(where: { $0.id == tab.id }), stamp != .gone {
                var updated = node
                updated.size = stamp.size
                updated.modified = stamp.modified
                tabs[index] = .remoteFile(hostID: id, node: updated)
            }
            bumpRevision(tab.id)
            changed = true
        }
        remoteTabStamps = remoteTabStamps.filter { stamped in tabs.contains { $0.id == stamped.key } }
        return changed
    }
}
