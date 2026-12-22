//
//  WorkbenchCloudTests.swift
//  ExcalidrawZTests
//
//  The transcript mapping, a resting drive, and a person's edits as the sync core expects them.
//

#if os(iOS)
import XCTest
import LLMCore
@testable import ExcalidrawZ

final class WorkbenchCloudTests: XCTestCase {
    private func binding() -> CloudBinding {
        CloudBinding(workspaceID: "w", workspacePath: "/Users/a/Work", sessionID: "session-1")
    }

    private func event(_ type: String, seq: Int, data: [String: Any]) -> [String: Any] {
        ["type": "event", "event": ["type": type, "seq": seq, "time": 1, "data": data] as [String: Any]]
    }

    func testRuntimeContextIsNotShownAsAUserMessage() {
        var state = binding()
        let update = DshTranscript.apply(frames: [
            event("user/message", seq: 1, data: ["content": [["type": "text", "text": "写报告"]], "source": ["kind": "user"]]),
            event("user/message", seq: 2, data: ["content": [["type": "text", "text": "Current runtime context."]], "source": ["kind": "runtime-context"]]),
            event("user/message", seq: 3, data: ["content": [["type": "text", "text": "Time sampled"]], "source": ["kind": "time-context"]]),
        ], to: &state)
        XCTAssertEqual(update.messages.map(\.content), ["写报告"])
        XCTAssertEqual(state.lastSeq, 3)
    }

    func testAToolCallAndItsResultBecomeRows() {
        var state = binding()
        let update = DshTranscript.apply(frames: [
            event("tool/call", seq: 1, data: ["callId": "c1", "name": "write", "arguments": #"{"file_path":"a.md","content":"x","sandbox_permissions":"danger-full-access","justification":"j"}"#]),
            event("tool/result", seq: 2, data: ["message": ["toolCallId": "c1", "content": [["type": "text", "text": "denied"]], "isError": true]]),
        ], to: &state)
        XCTAssertEqual(update.messages.first?.toolCalls?.first?.name, "fs_write")
        let arguments = update.messages.first?.toolCalls?.first?.arguments ?? ""
        XCTAssertTrue(arguments.contains(#""path":"a.md""#), arguments)
        XCTAssertFalse(arguments.contains("sandbox_permissions"), arguments)
        XCTAssertEqual(update.messages.last?.toolCallId, "c1")
        XCTAssertEqual(update.messages.last?.content, "Error: denied")
        XCTAssertTrue(update.messages.allSatisfy { $0.id.hasPrefix("remote-") })
    }

    func testAReconnectSnapshotDoesNotDuplicate() {
        var state = binding()
        let record: [String: Any] = ["type": "event", "event": ["type": "assistant/message", "seq": 4, "data": ["message": ["content": [["type": "text", "text": "好的"]]]]] as [String: Any]]
        let snapshot: [String: Any] = ["type": "snapshot", "records": [record]]
        XCTAssertEqual(DshTranscript.apply(frames: [snapshot], to: &state).messages.count, 1)
        XCTAssertEqual(DshTranscript.apply(frames: [snapshot], to: &state).messages.count, 0)
    }

    func testThisAppsOwnPromptIsNotShownTwice() {
        var state = binding()
        state.ownRequestIDs = ["r1"]
        let update = DshTranscript.apply(frames: [
            event("user/message", seq: 1, data: ["content": [["type": "text", "text": "mine"]], "source": ["kind": "user", "rpcId": "r1"]]),
            event("user/message", seq: 2, data: ["content": [["type": "text", "text": "from the computer"]], "source": ["kind": "user", "rpcId": "other"]]),
        ], to: &state)
        XCTAssertEqual(update.messages.map(\.content), ["from the computer"])
    }

    func testTurnEndReportsItsFailure() {
        var state = binding()
        let failed = DshTranscript.apply(frames: [
            event("turn/end", seq: 1, data: ["reason": ["kind": "error", "error": ["message": "DeepSeek Messages transport failed"]]]),
        ], to: &state)
        XCTAssertTrue(state.sawTurnEnd)
        XCTAssertEqual(failed.error, "DeepSeek Messages transport failed")
        XCTAssertNil(DshTranscript.apply(frames: [event("turn/end", seq: 2, data: ["reason": ["kind": "completed"]])], to: &state).error)
    }

    func testAHandoffRecordSavedBeforeCloudStillDecodes() throws {
        let record = HandoffRecord(
            conversationID: "c", hostID: UUID(), hostName: "h", remoteRoot: "/r", conversationDir: "/r/c", workDir: "/r/c/work",
            localFolder: nil, sessionID: "s", claudePath: "claude", permission: .forward, syncBack: false, status: .idle, migratedAt: Date()
        )
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
        object["cloud"] = nil
        let decoded = try JSONDecoder().decode(HandoffRecord.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(decoded.cloud)
    }

    func testAnOfflineLeaseIsNotLive() {
        XCTAssertFalse(CloudLease(holder: "computer", epoch: 1, expiresAt: 0).isLive())
        // The server's word beats this device's clock, both ways.
        XCTAssertTrue(CloudLease(holder: "computer", epoch: 1, expiresAt: 0, live: true).isLive())
        XCTAssertFalse(CloudLease(holder: "computer", epoch: 1, expiresAt: Date().addingTimeInterval(60).timeIntervalSince1970 * 1000, live: false).isLive())
        XCTAssertTrue(CloudLease(holder: "computer", epoch: 1, expiresAt: Date().addingTimeInterval(60).timeIntervalSince1970 * 1000).isLive())
        XCTAssertFalse(CloudLease(holder: nil, epoch: 0, expiresAt: Date().addingTimeInterval(60).timeIntervalSince1970 * 1000).isLive())
    }

    func testARestingCloudKeepsItsFolderAndStartsOnTheNextTurn() throws {
        let json = #"""
        {"id":"w","path":"/Users/a/Work","rev":3,"sessions":{},
         "lease":{"holder":"cloud","epoch":4,"expiresAt":0,"parked":true,"live":true},
         "sandbox":{"status":"parked","parkedAt":1,"reason":"idle"}}
        """#
        let workspace = try JSONDecoder().decode(CloudWorkspace.self, from: Data(json.utf8))
        XCTAssertTrue(workspace.isInCloud)
        XCTAssertTrue(workspace.isResting)
        XCTAssertTrue(workspace.lease.isLive())
        XCTAssertFalse(DshCloudBackend.isUsable(workspace))

        var running = workspace
        running.sandbox = CloudSandbox(status: "ready")
        XCTAssertFalse(running.isResting)
        // Going to rest is already resting: nothing new should connect to it.
        running.sandbox = CloudSandbox(status: "parking")
        XCTAssertTrue(running.isResting)
        XCTAssertFalse(DshCloudBackend.isUsable(running))
    }

    func testAPersonsEditsNameThingsAsFinderWould() {
        let files: [String: Any] = ["报告.md": [:], "数据/a.csv": [:], "图": [:], "图 2": [:]]
        XCTAssertEqual(CloudFolderEdits.freePath("新.md", in: files), "新.md")
        XCTAssertEqual(CloudFolderEdits.freePath("报告.md", in: files), "报告 2.md")
        XCTAssertEqual(CloudFolderEdits.freePath("图", in: files), "图 3")
        // A folder is taken by what's inside it.
        XCTAssertEqual(CloudFolderEdits.freePath("数据", in: files), "数据 2")
        XCTAssertTrue(CloudFolderEdits.isInside("数据/a.csv", "数据"))
        XCTAssertFalse(CloudFolderEdits.isInside("数据2/a.csv", "数据"))
        XCTAssertTrue(CloudFolderEdits.isInside("anything", ""))
        XCTAssertEqual(CloudFolderEdits.join("", "a.md"), "a.md")
        XCTAssertEqual(CloudFolderEdits.join("数据", "a.md"), "数据/a.md")
        XCTAssertTrue(CloudFolderEdits.isValidName("结论 v2.md"))
        XCTAssertFalse(CloudFolderEdits.isValidName("a/b"))
        XCTAssertFalse(CloudFolderEdits.isValidName(".env"))
        XCTAssertFalse(CloudFolderEdits.isValidName(""))
    }

    func testASplitSessionShowsItsMainLineAgain() {
        // This transcript went up to seq 272 on what became a branch; the main line now ends at 3.
        var state = binding()
        state.lastSeq = 272
        state.ownRequestIDs = ["r1"]
        let suffix = String(state.sessionID.suffix(12))
        let existing: [ChatMessage] = [
            .content(ChatMessageContent(id: "device-1", role: .user, content: "在 iPad 上开始的")),
            .content(ChatMessageContent(id: "remote-user-abc", role: .user, content: "写报告")),
            .content(ChatMessageContent(id: "remote-dsh-\(suffix)-2", role: .assistant, content: "分支上的回答")),
            .content(ChatMessageContent(id: "remote-dsh-\(suffix)-250", role: .assistant, content: "分支上的后面")),
        ]
        let log: [[String: Any]] = [
            ["seq": 1, "type": "user/message", "data": ["content": [["type": "text", "text": "写报告"]], "source": ["kind": "user", "rpcId": "r1"]]],
            ["seq": 2, "type": "assistant/message", "data": ["message": ["content": [["type": "text", "text": "主线的回答"]]]]],
            ["seq": 3, "type": "turn/end", "data": [:]],
        ]
        let rows = DshTranscript.rebuilt(existing, log: log, cursor: &state, onComputer: false)
        XCTAssertEqual(rows.map(\.content), ["在 iPad 上开始的", "写报告", "主线的回答"])
        XCTAssertEqual(rows.map(\.id).first, "device-1")
        XCTAssertEqual(state.lastSeq, 3)
        XCTAssertTrue(state.ownRequestIDs.isEmpty)
    }

    func testAPersonsEditKeepsTheSyncCoresOrder() throws {
        // As decoded from the server, then changed here: dictionaries keep no order of their own.
        let files: [String: Any] = [
            "结论.md": ["size": 3, "exec": false, "sha": "bb", "type": "file"],
            "数据/a.csv": ["exec": true, "type": "file", "size": 1, "sha": "aa"],
            "周报.md": ["sha": "cc", "type": "file", "exec": false, "size": 59],
            "最新": ["target": "周报.md", "type": "link"],
        ]
        let text = try CloudControlClient.tableJSON(files)
        XCTAssertEqual(text, #"{"周报.md":{"type":"file","sha":"cc","size":59,"exec":false},"数据/a.csv":{"type":"file","sha":"aa","size":1,"exec":true},"最新":{"type":"link","target":"周报.md"},"结论.md":{"type":"file","sha":"bb","size":3,"exec":false}}"#)
        XCTAssertNotNil(try JSONSerialization.jsonObject(with: Data(text.utf8)))
    }
}
#endif
