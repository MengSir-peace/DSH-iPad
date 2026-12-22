import XCTest
import LLMCore
@testable import ExcalidrawZ

/// "Agent Auto": a conversation that grants its own approvals.
final class WorkbenchAgentAutoModeTests: XCTestCase {
    private static func conversation(_ id: String) -> Conversation {
        let question = ChatMessageContent(id: "\(id)-q", role: .user, content: "question \(id)")
        return Conversation(id: id, type: .regular, title: "New conversation", messages: [.content(question)])
    }

    // MARK: - Store

    @MainActor
    func testAutoIsPerConversation() {
        let store = LLMStateObject(persistenceProvider: nil)
        store.setAutoApprove(true, conversationID: "a")
        XCTAssertTrue(store.isAutoApproving("a"))
        XCTAssertFalse(store.isAutoApproving("b"))
        store.setAutoApprove(false, conversationID: "a")
        XCTAssertFalse(store.isAutoApproving("a"))
    }

    @MainActor
    func testDeletingAConversationForgetsItsAuto() async throws {
        let store = LLMStateObject(persistenceProvider: nil)
        store.conversations = .loaded(data: [Self.conversation("a"), Self.conversation("b")])
        store.setAutoApprove(true, conversationID: "a")
        store.setAutoApprove(true, conversationID: "b")

        try await store.deleteConversation("a")

        XCTAssertFalse(store.isAutoApproving("a"))
        XCTAssertTrue(store.isAutoApproving("b"))
        XCTAssertNil(store.getConversation(by: "a"))
    }

    // MARK: - Transcript

    #if os(iOS)
    func testTranscriptMarksAutoApprovedCalls() {
        var assistant = ChatMessageContent(id: "r", role: .assistant, content: "")
        assistant.toolCalls = [
            ToolCall(id: "auto", name: "ssh_exec", arguments: #"{"host":"lab","command":"ls"}"#),
            ToolCall(id: "plain", name: "fs_read", arguments: #"{"path":"/ipad/a.txt"}"#),
        ]
        let messages: [ChatMessage] = [
            .content(ChatMessageContent(id: "q", role: .user, content: "go")),
            .content(assistant),
            .content(ChatMessageContent(id: "t-auto", role: .tool, content: "ok", toolCallId: "auto")),
            .content(ChatMessageContent(id: "t-plain", role: .tool, content: "ok", toolCallId: "plain")),
        ]

        let items = WorkbenchTranscript.items(from: messages, isRunning: false) { $0 == "auto" }
        let tools = items.compactMap { item -> WorkbenchToolItem? in
            if case .tool(let tool) = item { return tool }
            return nil
        }

        XCTAssertEqual(tools.map(\.id), ["auto", "plain"])
        XCTAssertEqual(tools.map(\.isAutoApproved), [true, false])
    }

    // MARK: - Controller

    @MainActor
    func testAutoPickedBeforeTheFirstMessageWaitsForTheConversation() async throws {
        try await withAutoDefaults {
            let (agent, store) = Self.makeAgent(open: nil)

            agent.choose(.auto)
            XCTAssertEqual(agent.mode, .auto)
            XCTAssertTrue(agent.autoForNewConversation)
            XCTAssertTrue(store.autoApproveConversationIDs.isEmpty)

            agent.newConversation()
            XCTAssertEqual(agent.mode, .agent)
            XCTAssertFalse(agent.autoForNewConversation)
            XCTAssertNil(agent.conversationID)
        }
    }

    @MainActor
    func testAutoBelongsToTheOpenConversation() async throws {
        try await withAutoDefaults {
            let (agent, store) = Self.makeAgent(open: "a")

            agent.choose(.auto)
            XCTAssertEqual(agent.mode, .auto)
            XCTAssertTrue(store.isAutoApproving("a"))
            XCTAssertEqual(AIChatPreferences.shared.interactionMode, .agent)

            // Another conversation is not in Auto; going back finds Auto still on.
            agent.openConversation("b")
            XCTAssertEqual(agent.mode, .agent)
            agent.openConversation("a")
            XCTAssertEqual(agent.mode, .auto)

            // A new conversation starts in Agent, the old one keeps Auto.
            agent.newConversation()
            XCTAssertNil(agent.conversationID)
            XCTAssertEqual(agent.mode, .agent)
            XCTAssertTrue(store.isAutoApproving("a"))
        }
    }

    @MainActor
    func testAskAndAgentTurnAutoOff() async throws {
        try await withAutoDefaults {
            let (agent, store) = Self.makeAgent(open: "a")
            agent.choose(.auto)

            agent.choose(.ask)
            XCTAssertEqual(agent.mode, .ask)
            XCTAssertEqual(AIChatPreferences.shared.interactionMode, .ask)
            XCTAssertFalse(store.isAutoApproving("a"))

            agent.choose(.auto)
            XCTAssertEqual(AIChatPreferences.shared.interactionMode, .agent)
            agent.choose(.agent)
            XCTAssertEqual(agent.mode, .agent)
            XCTAssertFalse(store.isAutoApproving("a"))
        }
    }

    func testShiftTabOrder() {
        XCTAssertEqual(WorkbenchAgentMode.agent.next, .auto)
        XCTAssertEqual(WorkbenchAgentMode.auto.next, .ask)
        XCTAssertEqual(WorkbenchAgentMode.ask.next, .agent)
    }

    @MainActor
    private static func makeAgent(open: String?) -> (WorkbenchAgentController, LLMStateObject) {
        let store = LLMStateObject(persistenceProvider: nil)
        store.conversations = .loaded(data: [conversation("a"), conversation("b")])
        let agent = WorkbenchAgentController()
        agent.attach(llmState: store, workbench: RemoteWorkbenchState())
        if let open { agent.openConversation(open) }
        return (agent, store)
    }

    /// Keeps the workbench's saved conversation and the app-wide Agent / Ask choice
    /// as they were before the test.
    @MainActor
    private func withAutoDefaults(_ body: () async throws -> Void) async throws {
        let defaults = UserDefaults.standard
        let keys = ["RemoteWorkbench.conversationID", "RemoteWorkbench.conversationIDs"]
        let saved = keys.map { defaults.object(forKey: $0) }
        let savedMode = AIChatPreferences.shared.interactionMode
        defer {
            for (key, value) in zip(keys, saved) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
            AIChatPreferences.shared.interactionMode = savedMode
        }
        defaults.removeObject(forKey: keys[0])
        defaults.set(["a", "b"], forKey: keys[1])
        AIChatPreferences.shared.interactionMode = .agent
        try await body()
    }
    #endif
}
