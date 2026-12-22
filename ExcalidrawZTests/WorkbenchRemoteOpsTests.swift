#if os(iOS)
import XCTest
@testable import ExcalidrawZ

/// What remote rows can do like iPad ones: delete, move on their host, download folders,
/// stay fresh by themselves.
final class WorkbenchRemoteOpsTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("WorkbenchRemoteOpsTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    private func node(_ path: String, folder: Bool, size: Int64 = 0) -> WorkbenchNode {
        WorkbenchNode(name: (path as NSString).lastPathComponent, path: path, isDirectory: folder, size: size, modified: nil)
    }

    private func entry(_ path: String, folder: Bool = false, link: Bool = false, size: Int64 = 0, mode: UInt32? = nil) -> RemoteFileEntry {
        RemoteFileEntry(
            name: (path as NSString).lastPathComponent, path: path, isDirectory: folder, isSymlink: link,
            size: size, modified: nil, permissions: mode
        )
    }

    // MARK: - Moving and deleting

    func testARemoteRowMovesIntoAnyOtherFolderButItsOwn() {
        XCTAssertTrue(RemoteWorkbenchState.canMove("/srv/logs", into: "/srv/archive"))
        XCTAssertTrue(RemoteWorkbenchState.canMove("/srv/log", into: "/srv/logs"), "a name that only starts the same")
        XCTAssertTrue(RemoteWorkbenchState.canMove("/srv/logs/a.txt", into: "/"))
        XCTAssertFalse(RemoteWorkbenchState.canMove("/srv/logs", into: "/srv/logs"), "onto itself")
        XCTAssertFalse(RemoteWorkbenchState.canMove("/srv/logs", into: "/srv/logs/old"), "into its own subfolder")
        XCTAssertFalse(RemoteWorkbenchState.canMove("/srv/logs", into: "/srv"), "already there")
        XCTAssertFalse(RemoteWorkbenchState.canMove("/", into: "/srv"))
    }

    func testRemoteFoldersDragLikeFiles() {
        let lab = WorkbenchHostSelection.remote(UUID())
        let logs = WorkbenchTreeLocation(host: lab, path: "/srv/logs")

        XCTAssertEqual(
            RemoteWorkbenchState.dropAction(from: logs, into: WorkbenchTreeLocation(host: lab, path: "/srv/archive")),
            .move(logs, into: "/srv/archive")
        )
        XCTAssertNil(RemoteWorkbenchState.dropAction(from: logs, into: WorkbenchTreeLocation(host: lab, path: "/srv/logs/old")))
    }

    func testTheTopAndHomeAreNeverDeleted() {
        XCTAssertTrue(RemoteWorkbenchState.canDeleteRemote("/home/me/logs", root: "/home/me", home: "/home/me"))
        XCTAssertFalse(RemoteWorkbenchState.canDeleteRemote("/", root: "/", home: "/home/me"))
        XCTAssertFalse(RemoteWorkbenchState.canDeleteRemote("/home/me", root: "/", home: "/home/me"), "home, shown from /")
        XCTAssertFalse(RemoteWorkbenchState.canDeleteRemote("/srv", root: "/srv", home: nil))
        XCTAssertFalse(RemoteWorkbenchState.canDeleteRemote("relative", root: "/", home: nil))
    }

    @MainActor
    func testAMovedRemoteFolderTakesItsTabsSelectionAndExpansionAlong() {
        let id = UUID()
        let host = WorkbenchHostSelection.remote(id)
        let state = RemoteWorkbenchState()
        let folder = node("/srv/logs", folder: true)
        let file = node("/srv/logs/today.log", folder: false)
        state.toggle(folder, in: host)
        state.open(.remoteFile(hostID: id, node: file))
        state.markRemoteFileAdded("/srv/logs/new.log", on: id)

        state.rebase(host, from: "/srv/logs", to: "/srv/archive/logs")

        XCTAssertEqual(state.tabs.map(\.id), [WorkbenchTab.remoteFile(hostID: id, node: node("/srv/archive/logs/today.log", folder: false)).id])
        XCTAssertEqual(state.activeTab?.title, "today.log")
        // The folder stays selected (the made-up host isn't shown, so the tab doesn't select its file).
        XCTAssertEqual(state.selected, WorkbenchTreeLocation(host: host, path: "/srv/archive/logs"))
        XCTAssertTrue(state.isExpanded(node("/srv/archive/logs", folder: true), in: host))
        XCTAssertFalse(state.isExpanded(folder, in: host))
        XCTAssertTrue(state.isFresh(node("/srv/archive/logs/new.log", folder: false), in: host))
    }

    @MainActor
    func testADeletedRemoteFolderClosesWhatShowedIt() {
        let id = UUID()
        let host = WorkbenchHostSelection.remote(id)
        let state = RemoteWorkbenchState()
        let folder = node("/srv/logs", folder: true)
        let keep = node("/srv/logs2/a.txt", folder: false)
        state.toggle(folder, in: host)
        state.open(.remoteFile(hostID: id, node: node("/srv/logs/today.log", folder: false)))
        state.open(.remoteFile(hostID: id, node: keep))
        // The same path on the iPad (or another host) isn't touched.
        state.open(.remoteFile(hostID: UUID(), node: node("/srv/logs/today.log", folder: false)))

        state.forget(host, "/srv/logs")

        XCTAssertEqual(state.tabs.count, 2)
        XCTAssertTrue(state.tabs.contains { $0.node?.path == keep.path })
        XCTAssertFalse(state.isExpanded(folder, in: host))
    }

    // MARK: - Downloading folders

    func testAFolderIsListedFolderByFolderLeavingOutLinksAndSpecialFiles() async throws {
        let tree: [String: [RemoteFileEntry]] = [
            "/srv/site": [
                entry("/srv/site/css", folder: true),
                entry("/srv/site/index.html", size: 10, mode: 0o100644),
                entry("/srv/site/current", folder: true, link: true),
                entry("/srv/site/fifo", mode: 0o010644),
            ],
            "/srv/site/css": [entry("/srv/site/css/a.css", size: 3)],
        ]
        let items = try await RemoteConnectionManager.scanRemoteFolder("/srv/site") { path in
            guard let entries = tree[path] else { throw RemoteSSHError.notConnected }
            return entries
        }

        XCTAssertEqual(items, [
            .init(relativePath: "css", isDirectory: true, size: 0),
            .init(relativePath: "index.html", isDirectory: false, size: 10),
            .init(relativePath: "css/a.css", isDirectory: false, size: 3),
        ])
    }

    func testAHugeFolderIsRefused() async {
        do {
            _ = try await RemoteConnectionManager.scanRemoteFolder("/big", limit: 3) { _ in
                (0..<5).map { self.entry("/big/\($0).txt", size: 1) }
            }
            XCTFail("listed anyway")
        } catch {
            XCTAssertTrue(error is RemoteConnectionManager.FolderTooLarge)
        }
    }

    func testBigFoldersAreAskedAbout() {
        XCTAssertFalse(RemoteWorkbenchState.asksBeforeDownloading(files: 500, bytes: 1_000_000_000))
        XCTAssertTrue(RemoteWorkbenchState.asksBeforeDownloading(files: 501, bytes: 10))
        XCTAssertTrue(RemoteWorkbenchState.asksBeforeDownloading(files: 2, bytes: 1_000_000_001))
    }

    func testAResumedFolderDownloadSkipsOnlyFinishedFiles() throws {
        let done = scratch.appendingPathComponent("done.txt")
        try Data("hello".utf8).write(to: done)

        XCTAssertTrue(RemoteConnectionManager.isDownloaded(done, size: 5))
        XCTAssertFalse(RemoteConnectionManager.isDownloaded(done, size: 6), "changed there")
        XCTAssertFalse(RemoteConnectionManager.isDownloaded(scratch.appendingPathComponent("missing.txt"), size: 0))
        XCTAssertFalse(RemoteConnectionManager.isDownloaded(scratch, size: 0), "a folder isn't a finished file")
    }

    func testOnlyPlainFilesAreRead() {
        XCTAssertTrue(entry("/a", mode: 0o100644).isRegularFile)
        XCTAssertTrue(entry("/a").isRegularFile, "unknown mode")
        XCTAssertFalse(entry("/a", mode: 0o020644).isRegularFile, "device")
        XCTAssertFalse(entry("/a", folder: true).isRegularFile)
        XCTAssertFalse(entry("/a", link: true).isRegularFile)
    }

    // MARK: - Auto refresh

    func testAFolderListsAgainOnlyWhenItsDateMoves() {
        let then = Date(timeIntervalSince1970: 1_000)
        let now = Date(timeIntervalSince1970: 1_001)

        XCTAssertFalse(RemoteWorkbenchState.needsRelist(stamp: .some(then), current: then, recheck: false))
        XCTAssertTrue(RemoteWorkbenchState.needsRelist(stamp: .some(then), current: now, recheck: false))
        XCTAssertTrue(RemoteWorkbenchState.needsRelist(stamp: .some(then), current: then, recheck: true), "changed in the same second")
        XCTAssertTrue(RemoteWorkbenchState.needsRelist(stamp: nil, current: then, recheck: false), "never stamped")
        XCTAssertTrue(RemoteWorkbenchState.needsRelist(stamp: .some(nil), current: nil, recheck: false), "the server gives no date")
    }

    func testLookingSlowsDownWhileNothingChanges() {
        XCTAssertEqual(RemoteWorkbenchState.pollInterval(quietRounds: 0), 5)
        XCTAssertEqual(RemoteWorkbenchState.pollInterval(quietRounds: 3), 15)
        XCTAssertEqual(RemoteWorkbenchState.pollInterval(quietRounds: 10), 30)
    }

    @MainActor
    func testAutoRefreshCanBeTurnedOffPerHost() {
        let id = UUID()
        let state = RemoteWorkbenchState()
        defer { state.setAutoRefresh(true, for: id) }
        XCTAssertTrue(state.autoRefreshes(id))

        state.setAutoRefresh(false, for: id)

        XCTAssertFalse(state.autoRefreshes(id))
        XCTAssertFalse(RemoteWorkbenchState().autoRefreshes(id), "kept")
    }
}
#endif
