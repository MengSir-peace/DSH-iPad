import XCTest
import LLMCore
@testable import ExcalidrawZ

final class WorkbenchConversationDeletionTests: XCTestCase {
    private static func conversation(_ id: String) -> Conversation {
        let question = ChatMessageContent(id: "\(id)-q", role: .user, content: "question \(id)")
        return Conversation(id: id, type: .regular, title: "New conversation", messages: [.content(question)])
    }

    @MainActor
    func testDeleteRemovesOnlyThatConversation() async throws {
        let store = LLMStateObject(persistenceProvider: nil)
        store.conversations = .loaded(data: [Self.conversation("a"), Self.conversation("b")])

        try await store.deleteConversation("a")

        XCTAssertNil(store.getConversation(by: "a"))
        XCTAssertNotNil(store.getConversation(by: "b"))
    }

    #if os(iOS)
    @MainActor
    func testDeletingTheOpenConversationEmptiesThePane() async throws {
        try await withWorkbenchDefaults(open: "open", history: ["open", "old"]) {
            let store = LLMStateObject(persistenceProvider: nil)
            store.conversations = .loaded(data: [Self.conversation("open"), Self.conversation("old")])
            let agent = WorkbenchAgentController()
            agent.attach(llmState: store, workbench: RemoteWorkbenchState())
            agent.openConversation("open")

            agent.deleteConversation("open")

            XCTAssertNil(agent.conversationID)
            XCTAssertEqual(agent.historyIDs, ["old"])
            XCTAssertNil(UserDefaults.standard.string(forKey: "RemoteWorkbench.conversationID"))
            XCTAssertEqual(UserDefaults.standard.stringArray(forKey: "RemoteWorkbench.conversationIDs"), ["old"])
            try await waitUntil { store.getConversation(by: "open") == nil }
            XCTAssertEqual(agent.history(in: store).map(\.id), ["old"])
        }
    }

    /// Runs `body` with the workbench's saved conversation keys set, then puts the real ones back.
    @MainActor
    private func withWorkbenchDefaults(
        open: String,
        history: [String],
        _ body: () async throws -> Void
    ) async throws {
        let defaults = UserDefaults.standard
        let keys = ["RemoteWorkbench.conversationID", "RemoteWorkbench.conversationIDs"]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, saved) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        defaults.set(open, forKey: keys[0])
        defaults.set(history, forKey: keys[1])
        try await body()
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<100 where !condition() {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(condition())
    }
    #endif
}
