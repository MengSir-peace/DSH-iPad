//
//  PersistenceController.swift
//  ExcalidrawZ
//
//  Created by Dove Zachary on 2023/1/6.
//

import Foundation
@preconcurrency import CoreData
import Logging

class PersistenceController {
    static let shared = PersistenceController()

    let container: NSPersistentContainer

    let logger = Logger(label: "PersistenceController")

    // Repositories use short-lived contexts created per operation.
    lazy var aiConversationRepository = AIConversationRepository()
    lazy var aiChatAttachmentRepository = AIChatAttachmentRepository()

    /// The model keeps the canvas entities, and the store keeps the same files and
    /// configurations, because other builds with this bundle id share the database.
    init(inMemory: Bool = false) {
        container = NSPersistentContainer(name: "Model")

        let storeDir = AppDirectories.applicationSupport.appendingPathComponent("ExcalidrawZ", conformingTo: .directory)
        
        if !FileManager.default.fileExists(at: storeDir) {
            try? FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: false)
        }
        
        let cloudStoreDescription: NSPersistentStoreDescription = if inMemory {
            NSPersistentStoreDescription(url: URL(fileURLWithPath: "/dev/null"))
        } else {
            // Historical reason
            NSPersistentStoreDescription(
                url: container.persistentStoreDescriptions.first?.url ??
                storeDir.appendingPathComponent("Model.sqlite")
            )
        }
        cloudStoreDescription.type = NSSQLiteStoreType
        cloudStoreDescription.configuration = "Cloud"

        cloudStoreDescription.setOption(true as NSNumber, forKey: NSPersistentStoreRemoteChangeNotificationPostOptionKey)
        cloudStoreDescription.setOption(true as NSNumber, forKey: NSPersistentHistoryTrackingKey)
        
        let localStoreLocation = storeDir.appendingPathComponent("ExcalidrawZLocal.sqlite")
        let localStoreDescription: NSPersistentStoreDescription = if inMemory {
            NSPersistentStoreDescription(url: URL(fileURLWithPath: "/dev/null"))
        } else {
            NSPersistentStoreDescription(url: localStoreLocation)
        }
        localStoreDescription.type = NSSQLiteStoreType
        localStoreDescription.configuration = "Local"
        localStoreDescription.setOption(true as NSNumber, forKey: NSPersistentStoreRemoteChangeNotificationPostOptionKey)
        localStoreDescription.setOption(true as NSNumber, forKey: NSPersistentHistoryTrackingKey)

        container.persistentStoreDescriptions = [
            cloudStoreDescription,
            localStoreDescription
        ]
        container.viewContext.automaticallyMergesChangesFromParent = true
        /// Core Data 预设了四种合并冲突策略，分别为：
        /// * NSMergeByPropertyStoreTrumpMergePolicy
        /// 逐属性比较，如果持久化数据和内存数据都改变且冲突，持久化数据胜出
        /// * NSMergeByPropertyObjectTrumpMergePolicy
        /// 逐属性比较，如果持久化数据和内存数据都改变且冲突，内存数据胜出
        /// * NSOverwriteMergePolicy
        /// 内存数据永远胜出
        /// * NSRollbackMergePolicy
        /// 持久化数据永远胜出
        container.viewContext.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        do {
            try container.viewContext.setQueryGenerationFrom(.current)
        } catch {
             fatalError("Failed to pin viewContext to the current generation:\(error)")
        }

        let persistentStoreLogger = Logger(label: "PersistenceController")
        container.loadPersistentStores { description, error in
            if let error = error {
                persistentStoreLogger.critical("Failed to load persistent store \(description.url?.absoluteString ?? "unknown"): \(error)")
                fatalError("Error: \(error.localizedDescription)")
            }
        }
    }
    
    func newTaskContext() -> NSManagedObjectContext {
        let ctx = container.newBackgroundContext()
        ctx.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        ctx.automaticallyMergesChangesFromParent = true
        return ctx
    }
}

extension PersistenceController {
    func save() {
        let context = container.viewContext

        if context.hasChanges {
            do {
                try context.save()
            } catch {
                logger.error("Failed to save view context: \(error)")
            }
        }
    }
}
