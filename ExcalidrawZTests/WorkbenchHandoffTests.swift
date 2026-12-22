#if os(iOS)
import XCTest
import LLMCore
@testable import ExcalidrawZ

/// Handing a conversation to Claude Code on a remote machine: the parts without a network.
final class WorkbenchHandoffTests: XCTestCase {
    // MARK: - stream-json

    private let initLine = #"{"type":"system","subtype":"init","cwd":"/home/ubuntu/.excalidrawz/handoff/c1/work","session_id":"5f00169e-5cdf-437a-8e45-30afb2cb23b0","tools":["Bash"],"model":"claude-opus-5-5","claude_code_version":"2.1.316","apiKeySource":"ANTHROPIC_API_KEY"}"#
    private let assistantLine = #"{"type":"assistant","message":{"id":"msg_1","role":"assistant","content":[{"type":"text","text":"Let me look."},{"type":"tool_use","id":"toolu_01ABC","name":"Read","input":{"file_path":"/home/ubuntu/.excalidrawz/handoff/c1/work/HANDOFF.md"}}]},"session_id":"5f00169e","uuid":"u-1"}"#
    private let toolResultLine = ##"{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_01ABC","type":"tool_result","content":"# Handoff from iPad\nline two","is_error":false}]},"session_id":"5f00169e","uuid":"u-2"}"##
    private let errorResultLine = #"{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_02","type":"tool_result","content":[{"type":"text","text":"No such file"}],"is_error":true}]},"uuid":"u-3"}"#
    private let resultLine = #"{"type":"result","subtype":"success","is_error":false,"result":"Done: merged 37 files.","total_cost_usd":0.42,"num_turns":5,"session_id":"5f00169e"}"#
    private let apiErrorLine = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Invalid API key · Fix external API key"}]},"error":"authentication_failed","uuid":"u-4"}"#

    func testInitEventCarriesSessionVersionAndModel() {
        XCTAssertEqual(
            ClaudeStream.parse(line: initLine, mount: "lab"),
            .initSession(id: "5f00169e-5cdf-437a-8e45-30afb2cb23b0", version: "2.1.316", model: "claude-opus-5-5")
        )
    }

    func testAssistantEventBecomesTextWithToolCallsAndRemotePaths() throws {
        guard case .message(let content)? = ClaudeStream.parse(line: assistantLine, mount: "lab") else {
            return XCTFail("expected a message")
        }
        XCTAssertEqual(content.role, .assistant)
        XCTAssertEqual(content.id, "remote-u-1")
        XCTAssertEqual(content.content, "Let me look.")
        let call = try XCTUnwrap(content.toolCalls?.first)
        XCTAssertEqual(call.id, "toolu_01ABC")
        XCTAssertEqual(call.name, "fs_read", "Claude's Read reads like the app's fs_read")
        let args = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(call.arguments.utf8)) as? [String: String])
        XCTAssertEqual(args["path"], "/remote/lab/home/ubuntu/.excalidrawz/handoff/c1/work/HANDOFF.md")
        XCTAssertNil(args["file_path"])
    }

    func testToolResultsBecomeToolMessagesAndErrorsAreMarked() {
        guard case .message(let ok)? = ClaudeStream.parse(line: toolResultLine, mount: nil) else { return XCTFail() }
        XCTAssertEqual(ok.role, .tool)
        XCTAssertEqual(ok.toolCallId, "toolu_01ABC")
        XCTAssertEqual(ok.content, "# Handoff from iPad\nline two")

        guard case .message(let failed)? = ClaudeStream.parse(line: errorResultLine, mount: nil) else { return XCTFail() }
        XCTAssertEqual(failed.content, "Error: No such file")
        XCTAssertEqual(failed.toolCallId, "toolu_02")
    }

    func testResultAndApiErrorEvents() {
        XCTAssertEqual(
            ClaudeStream.parse(line: resultLine, mount: nil),
            .result(isError: false, text: "Done: merged 37 files.", costUSD: 0.42, turns: 5)
        )
        XCTAssertEqual(ClaudeStream.parse(line: apiErrorLine, mount: nil), .apiError("Invalid API key · Fix external API key"))
        XCTAssertNil(ClaudeStream.parse(line: "", mount: nil))
        XCTAssertNil(ClaudeStream.parse(line: "not json", mount: nil))
    }

    func testRemoteToolRowsAreTaggedAndSeparatedFromLocalOnes() throws {
        guard case .message(let assistant)? = ClaudeStream.parse(line: assistantLine, mount: "lab"),
              case .message(let result)? = ClaudeStream.parse(line: toolResultLine, mount: "lab") else { return XCTFail() }
        let local = ChatMessageContent(id: "m-local", role: .user, content: "merge the csv files")
        let items = WorkbenchTranscript.items(from: [.content(local), .content(assistant), .content(result)], isRunning: false, remoteHost: "lab-01")
        XCTAssertEqual(items.count, 3)
        guard case .tool(let tool) = items[2] else { return XCTFail("expected a tool row") }
        XCTAssertEqual(tool.remoteHost, "lab-01")
        XCTAssertEqual(tool.state, .done)
        XCTAssertEqual(tool.openPath, "/remote/lab/home/ubuntu/.excalidrawz/handoff/c1/work/HANDOFF.md")

        let record = makeRecord()
        let rows = WorkbenchTranscript.rows(items, record: record, dividerText: "after")
        XCTAssertEqual(rows.map(\.id), ["m-local", "handoff-card", "handoff-divider", "remote-u-1", "tool:toolu_01ABC"])

        let onlyLocal = WorkbenchTranscript.rows([items[0]], record: record, dividerText: "after")
        XCTAssertEqual(onlyLocal.map(\.id), ["m-local", "handoff-card"], "the card closes the transcript until the remote machine answers")
        XCTAssertEqual(WorkbenchTranscript.rows(items, record: nil, dividerText: "").count, 3)
    }

    func testReaderKeepsPartialLines() {
        var reader = ClaudeStreamReader()
        XCTAssertEqual(reader.lines(appending: Data("{\"a\":1}\n{\"b\"".utf8)), ["{\"a\":1}"])
        XCTAssertEqual(reader.lines(appending: Data(":2}\n".utf8)), ["{\"b\":2}"])
        XCTAssertNil(reader.flush())
        XCTAssertEqual(reader.lines(appending: Data("tail".utf8)), [])
        XCTAssertEqual(reader.flush(), "tail")
    }

    // MARK: - HANDOFF.md

    // MARK: - Record

    func testRecordRoundTripsAndPaths() throws {
        var record = makeRecord()
        record.queued = ["next"]
        record.manifest = ["dataset/a.csv": HandoffFileStamp(size: 10, modified: 1_700_000_000)]
        let data = try JSONEncoder().encode(record)
        let back = try JSONDecoder().decode(HandoffRecord.self, from: data)
        XCTAssertEqual(back, record)
        XCTAssertEqual(record.logPath(turn: 2), "/home/u/.excalidrawz/handoff/abcd1234/turns/2.jsonl")
        XCTAssertEqual(record.approvalsDir, "/home/u/.excalidrawz/handoff/abcd1234/approvals")
        XCTAssertEqual(record.sessionShort, "a3f9")
        XCTAssertTrue(record.isTurnActive)
        record.status = .idle
        XCTAssertFalse(record.isTurnActive)
    }

    @MainActor
    func testLocationIgnoresPulledBackRecords() {
        var record = makeRecord()
        record.status = .pulledBack
        XCTAssertFalse(WorkbenchRunLocation.remote(record).isRemote == false)
        XCTAssertEqual(WorkbenchRunLocation.local.isRemote, false)
        XCTAssertNil(HandoffStore.shared.record(for: "nothing"))
        XCTAssertEqual(HandoffStore.shared.location(for: nil), .local)
    }

    // MARK: - Remote helpers

    func testProbeAndInstallerLogCleanup() {
        XCTAssertEqual(ClaudeCodeRemote.cleaned("\u{1B}[32m✔ done\u{1B}[0m\r\nprogress 10%\rprogress 100%"), "✔ done\nprogress 100%")
        XCTAssertEqual(ClaudeCodeRemote.root(home: "/home/u"), "/home/u/.excalidrawz/handoff")
        XCTAssertTrue(ClaudeCodeRemote.approveScript.contains("tools/call"))
        XCTAssertTrue(ClaudeCodeRemote.runTurnScript.contains("--permission-prompt-tool mcp__ipad__approve"))
        XCTAssertTrue(ClaudeCodeRemote.stopTurnScript.contains("pkill"))
    }

    func testKeyCheckReadsTheResultObject() {
        let ok = #"{"type":"result","subtype":"success","is_error":false,"result":"OK","session_id":"x"}"#
        XCTAssertEqual(ClaudeCodeRemote.parseKeyCheck("some warning\n" + ok), .init(ok: true, message: "OK"))
        let bad = #"{"type":"result","is_error":true,"result":"Invalid API key · Fix external API key"}"#
        XCTAssertEqual(ClaudeCodeRemote.parseKeyCheck(bad), .init(ok: false, message: "Invalid API key · Fix external API key"))
        XCTAssertFalse(ClaudeCodeRemote.parseKeyCheck("command not found").ok)
        XCTAssertEqual(WorkbenchHandoffSheet.masked("sk-ant-api03-abcdefgh1234"), "sk-ant…1234")
    }

    // MARK: - Files the conversation used

    func testPermissionModesMapToClaudeCode() throws {
        XCTAssertEqual(HandoffRecord.Permission.forward.claudeMode, "default")
        XCTAssertEqual(HandoffRecord.Permission.bypass.claudeMode, "bypassPermissions")
        XCTAssertEqual(HandoffRecord.Permission.ask.claudeMode, "dontAsk")
        // A record saved before Ask existed still loads.
        var record = makeRecord()
        record.permission = .ask
        let back = try JSONDecoder().decode(HandoffRecord.self, from: JSONEncoder().encode(record))
        XCTAssertEqual(back.permission, .ask)
    }

    // MARK: - Helpers

    private func makeRecord() -> HandoffRecord {
        HandoffRecord(
            conversationID: "conv-1",
            hostID: UUID(),
            hostName: "lab-01",
            remoteRoot: "/home/u/.excalidrawz/handoff",
            conversationDir: "/home/u/.excalidrawz/handoff/abcd1234",
            workDir: "/home/u/.excalidrawz/handoff/abcd1234/work",
            localFolder: "/ipad/dataset",
            sessionID: "a3f9c0de-0000-4000-8000-000000000000",
            claudePath: "/home/u/.local/bin/claude",
            claudeVersion: "2.1.316",
            permission: .forward,
            syncBack: true,
            status: .running,
            migratedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
    }
}
#endif
