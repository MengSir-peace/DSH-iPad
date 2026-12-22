#if os(iOS)
import XCTest
@testable import ExcalidrawZ

/// Copying between two remote hosts, and the host strip once there are more machines
/// than fit.
final class WorkbenchRelayTests: XCTestCase {
    func testDraggingToAnotherHostCopiesAndOnTheSameHostMoves() {
        let lab = WorkbenchHostSelection.remote(UUID())
        let backup = WorkbenchHostSelection.remote(UUID())
        let logs = WorkbenchTreeLocation(host: lab, path: "/srv/logs")
        let backupTop = WorkbenchTreeLocation(host: backup, path: "/home/me")
        let backupLogs = WorkbenchTreeLocation(host: backup, path: "/srv/logs")

        XCTAssertEqual(RemoteWorkbenchState.dropAction(from: logs, into: backupTop), .relay(logs, into: backupTop))
        XCTAssertEqual(RemoteWorkbenchState.dropAction(from: logs, into: backupLogs), .relay(logs, into: backupLogs), "the same path on another host is another folder")
        XCTAssertEqual(
            RemoteWorkbenchState.dropAction(from: logs, into: WorkbenchTreeLocation(host: lab, path: "/srv/archive")),
            .move(logs, into: "/srv/archive")
        )
        XCTAssertNil(RemoteWorkbenchState.dropAction(from: logs, into: WorkbenchTreeLocation(host: lab, path: "/srv/logs/old")))
    }

    @MainActor
    func testACopyBetweenHostsSaysWhereItGoes() {
        var transfer = RemoteConnectionManager.Transfer(
            direction: .relay,
            hostID: UUID(),
            hostName: "backup",
            remotePath: "/home/me/logs",
            name: "logs",
            localURL: RemoteConnectionManager.uploadStagingURL,
            totalBytes: 10,
            transferredBytes: 5,
            state: .running,
            source: .init(hostID: UUID(), hostName: "lab", path: "/srv/logs")
        )
        XCTAssertEqual(transfer.route, "lab → backup")
        XCTAssertEqual(transfer.symbolName, "arrow.right")
        XCTAssertTrue(transfer.isActive)
        XCTAssertTrue(transfer.activeText.hasPrefix("50% · "))
        XCTAssertTrue(transfer.activeText.hasSuffix(" · lab → backup"))
        transfer.state = .paused("offline")
        XCTAssertEqual(transfer.activeText, "offline")
        transfer.state = .done
        XCTAssertFalse(transfer.isActive)
        transfer.state = .running
        transfer.source = nil
        XCTAssertEqual(transfer.route, "backup")
    }

    func testReadsAndWritesAreCutIntoPieces() {
        XCTAssertEqual(RemoteSSHSession.pieces(length: 0, size: 4), [])
        XCTAssertEqual(RemoteSSHSession.pieces(length: 4, size: 4), [0..<4])
        XCTAssertEqual(RemoteSSHSession.pieces(length: 10, size: 4), [0..<4, 4..<8, 8..<10])
    }

    func testLongChipNamesAreCutShort() {
        XCTAssertEqual(WorkbenchFilesPane.chipName("ubuntu test"), "ubuntu test")
        XCTAssertEqual(WorkbenchFilesPane.chipName("192.0.2.21"), "192.0.2.21")
        XCTAssertEqual(WorkbenchFilesPane.chipName("production-db-server-01"), "production-db…")
        XCTAssertEqual(WorkbenchFilesPane.chipName("实验室服务器"), "实验室服务器", "12 wide")
        XCTAssertEqual(WorkbenchFilesPane.chipName("实验室的大服务器一号"), "实验室的大服…")
        XCTAssertEqual(WorkbenchFilesPane.chipName("ubuntu test  long"), "ubuntu test…", "no space before the ellipsis")
    }

    func testChipsPastTheEdgeAreCounted() {
        let a = WorkbenchHostSelection.remote(UUID())
        let b = WorkbenchHostSelection.remote(UUID())
        let c = WorkbenchHostSelection.remote(UUID())
        let frames = [
            (a, CGRect(x: 0, y: 0, width: 100, height: 32)),
            (b, CGRect(x: 106, y: 0, width: 100, height: 32)),
            (c, CGRect(x: 212, y: 0, width: 100, height: 32)),
        ]
        XCTAssertTrue(WorkbenchFilesPane.hiddenChips(frames, width: 220) == (0, 1), "the third is out of view")
        XCTAssertTrue(WorkbenchFilesPane.hiddenChips(frames, width: 180) == (0, 1), "the second, mostly in view, still reads as there")
        XCTAssertTrue(WorkbenchFilesPane.cutChips(frames, width: 180) == (false, true), "but the edge fades")
        XCTAssertTrue(WorkbenchFilesPane.hiddenChips(frames, width: 150) == (0, 2), "mostly out of view")
        XCTAssertTrue(WorkbenchFilesPane.hiddenChips(frames, width: 320) == (0, 0))
        let scrolled = frames.map { ($0.0, $0.1.offsetBy(dx: -120, dy: 0)) }
        XCTAssertTrue(WorkbenchFilesPane.hiddenChips(scrolled, width: 220) == (1, 0), "scrolled to the end: the first is out of view, the second mostly in")
        XCTAssertTrue(WorkbenchFilesPane.hiddenChips(frames, width: 0) == (0, 0), "not laid out yet")
    }

    func testTheTopHostIsTheOneWhoseRowsAreUnderTheHeader() {
        let lab = WorkbenchHostSelection.remote(UUID())
        let spots = [
            WorkbenchRowSpot(host: .remote(UUID()), path: "/a", frame: CGRect(x: 0, y: -60, width: 300, height: 50), dropFolder: "/"),
            WorkbenchRowSpot(host: lab, path: "/srv", frame: CGRect(x: 0, y: 30, width: 300, height: 50), dropFolder: "/srv"),
        ]
        XCTAssertEqual(WorkbenchFilesPane.topHost(spots), lab)
        XCTAssertNil(WorkbenchFilesPane.topHost(spots, below: 500))
    }
}
#endif
