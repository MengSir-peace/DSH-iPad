#if os(iOS)
import XCTest
@testable import ExcalidrawZ

/// The workbench in narrow windows (Split View, Slide Over): drawer and one pane at a time.
@MainActor
final class WorkbenchLayoutTests: XCTestCase {
    private func remoteTab(_ name: String) -> WorkbenchTab {
        .remoteFile(hostID: UUID(), node: WorkbenchNode(name: name, path: "/srv/\(name)", isDirectory: false, size: 0, modified: nil))
    }

    func testLayoutByWindowWidth() {
        // Slide Over, a third of a split, half of an 11" split.
        XCTAssertEqual(RemoteWorkbenchState.layout(forWidth: 320), .narrow)
        XCTAssertEqual(RemoteWorkbenchState.layout(forWidth: 507), .narrow)
        XCTAssertEqual(RemoteWorkbenchState.layout(forWidth: 600), .narrow)
        // Half of a 13" split, 11" portrait, two thirds of an 11" split.
        XCTAssertEqual(RemoteWorkbenchState.layout(forWidth: 683), .medium)
        XCTAssertEqual(RemoteWorkbenchState.layout(forWidth: 834), .medium)
        // 13" portrait and landscape, 11" landscape.
        XCTAssertEqual(RemoteWorkbenchState.layout(forWidth: 1032), .wide)
        XCTAssertEqual(RemoteWorkbenchState.layout(forWidth: 1210), .wide)
        XCTAssertEqual(RemoteWorkbenchState.layout(forWidth: 1376), .wide)
    }

    func testOpeningAFileInANarrowWindowShowsTheEditor() {
        let state = RemoteWorkbenchState()
        state.layout = .narrow
        state.narrowPane = .browse
        state.open(remoteTab("a.txt"))
        XCTAssertEqual(state.narrowPane, .editor)
    }

    func testWideWindowsLeaveThePaneAlone() {
        let state = RemoteWorkbenchState()
        state.narrowPane = .agent
        state.open(remoteTab("a.txt"))
        XCTAssertEqual(state.narrowPane, .agent)
    }

    func testOpeningAFileClosesTheDrawer() async throws {
        let state = RemoteWorkbenchState()
        state.layout = .medium
        state.isSidebarDrawerOpen = true
        state.open(remoteTab("a.txt"))
        XCTAssertTrue(state.isSidebarDrawerOpen, "not in the frame the conversation resizes in")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(state.isSidebarDrawerOpen)
    }

    func testLeavingMediumClosesTheDrawer() {
        let state = RemoteWorkbenchState()
        state.layout = .medium
        state.isSidebarDrawerOpen = true
        state.layout = .wide
        XCTAssertFalse(state.isSidebarDrawerOpen)
    }

    func testClosingTheLastTabGoesBackToBrowsing() {
        let state = RemoteWorkbenchState()
        state.layout = .narrow
        let first = remoteTab("a.txt")
        let second = remoteTab("b.txt")
        state.open(first)
        state.open(second)
        state.close(first.id)
        XCTAssertEqual(state.narrowPane, .editor)
        state.close(second.id)
        XCTAssertEqual(state.narrowPane, .browse)
    }
}
#endif
