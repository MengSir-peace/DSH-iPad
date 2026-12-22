//
//  ChatStore.swift
//  ExcalidrawZ
//
//  工作台对话的存储:读出、新建、追加、删除。对话里的消息都来自别处(远程主机上的
//  Claude Code、云端的 dsh),这里不调模型、不跑工具。以前 iPad 本机 Agent 留下的对话
//  照样读得出来,只读。
//  类名沿用 LLMKit 时代的 `LLMStateObject`,视图都按它注入。
//

import Foundation
import SwiftUI
import ChocofordEssentials
import LLMCore
import Logging

// MARK: - Conversation 模型(原 LLMKit.LLMStateModels 的同名拷贝)

public enum ConversationPhase: String, Codable, Sendable {
    case idle
    case loading
}

public struct Conversation: Identifiable, Codable, Equatable, Sendable {
    public var id: String = UUID().uuidString

    public enum ConversationTpye: Codable, Equatable, Sendable {
        case regular
        case temporary
        /// A canvas region discussion, saved by builds that still have the canvas
        /// (they share this database). Decoded so it loads; never created here.
        case region
        case custom(_ label: String)

        public var rawValue: String {
            switch self {
                case .regular: "regular"
                case .temporary: "temporary"
                case .region: "region"
                case .custom(let label): label
            }
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(rawValue)
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)
            if value == "regular" || value == "normal" {
                self = .regular
            } else if value == "temporary" {
                self = .temporary
            } else if value == "region" {
                self = .region
            } else {
                self = .custom(value)
            }
        }
    }

    public var type: ConversationTpye
    public var agentConfig: AgentConfig
    public var title: String
    public var messages: [ChatMessage] = []
    public var phase: ConversationPhase = .idle

    public var createdAt: Date
    public var lastChatAt: Date

    public init(
        id: String = UUID().uuidString,
        type: ConversationTpye,
        agentConfig: AgentConfig = .chat,
        title: String,
        messages: [ChatMessage] = [],
        createdAt: Date = .now,
        lastChatAt: Date = .now
    ) {
        self.id = id
        self.type = type
        self.agentConfig = agentConfig
        self.title = title
        self.messages = messages
        self.createdAt = createdAt
        self.lastChatAt = lastChatAt
    }
}

// MARK: - LLMStateObject

@MainActor
public final class LLMStateObject: ObservableObject {
    let logger = Logger(label: "LLMStateObject")

    private var persistenceProvider: LLMPersistenceProvider?

    init(persistenceProvider: LLMPersistenceProvider?) {
        self.persistenceProvider = persistenceProvider
    }

    @Published public internal(set) var conversations: Loadable<[Conversation]> = .notRequested

    /// Conversations in the workbench's "Agent Auto": the remote turns grant every approval
    /// without asking. Kept in memory only, so a relaunch starts every conversation asking again.
    @Published public private(set) var autoApproveConversationIDs: Set<String> = []

    public func getConversation(by id: String) -> Conversation? {
        conversations.value?.first(where: { $0.id == id })
    }

    public func isAutoApproving(_ conversationID: String?) -> Bool {
        conversationID.map { autoApproveConversationIDs.contains($0) } ?? false
    }

    public func setAutoApprove(_ isOn: Bool, conversationID: String) {
        if isOn {
            autoApproveConversationIDs.insert(conversationID)
        } else {
            autoApproveConversationIDs.remove(conversationID)
        }
    }

    // MARK: 会话管理

    public func refreshConversations() async {
        guard let provider = persistenceProvider else {
            conversations = .loaded(data: [])
            return
        }
        conversations = .isLoading(last: conversations.value)
        do {
            let restored = try await provider.restoreConversations()
            conversations = .loaded(data: restored)
        } catch {
            logger.error("Failed to restore conversations: \(error)")
            conversations = .loaded(data: [])
        }
    }

    /// Deletes a conversation for good: its rows, attachments and saved data.
    public func deleteConversation(_ conversationID: String) async throws {
        conversations.transform { $0.removeAll { $0.id == conversationID } }
        autoApproveConversationIDs.remove(conversationID)
        try await persistenceProvider?.deleteConversation(conversationID)
    }

    /// Adds messages that were produced elsewhere (Claude Code on a remote machine, dsh in
    /// the cloud) to a conversation: shown at once and persisted.
    public func appendExternalMessages(_ contents: [ChatMessageContent], to conversationID: String) async {
        if conversations.value == nil { await refreshConversations() }
        guard let index = conversations.value?.firstIndex(where: { $0.id == conversationID }) else { return }
        conversations.transform {
            $0[index].messages.append(contentsOf: contents.map { .content($0) })
            $0[index].lastChatAt = .now
        }
        for content in contents {
            try? await persistenceProvider?.insertMessage(content, conversationID: conversationID)
        }
    }

    /// Puts a conversation's rows back as given, dropping the rest: a remote session that was
    /// split shows its main line again. Its rows reuse ids with other turns now, so the old ones
    /// are removed before the new ones go in.
    public func replaceExternalMessages(_ messages: [ChatMessage], in conversationID: String) async {
        guard let index = conversations.value?.firstIndex(where: { $0.id == conversationID }),
              var conversation = conversations.value?[index] else { return }
        var cleared = conversation
        cleared.messages = []
        try? await persistenceProvider?.replaceConversation(cleared)
        conversation.messages = messages
        conversation.lastChatAt = .now
        try? await persistenceProvider?.replaceConversation(conversation)
        conversations.transform { list in
            if let current = list.firstIndex(where: { $0.id == conversationID }) { list[current] = conversation }
        }
    }

    /// Makes an empty conversation for a remote session's messages to go into.
    public func insertConversation(_ conversation: Conversation) async throws {
        if conversations.value == nil { await refreshConversations() }
        guard getConversation(by: conversation.id) == nil else { return }
        try await persistenceProvider?.replaceConversation(conversation)
        if conversations.value == nil { conversations = .loaded(data: []) }
        conversations.transform { $0.append(conversation) }
    }
}
