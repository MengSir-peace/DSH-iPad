#if os(iOS)
import XCTest
@testable import ExcalidrawZ

/// "+" on a remote host: where things go, how uploads are named and resumed.
final class WorkbenchRemoteAddTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("WorkbenchRemoteAddTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    private func node(_ path: String, folder: Bool) -> WorkbenchNode {
        WorkbenchNode(name: (path as NSString).lastPathComponent, path: path, isDirectory: folder, size: 0, modified: nil)
    }

    // MARK: - Where "+" puts things

    func testRemoteTargetIsTheSelectedFolderOrTheSelectedFilesFolder() {
        let siblings = [node("/home/me/logs", folder: true), node("/home/me/notes.txt", folder: false)]

        XCTAssertEqual(RemoteWorkbenchState.remoteTargetFolder(selected: "/home/me/logs", root: "/home/me", siblings: siblings), "/home/me/logs")
        XCTAssertEqual(RemoteWorkbenchState.remoteTargetFolder(selected: "/home/me/notes.txt", root: "/home/me", siblings: siblings), "/home/me")
    }

    func testRemoteTargetFallsBackToTheTop() {
        let siblings = [node("/home/me/logs", folder: true)]

        XCTAssertEqual(RemoteWorkbenchState.remoteTargetFolder(selected: "/home/me/gone", root: "/home/me", siblings: siblings), "/home/me", "no longer listed")
        XCTAssertEqual(RemoteWorkbenchState.remoteTargetFolder(selected: "/home/me/logs", root: "/home/me", siblings: nil), "/home/me", "folder not listed")
        XCTAssertEqual(RemoteWorkbenchState.remoteTargetFolder(selected: "/etc", root: "/home/me", siblings: [node("/etc", folder: true)]), "/home/me", "outside the tree shown")
        XCTAssertEqual(RemoteWorkbenchState.remoteTargetFolder(selected: "/etc", root: "/", siblings: [node("/etc", folder: true)]), "/etc", "the tree starts at /")
    }

    @MainActor
    func testARemoteSelectionNotListedAddsToThatHostsTop() {
        let id = UUID()
        let state = RemoteWorkbenchState()
        state.setRemoteRoot(.root, for: id)
        state.toggle(node("/srv", folder: true), in: .remote(id))

        XCTAssertEqual(state.targetFolder(for: .remote(id)), "/")
        let other = WorkbenchHostSelection.remote(UUID())
        XCTAssertEqual(state.targetFolder(for: other), state.rootPath(for: other), "another host's \"+\" ignores this selection")
    }

    // MARK: - Names

    func testUploadsNeverTakeANameThatsThere() {
        let taken: Set<String> = ["report.pdf", "report 2.pdf", "logs"]

        XCTAssertEqual(RemoteLocalFiles.uniqueName(for: "report.pdf") { taken.contains($0) }, "report 3.pdf")
        XCTAssertEqual(RemoteLocalFiles.uniqueName(for: "logs") { taken.contains($0) }, "logs 2")
        XCTAssertEqual(RemoteLocalFiles.uniqueName(for: "new.txt") { taken.contains($0) }, "new.txt")
    }

    func testPickedNamesAreCleanedUp() {
        XCTAssertEqual(RemoteLocalFiles.sanitizedName("..hidden"), "hidden")
        XCTAssertEqual(RemoteLocalFiles.sanitizedName(" a/b:c "), "a-b-c")
    }

    // MARK: - Resuming

    @MainActor
    func testAFileIsSentToAHiddenPartialNextToWhereItGoes() {
        XCTAssertEqual(RemoteConnectionManager.remotePartialPath(for: "/home/me/logs/a.tar"), "/home/me/logs/.a.tar.partial")
        XCTAssertEqual(RemoteConnectionManager.remotePartialPath(for: "/a.tar"), "/.a.tar.partial")
    }

    func testResumeCarriesOnFromWhatsThereUnlessTheFileChanged() {
        XCTAssertEqual(RemoteConnectionManager.resumeOffset(sent: nil, size: 10), 0, "nothing sent yet")
        XCTAssertEqual(RemoteConnectionManager.resumeOffset(sent: 4, size: 10), 4)
        XCTAssertEqual(RemoteConnectionManager.resumeOffset(sent: 10, size: 10), 10, "all there, only the rename is left")
        XCTAssertEqual(RemoteConnectionManager.resumeOffset(sent: 12, size: 10), 0, "bigger than the file: start over")
    }

    // MARK: - Folders

    func testAFolderUploadsEachFolderBeforeWhatsInIt() throws {
        let picked = scratch.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: picked.appendingPathComponent("src/deep"), withIntermediateDirectories: true)
        try Data("abc".utf8).write(to: picked.appendingPathComponent("README"))
        try Data("12345".utf8).write(to: picked.appendingPathComponent("src/deep/main.c"))
        try FileManager.default.createSymbolicLink(at: picked.appendingPathComponent("link"), withDestinationURL: picked.appendingPathComponent("README"))

        let items = try RemoteConnectionManager.uploadItems(in: picked)
        let paths = items.map(\.relativePath)

        XCTAssertEqual(Set(paths), ["", "README", "src", "src/deep", "src/deep/main.c"], "the link is left out")
        XCTAssertEqual(paths.first, "", "the picked folder itself first")
        XCTAssertLessThan(paths.firstIndex(of: "src")!, paths.firstIndex(of: "src/deep")!)
        XCTAssertLessThan(paths.firstIndex(of: "src/deep")!, paths.firstIndex(of: "src/deep/main.c")!)
        XCTAssertEqual(items.reduce(0) { $0 + $1.size }, 8)
    }

    func testASingleFileIsOneItem() throws {
        let file = scratch.appendingPathComponent("a.txt")
        try Data("hello".utf8).write(to: file)

        XCTAssertEqual(try RemoteConnectionManager.uploadItems(in: file), [
            RemoteConnectionManager.UploadItem(relativePath: "", url: file, isDirectory: false, size: 5),
        ])
    }

    // MARK: - Drag and drop

    func testADraggedRowCarriesItsMachineAndPath() {
        let id = UUID()
        for location in [
            WorkbenchTreeLocation(host: .remote(id), path: "/srv/a|b.txt"),
            WorkbenchTreeLocation(host: .remote(id), path: "/srv/logs"),
        ] {
            XCTAssertEqual(WorkbenchTreeLocation(key: location.key), location)
        }
        XCTAssertNil(WorkbenchTreeLocation(key: "nonsense"))
        XCTAssertNil(WorkbenchTreeLocation(key: "not-a-uuid|/srv"))
        XCTAssertNil(WorkbenchTreeLocation(key: "local|/var/x/Documents/a.txt"), "an iPad row of an older build")
    }

    func testWhatADropDoesDependsOnWhereItCameFromAndLands() {
        let lab = WorkbenchHostSelection.remote(UUID())
        let other = WorkbenchHostSelection.remote(UUID())
        let labFile = WorkbenchTreeLocation(host: lab, path: "/srv/report.pdf")
        let labLogs = WorkbenchTreeLocation(host: lab, path: "/srv/logs")

        XCTAssertEqual(RemoteWorkbenchState.dropAction(from: nil, into: labLogs), .add(into: labLogs), "another app's file is uploaded")
        XCTAssertNil(RemoteWorkbenchState.dropAction(from: labFile, into: WorkbenchTreeLocation(host: lab, path: "/srv")), "already there")
        XCTAssertEqual(RemoteWorkbenchState.dropAction(from: labFile, into: labLogs), .move(labFile, into: labLogs.path), "moved on the same host")
        let otherTmp = WorkbenchTreeLocation(host: other, path: "/tmp")
        XCTAssertEqual(RemoteWorkbenchState.dropAction(from: labFile, into: otherTmp), .relay(labFile, into: otherTmp), "copied to another host")
    }

    @MainActor
    func testATouchOnTheTreePutsOutALeftoverDropHighlight() {
        let state = RemoteWorkbenchState()
        let folder = WorkbenchTreeLocation(host: .remote(UUID()), path: "/srv")
        state.setDropTarget(folder)

        state.toggle(node("/srv", folder: true), in: folder.host)
        XCTAssertNil(state.dropTarget)

        state.setDropTarget(folder)
        state.clearSelection()
        XCTAssertNil(state.dropTarget)
    }

    // MARK: - "新"

    @MainActor
    func testAnUploadIsNewUntilLookedAt() {
        let id = UUID()
        let host = WorkbenchHostSelection.remote(id)
        let state = RemoteWorkbenchState()
        let folder = node("/srv/drop", folder: true)
        let file = node("/srv/a.txt", folder: false)

        state.markRemoteFileAdded(folder.path, on: id)
        state.markRemoteFileAdded(file.path, on: id)

        XCTAssertTrue(state.isFresh(folder, in: host))
        XCTAssertFalse(state.isFresh(folder, in: .remote(UUID())), "same path on another host isn't new")

        state.toggle(folder, in: host)
        XCTAssertFalse(state.isFresh(folder, in: host), "opened")

        state.open(.remoteFile(hostID: id, node: file))
        XCTAssertFalse(state.isFresh(file, in: host), "looked at")

        state.markRemoteFileAdded(file.path, on: id)
        state.hostRemoved(id)
        XCTAssertFalse(state.isFresh(file, in: host), "gone with its host")
    }
}
#endif
