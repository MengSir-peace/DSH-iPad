//
//  WorkbenchCloudHubTests.swift
//  ExcalidrawZTests
//
//  The cloud drive as the App sees it: what a drive's state says, its tasks and file tree, and the
//  transcript. Talking to the bucket and the sandbox service is in WorkbenchSoloTests.
//

#if os(iOS)
import XCTest
import LLMCore
@testable import ExcalidrawZ

final class WorkbenchCloudHubTests: XCTestCase {
    private static func driveJSON(expires: Double, sandbox: String = "null", activity: String = "null", notices: String = "[]") -> String {
        """
        {"id":"w1","kind":"drive","path":"/home/user/云盘","title":"云盘","rev":12,"revAt":1794026000000,
         "lease":{"holder":"cloud","epoch":3,"expiresAt":\(expires)},
         "sessions":{"s1":{"id":"s1","title":"整理 Q3","summary":"草稿写好了","updatedAt":1794026000000,"lastSeq":9,"location":"cloud","rev":12},
                     "s2":{"id":"s2","title":"核对退款","updatedAt":1794025000000,"lastSeq":3,"location":"cloud","rev":11}},
         "sandbox":\(sandbox),"activity":\(activity),"notices":\(notices)}
        """
    }

    private var liveUntil: Double { Date().addingTimeInterval(60).timeIntervalSince1970 * 1000 }

    private func workspace(_ json: String) throws -> CloudWorkspace {
        try JSONDecoder().decode(CloudWorkspace.self, from: Data(json.utf8))
    }

    // MARK: - The drive's state

    func testADriveDecodesItsTasksAndNotices() throws {
        let w = try workspace(Self.driveJSON(
            expires: liveUntil,
            activity: #"{"side":"cloud","at":1,"running":["s1"],"pending":{"s2":["question"]}}"#,
            notices: #"[{"id":"n1","kind":"mass-delete","side":"cloud","at":1,"count":812,"total":1204},{"id":"n2","kind":"both-changed","path":"a.md","copy":"a (副本).md","resolved":{"action":"dismiss","at":2}}]"#
        ))
        XCTAssertEqual(w.name, "云盘")
        XCTAssertTrue(w.isDrive)
        XCTAssertEqual(w.openNotices.map(\.id), ["n1"], "a resolved notice no longer shows")
        XCTAssertTrue(w.isRunning("s1"))
        XCTAssertFalse(w.isRunning("s2"))
        XCTAssertTrue(w.needsYou("s2"))
        XCTAssertEqual(w.otherTasks(than: "s1"), 1)
    }

    func testALinkInChatNamesAFileInsideTheDrive() throws {
        let drive = try workspace(Self.driveJSON(expires: liveUntil))
        let path = { CloudHub.relativePath($0, in: drive) }
        XCTAssertEqual(path("output/%E7%AE%80%E6%8A%A5.pptx"), "output/简报.pptx")
        XCTAssertEqual(path("./output/a.png#top"), "output/a.png")
        XCTAssertEqual(path("/home/user/云盘/周报/a.png"), "周报/a.png")
        XCTAssertEqual(path("file:///home/user/云盘/a.md"), "a.md")
        XCTAssertNil(path("/etc/passwd"))
        XCTAssertNil(path("../other/a.md"))
    }

    func testOnlyAReadySandboxIsUsable() throws {
        let ready = #"{"status":"ready"}"#
        XCTAssertTrue(DshCloudBackend.isUsable(try workspace(Self.driveJSON(expires: liveUntil, sandbox: ready))))
        XCTAssertFalse(DshCloudBackend.isUsable(try workspace(Self.driveJSON(expires: liveUntil, sandbox: #"{"status":"starting"}"#))))
        XCTAssertFalse(DshCloudBackend.isUsable(try workspace(Self.driveJSON(expires: 0, sandbox: ready))))
    }

    func testADriveWithNoSandboxRests() throws {
        let json = """
        {"id":"w9","kind":"drive","path":"/home/user/云盘","title":"云盘","rev":0,
         "lease":{"holder":"cloud","epoch":1,"expiresAt":0,"parked":true,"live":true},
         "sessions":{},"sandbox":{"status":"parked","reason":"new"},"notices":[]}
        """
        let w = try workspace(json)
        XCTAssertTrue(w.isResting, "nothing runs until the first message")
        XCTAssertTrue(w.lease.isLive())
        XCTAssertEqual(w.statusText, String(localizable: .syncedStatusResting))
    }

    func testTheTaskWaitingOnAPersonComesFirst() throws {
        let w = try workspace(Self.driveJSON(expires: liveUntil, activity: #"{"pending":{"s2":["approval"]}}"#))
        let tasks = CloudHub.sortedTasks([w])
        XCTAssertEqual(tasks.map(\.id), ["s2", "s1"])
        XCTAssertTrue(tasks[0].needsYou)
    }

    func testARevisionBecomesATree() {
        let revision = CloudRevision(rev: 4, createdAt: 9, files: [
            "报告.md": .init(type: "file", sha: "a", size: 3, target: nil),
            "数据/q3.csv": .init(type: "file", sha: "b", size: 5, target: nil),
            "数据/原始/x.csv": .init(type: "file", sha: "c", size: 7, target: nil),
            "最新.md": .init(type: "link", sha: nil, size: nil, target: "报告.md"),
            "断开.md": .init(type: "link", sha: nil, size: nil, target: "../外面.md"),
        ])
        let tree = CloudTree(revision: revision, root: "/w")
        XCTAssertEqual(tree.children[""]?.map(\.name), ["数据", "报告.md", "最新.md"], "folders first; a link to nowhere known isn't listed")
        XCTAssertEqual(tree.children["数据"]?.map(\.name), ["原始", "q3.csv"])
        XCTAssertEqual(tree.children["数据/原始"]?.first?.path, "/w/数据/原始/x.csv")
        XCTAssertEqual(tree.shas["最新.md"], "a", "a link reads as what it points at")
    }

    func testAQuestionFrameBecomesACard() throws {
        let question = try XCTUnwrap(DshQuestionRequest(eventID: "e1", sessionID: "s1", request: [
            "questions": [
                ["id": "q1", "question": "按哪份算？", "options": [["label": "合同", "description": "已签"], ["label": "预算表"]], "multiSelect": false],
                ["id": "q2", "question": "写点什么"],
            ],
        ]))
        XCTAssertEqual(question.items.map(\.id), ["q1", "q2"])
        XCTAssertEqual(question.items[0].options.first?.description, "已签")
        XCTAssertTrue(question.items[1].options.isEmpty)
        XCTAssertNil(DshQuestionRequest(eventID: "e2", sessionID: "s1", request: ["questions": []]))
    }

    // MARK: - The transcript

    private func binding() -> CloudBinding { CloudBinding(workspaceID: "w1", workspacePath: "/w", sessionID: "session-s1") }

    private func toolFrames() -> [[String: Any]] {
        [["records": [
            ["event": ["type": "tool/call", "seq": 1, "data": ["callId": "c1", "name": "read", "arguments": #"{"file_path":"a.md"}"#]] as [String: Any]],
            ["event": ["type": "tool/result", "seq": 2, "data": ["message": ["toolCallId": "c1", "content": [["type": "text", "text": "x"]]]]] as [String: Any]],
            ["event": ["type": "assistant/message", "seq": 3, "data": ["message": ["content": [["type": "text", "text": "草稿写好了"]]]]] as [String: Any]],
        ]]]
    }

    private func record(handedOver: Bool) -> HandoffRecord {
        var record = HandoffRecord(
            conversationID: "c", hostID: UUID(), hostName: "云端", remoteRoot: "/w", conversationDir: "/w", workDir: "/w/ipad-files",
            localFolder: nil, sessionID: "session-s1", claudePath: "", permission: .forward, syncBack: false, status: .idle, sessionStarted: true, migratedAt: Date()
        )
        var cloud = binding()
        cloud.handedOverAt = handedOver ? Date() : nil
        record.cloud = cloud
        return record
    }

    func testWhatRanOnTheComputerDoesNotClaimTheCloud() {
        var state = binding()
        let update = DshTranscript.apply(frames: toolFrames(), to: &state, onComputer: true)
        XCTAssertTrue(update.messages.allSatisfy { ClaudeStream.isRemoteMessage($0.id) }, "not this App's to edit")
        let items = WorkbenchTranscript.items(from: update.messages.map(ChatMessage.content), isRunning: false, remoteHost: "云端")
        guard case .tool(let tool)? = items.first else { return XCTFail("no tool row") }
        XCTAssertNil(tool.remoteHost)
        XCTAssertFalse(items.contains(where: WorkbenchTranscript.isRemoteItem))
    }

    func testATaskOnlyReadHasNoHandoverCard() {
        var state = binding()
        let update = DshTranscript.apply(frames: toolFrames(), to: &state, onComputer: true)
        let items = WorkbenchTranscript.items(from: update.messages.map(ChatMessage.content), isRunning: false)
        let rows = WorkbenchTranscript.rows(items, record: record(handedOver: false), dividerText: "下面", aboveText: "上面")
        XCTAssertFalse(rows.contains { if case .handoffCard = $0 { return true } else { return false } })
    }

    func testAHandoverSplitsTheTranscriptWhereItHappened() {
        var state = binding()
        let before = DshTranscript.apply(frames: toolFrames(), to: &state, onComputer: true).messages
        let after = DshTranscript.apply(frames: [["records": [
            ["event": ["type": "assistant/message", "seq": 4, "data": ["message": ["content": [["type": "text", "text": "云端的回答"]]]]] as [String: Any]],
        ]]], to: &state).messages
        let items = WorkbenchTranscript.items(from: (before + after).map(ChatMessage.content), isRunning: false, remoteHost: "云端")
        let rows = WorkbenchTranscript.rows(items, record: record(handedOver: true), dividerText: "下面", aboveText: "上面")
        let kinds: [String] = rows.map {
            switch $0 {
                case .handoffCard: return "card"
                case .handoffDivider(let text), .handoffAbove(let text): return text
                default: return "item"
            }
        }
        XCTAssertEqual(kinds, ["item", "item", "上面", "card", "下面", "item"])
        XCTAssertEqual(Set(rows.map(\.id)).count, rows.count, "rows are identified uniquely")
    }

    func testAnApprovalReasonKeepsOnlyWhatMeansSomethingToAPerson() {
        XCTAssertEqual(DshTranscript.plainReason("允许本次操作使用 danger-full-access 权限：汇率接口要联网"), "汇率接口要联网")
        XCTAssertEqual(DshTranscript.plainReason("Allow this call with danger-full-access: needs the network"), "needs the network")
        XCTAssertNil(DshTranscript.plainReason("允许本次操作使用 danger-full-access 权限"))
        XCTAssertEqual(DshTranscript.plainReason("要访问工作区之外的文件"), "要访问工作区之外的文件")
        XCTAssertNil(DshTranscript.plainReason("  "))
    }

    // MARK: - Where a new conversation runs

    func testANewConversationGoesStraightToTheOnlyDrive() throws {
        let drive = try workspace(Self.driveJSON(expires: liveUntil))
        var other = drive
        other.id = "w2"
        let onlyPlace = WorkbenchHandoffFlow.onlyPlace(hostCount:workspaces:)
        XCTAssertEqual(onlyPlace(0, [drive])?.id, "w1")
        XCTAssertNil(onlyPlace(1, [drive]), "a saved host is somewhere else to pick")
        XCTAssertNil(onlyPlace(0, [drive, other]), "two drives to pick from")
        XCTAssertNil(onlyPlace(0, []), "no drive connected")
    }
}
#endif
