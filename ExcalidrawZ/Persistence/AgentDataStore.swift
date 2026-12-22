//
//  AgentDataStore.swift
//  ExcalidrawZ
//
//  每个会话一个目录,现在只存远程接力 / 云端任务的记录(state/handoff.json);
//  以前 iPad 本机 Agent 的运行状态和工作区也在这里,留着直到对话被删:
//      Application Support/ExcalidrawZ/AgentData/<会话>/state/...
//  会话删除时一并删除;启动时回收已不存在会话的目录。不进 iCloud 备份。
//

import Foundation
import CryptoKit

actor AgentDataStore {
    static let shared = AgentDataStore()

    nonisolated let root: URL

    init(root: URL? = nil) {
        if let root {
            self.root = root
        } else {
            let appSupport = AppDirectories.applicationSupport
            self.root = appSupport.appendingPathComponent("ExcalidrawZ/AgentData", isDirectory: true)
        }
    }

    // MARK: - Layout

    /// Conversation ids are app-generated UUIDs; anything else is hashed so
    /// it can never name a path outside the root.
    nonisolated static func directoryName(for conversationID: String) -> String {
        let allowed = conversationID.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        if allowed, (1...64).contains(conversationID.count) {
            return conversationID
        }
        let digest = SHA256.hash(data: Data(conversationID.utf8))
        return "h-" + digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated func directory(for conversationID: String) -> URL {
        root.appendingPathComponent(Self.directoryName(for: conversationID), isDirectory: true)
    }

    nonisolated func stateDirectory(for conversationID: String) -> URL {
        directory(for: conversationID).appendingPathComponent("state", isDirectory: true)
    }

    /// Creates the root (excluded from backup) and the conversation's folders.
    func prepareDirectories(for conversationID: String) throws {
        let manager = FileManager.default
        if !manager.fileExists(atPath: root.path) {
            try manager.createDirectory(at: root, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var rootURL = root
            try? rootURL.setResourceValues(values)
        }
        try manager.createDirectory(at: stateDirectory(for: conversationID), withIntermediateDirectories: true)
    }

    // MARK: - Cleanup

    func remove(conversationIDs: [String]) {
        for id in conversationIDs {
            try? FileManager.default.removeItem(at: directory(for: id))
        }
    }

    /// Deletes folders whose conversation no longer exists.
    func removeOrphans(keeping conversationIDs: Set<String>) {
        let keep = Set(conversationIDs.map(Self.directoryName(for:)))
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return }
        for entry in entries where !keep.contains(entry.lastPathComponent) {
            try? FileManager.default.removeItem(at: entry)
        }
    }
}
