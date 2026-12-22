#if os(iOS)
import XCTest
@testable import ExcalidrawZ

/// Several machines shown at once in the workbench sidebar.
final class WorkbenchHostsTests: XCTestCase {
    private var savedHostIDs: [UUID] = []

    override func setUp() {
        super.setUp()
        clearDefaults()
    }

    @MainActor
    override func tearDown() async throws {
        for id in savedHostIDs { RemoteHostStore.shared.remove(id: id) }
        savedHostIDs = []
        clearDefaults()
    }

    private func clearDefaults() {
        UserDefaults.standard.removeObject(forKey: RemoteWorkbenchState.shownHostsKey)
        UserDefaults.standard.removeObject(forKey: RemoteWorkbenchState.legacySelectedHostKey)
        UserDefaults.standard.removeObject(forKey: RemoteWorkbenchState.hostsHiddenKey)
    }

    /// A saved host at a TEST-NET address, so a stray connection attempt goes nowhere.
    @MainActor
    private func saveHost(_ name: String) -> UUID {
        let host = RemoteHost(name: name, username: "me", addresses: ["192.0.2.\(savedHostIDs.count + 1)"], authMethod: .key)
        RemoteHostStore.shared.save(host)
        savedHostIDs.append(host.id)
        return host.id
    }

    private func node(_ path: String, folder: Bool = true) -> WorkbenchNode {
        WorkbenchNode(name: (path as NSString).lastPathComponent, path: path, isDirectory: folder, size: 0, modified: nil)
    }

    // MARK: - Which machines are shown

    @MainActor
    func testFirstHostByDefaultThenTheShownInHostListOrder() {
        let lab = saveHost("lab")
        let nas = saveHost("nas")
        let state = RemoteWorkbenchState()
        let first = RemoteHostStore.shared.hosts.first.map { WorkbenchHostSelection.remote($0.id) }
        XCTAssertEqual(state.shownHosts, first.map { [$0] }, "none picked yet: the first saved host")

        state.show(.remote(nas))
        state.show(.remote(lab))
        let mine = state.shownHosts.filter { $0 == .remote(lab) || $0 == .remote(nas) }
        XCTAssertEqual(mine, [.remote(lab), .remote(nas)], "host-list order, not the order picked")

        for host in state.shownHosts where host != .remote(nas) { state.hide(host) }
        state.hide(.remote(nas))
        XCTAssertEqual(state.shownHosts, [.remote(nas)], "the last one shown stays")
    }

    @MainActor
    func testShownMachinesComeBackAfterRelaunchWithoutDeletedOnes() {
        _ = saveHost("lab")
        let nas = saveHost("nas")
        let state = RemoteWorkbenchState()
        state.show(.remote(nas))
        for host in state.shownHosts where host != .remote(nas) { state.hide(host) }
        XCTAssertEqual(RemoteWorkbenchState().shownHosts, [.remote(nas)])

        RemoteHostStore.shared.remove(id: nas)
        savedHostIDs.removeAll { $0 == nas }
        XCTAssertFalse(RemoteWorkbenchState().shownHosts.contains(.remote(nas)))
    }

    @MainActor
    func testTheOneMachineShownBeforeUpgradingIsKept() {
        let lab = saveHost("lab")
        UserDefaults.standard.set(lab.uuidString, forKey: RemoteWorkbenchState.legacySelectedHostKey)

        let state = RemoteWorkbenchState()
        XCTAssertEqual(state.shownHosts, [.remote(lab)])

        state.setCollapsed(.remote(lab), true)
        state.show(.remote(lab))
        XCTAssertNil(UserDefaults.standard.string(forKey: RemoteWorkbenchState.legacySelectedHostKey), "the old key is gone once the new one is written")
        XCTAssertEqual(RemoteWorkbenchState().shownHosts, [.remote(lab)])
    }

    @MainActor
    func testAnIPadSavedByAnOlderBuildIsDropped() {
        let lab = saveHost("lab")
        UserDefaults.standard.set(["local", lab.uuidString], forKey: RemoteWorkbenchState.shownHostsKey)
        XCTAssertEqual(RemoteWorkbenchState().shownHosts, [.remote(lab)])
    }

    @MainActor
    func testRemovedHostLeavesTheTree() {
        let lab = saveHost("lab")
        let state = RemoteWorkbenchState()
        state.show(.remote(lab))
        state.toggle(node("/etc"), in: .remote(lab))
        state.setRemoteRoot(.root, for: lab)

        state.hostRemoved(lab)

        XCTAssertFalse(state.shown.contains(.remote(lab)))
        XCTAssertNil(state.selected)
        XCTAssertEqual(state.remoteRoot(for: lab), .home)
    }

    // MARK: - Rows belong to a machine

    @MainActor
    func testSelectionAndExpansionBelongToOneMachine() {
        let lab = saveHost("lab")
        let nas = saveHost("nas")
        let state = RemoteWorkbenchState()
        state.show(.remote(lab))
        state.show(.remote(nas))
        let etc = node("/etc")

        state.toggle(etc, in: .remote(lab))

        XCTAssertTrue(state.isExpanded(etc, in: .remote(lab)))
        XCTAssertFalse(state.isExpanded(etc, in: .remote(nas)), "same path, other machine")
        XCTAssertEqual(state.selected, WorkbenchTreeLocation(host: .remote(lab), path: "/etc"))
        XCTAssertEqual(state.targetFolder(for: .remote(nas)), state.rootPath(for: .remote(nas)), "\"+\" adds to the other host's top while a row of lab is selected")
        XCTAssertNotEqual(
            WorkbenchVisibleRow(host: .remote(nas), node: etc, depth: 0).id,
            WorkbenchVisibleRow(host: .remote(lab), node: etc, depth: 0).id
        )

        state.setRemoteRoot(.root, for: lab)
        XCTAssertNil(state.selected, "the selection belonged to the old tree")
        XCTAssertEqual(state.rootPath(for: .remote(lab)), "/")

        state.toggle(etc, in: .remote(lab))
        state.hide(.remote(lab))
        XCTAssertNil(state.selected, "hidden with its machine")
    }

    func testDropsLandInTheFolderUnderTheFinger() {
        let root = "/srv"
        let lab = WorkbenchHostSelection.remote(UUID())
        let nas = WorkbenchHostSelection.remote(UUID())
        let spots = [
            WorkbenchRowSpot(host: lab, path: "/home/me", frame: CGRect(x: 0, y: 0, width: 200, height: 32), dropFolder: "/home/me"),
            WorkbenchRowSpot(host: lab, path: "/home/me/etc", frame: CGRect(x: 0, y: 32, width: 200, height: 44), dropFolder: "/home/me/etc"),
            WorkbenchRowSpot(host: nas, path: root, frame: CGRect(x: 0, y: 76, width: 200, height: 32), dropFolder: root),
            WorkbenchRowSpot(host: nas, path: root + "/Docs", frame: CGRect(x: 0, y: 108, width: 200, height: 44), dropFolder: root + "/Docs"),
            WorkbenchRowSpot(host: nas, path: root + "/Docs/a.md", frame: CGRect(x: 0, y: 152, width: 200, height: 44), dropFolder: root + "/Docs"),
        ]
        let nasTop = WorkbenchTreeLocation(host: nas, path: root)
        func target(_ y: CGFloat, lastRoot: WorkbenchTreeLocation? = nasTop) -> WorkbenchTreeLocation? {
            RemoteWorkbenchState.dropTarget(atY: y, spots: spots, lastRoot: lastRoot)
        }

        XCTAssertEqual(target(10), WorkbenchTreeLocation(host: lab, path: "/home/me"), "a remote header is its top")
        XCTAssertEqual(target(40), WorkbenchTreeLocation(host: lab, path: "/home/me/etc"), "a remote folder row")
        XCTAssertEqual(target(80), nasTop, "the next header is its top")
        XCTAssertEqual(target(120), WorkbenchTreeLocation(host: nas, path: root + "/Docs"))
        XCTAssertEqual(target(160), WorkbenchTreeLocation(host: nas, path: root + "/Docs"), "a file row stands for its folder")
        XCTAssertEqual(target(400), nasTop, "under every row: the last section's top")
        XCTAssertNil(target(400, lastRoot: nil), "the last section's top isn't known yet")
    }

    // MARK: - Words for several machines

    @MainActor
    func testStatusBarSumsUpTheShownMachines() {
        let none = WorkbenchHostSummary.connection([])
        XCTAssertEqual(none.text, String(localizable: .workbenchStatusNoHosts))
        XCTAssertNil(none.route)

        let one = WorkbenchHostSummary.connection([("lab", .connected(address: "192.0.2.2"))])
        XCTAssertEqual(one.text, String(localizable: .workbenchStatusBarConnected("lab")))
        XCTAssertEqual(one.route, "192.0.2.2")
        XCTAssertEqual(one.color, WB.online)

        let several = WorkbenchHostSummary.connection([
            ("lab", .connected(address: "192.0.2.2")),
            ("nas", .failed("no route")),
            ("pi", .connected(address: "192.0.2.3")),
        ])
        XCTAssertTrue(several.text.contains(String(localizable: .workbenchStatusConnectedCount("2"))), several.text)
        XCTAssertTrue(several.text.contains(String(localizable: .workbenchStatusFailedCount("1"))), several.text)
        XCTAssertFalse(several.text.contains(String(localizable: .workbenchStatusConnectingCount("0"))), "only what applies")
        XCTAssertNil(several.route, "several machines: no single route")
        XCTAssertEqual(several.color, WB.danger)

        let waiting = WorkbenchHostSummary.connection([("lab", .connected(address: "a")), ("nas", .connecting)])
        XCTAssertEqual(waiting.color, WB.warning)
        let all = WorkbenchHostSummary.connection([("lab", .connected(address: "a")), ("nas", .connected(address: "b"))])
        XCTAssertEqual(all.color, WB.online)
    }

    // MARK: - Helpers

    @MainActor
    private func eventually(timeout: TimeInterval = 3, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    // MARK: - Drives shown like hosts

    func testTheLastHostOrDriveShownStays() {
        XCTAssertTrue(RemoteWorkbenchState.canHide(isShown: false, hostsShown: 0, drivesShown: 0))
        XCTAssertFalse(RemoteWorkbenchState.canHide(isShown: true, hostsShown: 1, drivesShown: 0))
        XCTAssertFalse(RemoteWorkbenchState.canHide(isShown: true, hostsShown: 0, drivesShown: 1))
        XCTAssertTrue(RemoteWorkbenchState.canHide(isShown: true, hostsShown: 1, drivesShown: 1))
        XCTAssertTrue(RemoteWorkbenchState.canHide(isShown: true, hostsShown: 0, drivesShown: 2))
    }

    func testTheFirstHostStandsInUnlessEveryHostWasHiddenByHand() {
        let saved = [WorkbenchHostSelection.remote(UUID()), .remote(UUID())]
        XCTAssertEqual(RemoteWorkbenchState.shownHosts([], saved: saved, allHidden: false), [saved[0]])
        XCTAssertEqual(RemoteWorkbenchState.shownHosts([], saved: saved, allHidden: true), [])
        XCTAssertEqual(RemoteWorkbenchState.shownHosts([saved[1]], saved: saved, allHidden: false), [saved[1]])
    }

    func testDrivesAddedBeforeTheChoiceKeepFullAccess() throws {
        let old = try JSONDecoder().decode(CloudDrive.self, from: Data(#"{"id":"d1","name":"云盘"}"#.utf8))
        XCTAssertNil(old.agentAccess)
        XCTAssertEqual(old.access, .full)
        var drive = old
        drive.agentAccess = .readOnly
        let again = try JSONDecoder().decode(CloudDrive.self, from: JSONEncoder().encode(drive))
        XCTAssertEqual(again.access, .readOnly)
    }

    func testADriveFindsItsWorkspaceAndSaysWhereItIs() {
        let drive = CloudDrive(id: "d1", name: "工作", solo: SoloDriveConfig(region: "cn-beijing", bucket: "my-bucket", prefix: "/excalidrawz/"))
        XCTAssertEqual(drive.workspaceID, SoloCloud.workspaceID(bucket: "my-bucket", prefix: "excalidrawz"))
        XCTAssertEqual(drive.address, "OSS · cn-beijing · my-bucket/excalidrawz")
        XCTAssertEqual(drive.ossURL, "oss://my-bucket/excalidrawz/")
        let other = CloudDrive(id: "d2", name: "家里", solo: SoloDriveConfig(region: "cn-beijing", bucket: "my-bucket", prefix: "home"))
        XCTAssertNotEqual(drive.workspaceID, other.workspaceID)
        XCTAssertNotEqual(CloudHub.sectionKey(drive.id), CloudHub.sectionKey(other.id))
    }

    func testADriveCardSaysWhatAHostCardWould() {
        let drive = CloudDrive(id: "d1", name: "工作", solo: SoloDriveConfig(region: "cn-beijing", bucket: "b", prefix: "p"))
        let connected = WorkbenchDriveInfo.make(drive, connection: .connected, folders: 3, usage: CloudUsage(usedBytes: 2_000_000))
        XCTAssertFalse(connected.isFailed)
        XCTAssertTrue(connected.status.hasPrefix(String(localizable: .cloudDriveDetail("3"))))
        XCTAssertTrue(connected.status.contains(CloudUsage(usedBytes: 2_000_000).text))
        XCTAssertEqual(connected.dotColor, WB.online)
        let failed = WorkbenchDriveInfo.make(drive, connection: .failed("网络不通"), folders: nil, usage: nil)
        XCTAssertTrue(failed.isFailed)
        XCTAssertEqual(failed.status, "网络不通")
        XCTAssertEqual(failed.dotColor, WB.danger)
        let off = WorkbenchDriveInfo.make(drive, connection: .disconnected, folders: nil, usage: nil)
        XCTAssertEqual(off.status, String(localizable: .workbenchStatusDisconnected))
        XCTAssertEqual(off.dotColor, WB.offline)
        let connecting = WorkbenchDriveInfo.make(drive, connection: .connecting, folders: nil, usage: nil)
        XCTAssertEqual(connecting.status, String(localizable: .workbenchStatusConnecting))
    }

    func testCloudTurnsFollowTheHostTable() {
        XCTAssertEqual(HandoffStore.dshPreset(access: .full, permission: .forward), .workspaceWrite)
        XCTAssertEqual(HandoffStore.dshPreset(access: .full, permission: .bypass), .fullAccess)
        XCTAssertEqual(HandoffStore.dshPreset(access: .confirmCommands, permission: .bypass), .readOnly)
        XCTAssertEqual(HandoffStore.dshPreset(access: .readOnly, permission: .forward), .locked)
        XCTAssertEqual(HandoffStore.dshPreset(access: .full, permission: .ask), .locked)
    }
}
#endif
