//
//  WorkbenchHostDshTests.swift
//  ExcalidrawZTests
//
//  A remote host's dsh: what each access level and composer mode let a turn do, the config
//  the App writes there, and the transcript of a host session.
//

#if os(iOS)
import XCTest
import LLMCore
@testable import ExcalidrawZ

final class WorkbenchHostDshTests: XCTestCase {
    func testTheHostsLevelIsACeilingTheComposerCannotLift() {
        func preset(_ access: RemoteHost.AgentAccess, _ permission: HandoffRecord.Permission) -> DshRemote.Preset {
            HandoffStore.dshPreset(access: access, permission: permission)
        }
        XCTAssertEqual(preset(.full, .forward), .workspaceWrite)
        XCTAssertEqual(preset(.full, .bypass), .fullAccess)
        XCTAssertEqual(preset(.full, .ask), .locked)
        XCTAssertEqual(preset(.confirmCommands, .forward), .readOnly)
        XCTAssertEqual(preset(.confirmCommands, .bypass), .readOnly)
        XCTAssertEqual(preset(.confirmCommands, .ask), .locked)
        XCTAssertEqual(preset(.readOnly, .forward), .locked)
        XCTAssertEqual(preset(.readOnly, .bypass), .locked)
        XCTAssertEqual(preset(.readOnly, .ask), .locked)
    }

    func testThePatchNamesEveryPresetAndKeepsTheKeyOut() {
        let model = DshRemote.Model(baseURL: "https://api.example.com/anthropic", model: "m-1", key: "sk-secret-123")
        let patch = DshRemote.patch(root: "/home/u/.excalidrawz/dsh", model: model)
        for preset in [DshRemote.Preset.locked, .readOnly, .workspaceWrite, .fullAccess] {
            XCTAssertTrue(patch.contains("      \(preset.rawValue):\n"), preset.rawValue)
        }
        XCTAssertTrue(patch.contains(#"name: "/home/u/.excalidrawz/dsh/approvals.mjs""#))
        XCTAssertTrue(patch.contains(#"baseURL: "https://api.example.com/anthropic""#))
        XCTAssertTrue(patch.contains("apiKeyEnv: DEEPSEEK_API_KEY"))
        XCTAssertFalse(patch.contains("sk-secret"))
    }

    func testANewKeyOrModelRestartsDshButTheKeyIsOnlyHashed() {
        let base = DshRemote.Model(baseURL: "https://a", model: "m", key: "k1")
        let same = DshRemote.fingerprint(model: base, dsh: "/usr/bin/dsh")
        XCTAssertEqual(same, DshRemote.fingerprint(model: base, dsh: "/usr/bin/dsh"))
        var otherKey = base
        otherKey.key = "k2"
        XCTAssertNotEqual(same, DshRemote.fingerprint(model: otherKey, dsh: "/usr/bin/dsh"))
        var otherModel = base
        otherModel.model = "m2"
        XCTAssertNotEqual(same, DshRemote.fingerprint(model: otherModel, dsh: "/usr/bin/dsh"))
        XCTAssertFalse(same.contains("k1"))
        XCTAssertEqual(same.count, 24)
    }

    func testTheNodeVersionIsReadFromItsOutput() {
        var probe = DshRemote.Probe(home: "/home/u", dshPath: "/usr/bin/dsh", version: "0.2.2-rc.1", nodeVersion: "v24.9.0")
        XCTAssertEqual(probe.nodeMajor, 24)
        XCTAssertFalse(probe.nodeTooOld)
        probe.nodeVersion = "v22.23.3"
        XCTAssertTrue(probe.nodeTooOld)
        probe.nodeVersion = nil
        XCTAssertFalse(probe.nodeTooOld)
        XCTAssertEqual(HandoffStore.shortVersion("dsh 0.2.2-rc.1"), "0.2.2-rc.1")
        XCTAssertEqual(HandoffStore.shortVersion("0.2.2"), "0.2.2")
    }

    func testAHostSessionsPathsOpenUnderItsMount() {
        var binding = HostDshBinding(sessionID: "session-abc", cwd: "/home/u")
        let update = DshTranscript.apply(frames: [
            ["type": "event", "event": ["type": "tool/call", "seq": 4, "time": 1, "data": [
                "callId": "c1", "name": "read", "arguments": #"{"path":"/home/u/notes.md"}"#,
            ]] as [String: Any]],
        ], to: &binding, mount: "lanvm2")
        let arguments = update.messages.first?.toolCalls?.first?.arguments ?? "{}"
        let input = try? JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any]
        XCTAssertEqual(input?["path"] as? String, "/remote/lanvm2/home/u/notes.md")
        XCTAssertEqual(binding.lastSeq, 4)
    }

    func testAnApprovalFromTheHostShowsTheCallItCameWith() {
        let waiting = DshHostApproval(
            id: "a1", sessionId: "session-abc", toolName: "bash", callId: "c9",
            arguments: #"{"command":"rm -rf build"}"#, reason: "允许本次操作使用 workspace-write 权限：清理构建目录", createdAt: 1_700_000_000_000
        )
        let card = HandoffStore.remoteApproval(waiting, conversationID: "conv", fallbackInput: "{}")
        XCTAssertEqual(card.input, #"{"command":"rm -rf build"}"#)
        XCTAssertEqual(card.reason, "清理构建目录")
        XCTAssertEqual(card.createdAt, Date(timeIntervalSince1970: 1_700_000_000))
    }

    func testTheHostsWaitingApprovalsAndQuestionsAreToldApart() {
        let reply = #"""
        {"items":[
          {"id":"q1","kind":"question","sessionId":"s1","createdAt":20,"questions":[{"id":"x","question":"Which?","options":[{"label":"A"},{"label":"B"}]}]},
          {"id":"a1","kind":"approval","sessionId":"s1","toolName":"bash","callId":"c1","arguments":null,"reason":"why","createdAt":10}
        ]}
        """#
        let pending = DshHostBackend.parsePending(Data(reply.utf8))
        XCTAssertEqual(pending.approvals.map(\.id), ["a1"])
        XCTAssertNil(pending.approvals.first?.arguments)
        XCTAssertEqual(pending.questions.map(\.eventID), ["q1"])
        XCTAssertEqual(pending.questions.first?.items.first?.options.map(\.label), ["A", "B"])
    }

    func testACommandThatExitedNonzeroShowsAsFailed() {
        XCTAssertTrue(WorkbenchTranscript.exitedNonzero("bash: x: Permission denied\n[sandbox: file access denied under read-only mode]\n[exit code: 1]"))
        XCTAssertFalse(WorkbenchTranscript.exitedNonzero("hello\n[exit code: 0]"))
        XCTAssertFalse(WorkbenchTranscript.exitedNonzero("hello from full"))
        XCTAssertFalse(WorkbenchTranscript.exitedNonzero("[exit code: 1]\nthe log said so earlier\n1\n2\n3\n4"))
    }

    func testRecordsSavedBeforeHostDshStillDecode() throws {
        let record = HandoffRecord(
            conversationID: "c", hostID: UUID(), hostName: "h", remoteRoot: "/r", conversationDir: "/r/c", workDir: "/r/c/work",
            localFolder: nil, sessionID: "s", claudePath: "claude", permission: .forward, syncBack: false, status: .idle, migratedAt: Date()
        )
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as! [String: Any]
        json["dsh"] = nil
        let decoded = try JSONDecoder().decode(HandoffRecord.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(decoded.dsh)
        XCTAssertEqual(decoded.engineLabel, nil)
    }
}
#endif
