//
//  ExcalidrawAgentConfig.swift
//  ExcalidrawZ
//
//  The `AgentConfig` saved with every conversation, so creating one and restoring
//  one from Core Data can't drift. Conversations don't run here any more (their turns
//  run on a remote machine or in the cloud); a saved tool roster is only read back.
//

import Foundation
import LLMCore

enum ExcalidrawAgentConfig {
    /// Domain agent identifier stored with every conversation. Kept as is:
    /// conversations saved earlier (and by other builds sharing the database) carry it.
    static let agentID = "excalidraw-canvas"

    static func defaultConfig() -> AgentConfig {
        defaultConfig(tools: nil)
    }

    static func defaultConfig(tools: [String]?) -> AgentConfig {
        .withTools(tools ?? [], maxThoughts: 30, agentID: agentID)
    }

    static func encodeToolNames(_ tools: [String]) -> Data? {
        try? JSONEncoder().encode(tools)
    }

    static func decodeToolNames(_ data: Data?) -> [String]? {
        guard let data, !data.isEmpty else { return nil }
        return try? JSONDecoder().decode([String].self, from: data)
    }
}
