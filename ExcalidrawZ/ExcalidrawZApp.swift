//
//  ExcalidrawZApp.swift
//  ExcalidrawZ
//
//  Created by Dove Zachary on 2022/12/25.
//

import Foundation
import SwiftUI
import Logging

import SwiftyAlert
import ChocofordUI

@main
@MainActor
struct ExcalidrawZApp: App {
    @Environment(\.managedObjectContext) private var viewContext
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
        
    init() {
        // Configure logging level
#if DEBUG || TEMP_DIAGNOSTICS
        TemporaryDiagnosticsBootstrap.install()
#else
        LoggingSystem.bootstrap { label in
            var stdoutHandler = StreamLogHandler.standardOutput(label: label)
#if DEBUG
            stdoutHandler.logLevel = .debug
#else
            stdoutHandler.logLevel = .info
#endif
            return stdoutHandler
        }
#endif
        self._llmState = StateObject(wrappedValue: LLMStateObject(
            persistenceProvider: LLMPersistenceProvider()
        ))

        // AI chat attachment GC. Kicked off in the background after a
        // long delay so it doesn't fight with cold-start work, and so
        // any in-flight CloudKit hydrate of the messages table can land
        // first — otherwise we'd see freshly-synced rows as orphaned
        // (their attachments arrive with the row but the GC runs before
        // the row is locally visible) and delete legitimate files.
        Task.detached(priority: .background) {
            try? await Task.sleep(for: .seconds(15))
            await Self.runAttachmentGC()
        }

    }

    /// Walk every persisted message's `filesData` JSON, harvest the
    /// fileIDs that are still referenced, and ask the attachment repo
    /// to delete on-disk files that aren't in that set. Runs at most
    /// once per launch — anything written / deleted after this point
    /// is handled by the live insert / delete paths and doesn't need
    /// GC. Best-effort: failures inside log and swallow.
    private static func runAttachmentGC() async {
        do {
            let blobs = try await PersistenceController.shared.aiConversationRepository.fetchAllFilesDataBlobs()
            let referenced = blobs.flatMap { blob -> [PersistedFile] in
                (try? JSONDecoder().decode([PersistedFile].self, from: blob)) ?? []
            }
            let referencedIDs = Set(referenced.compactMap { record -> String? in
                guard record.kind == .local else { return nil }
                return record.fileID
            })
            await PersistenceController.shared.aiChatAttachmentRepository.garbageCollect(
                referencedFileIDs: referencedIDs
            )
            // Saved data of conversations deleted elsewhere (or before this cleanup existed).
            let conversationIDs = try await PersistenceController.shared.aiConversationRepository.fetchAllConversationIDs()
            await AgentDataStore.shared.removeOrphans(keeping: Set(conversationIDs))
        } catch {
            // Swallowed: GC is best-effort and a transient fetch failure
            // shouldn't be surfaced to the user.
        }
    }
    @StateObject private var appPrefernece = AppPreference()
    @StateObject private var llmState: LLMStateObject

    let logger = Logging.Logger(label: "ExcalidrawApp")

    var body: some Scene {
        WindowGroup {
            RootView()
                .preferredColorScheme(appPrefernece.appearance.colorScheme)
                .environment(\.managedObjectContext, PersistenceController.shared.container.viewContext)
                .environmentObject(appPrefernece)
                .environmentObject(llmState)
                .task {
                    await llmState.refreshConversations()
                }
        }
        // prevent window being open by urls.
        .handlesExternalEvents(matching: ["*"])
    }
}

fileprivate extension Scene {
    func defaultSizeIfAvailable(_ size: CGSize) -> some Scene {
        if #available(macOS 13.0, iOS 17.0, *) {
            return self.defaultSize(size)
        }
        else {
            return self
        }
    }
}
