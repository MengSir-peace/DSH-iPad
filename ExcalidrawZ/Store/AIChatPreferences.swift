//
//  AIChatPreferences.swift
//  ExcalidrawZ
//
//  The workbench Agent's Ask / Agent choice, app-wide and kept across launches.
//  It decides how a remote turn's approvals go (see `HandoffStore.permission`);
//  Agent Auto is per conversation and lives on the conversation store.
//

import Foundation

enum AIChatInteractionMode: String, Codable, Sendable {
    case ask
    case agent
}

@MainActor
final class AIChatPreferences: ObservableObject {
    static let shared = AIChatPreferences()

    /// Ask reads only: nothing on the remote machine is changed.
    @Published var interactionMode: AIChatInteractionMode {
        didSet { UserDefaults.standard.set(interactionMode.rawValue, forKey: Self.interactionModeKey) }
    }

    private static let interactionModeKey = "AIChat.interactionMode"

    private init() {
        let raw = UserDefaults.standard.string(forKey: Self.interactionModeKey)
        self.interactionMode = raw.flatMap(AIChatInteractionMode.init(rawValue:)) ?? .agent
    }
}
