//
//  AppDirectories.swift
//  ExcalidrawZ
//
//  Where the App keeps its own files. On the iPad and iPhone these are the container's. The Mac
//  App runs without a sandbox, where Application Support, Caches and Documents are the person's
//  own and shared with every other app: there each gets a folder of the App's, by bundle id.
//

import Foundation

enum AppDirectories {
    static let applicationSupport = own(.applicationSupportDirectory)
    static let caches = own(.cachesDirectory)

    /// What the workbench shows as this device's own files. On the Mac that's a folder of the
    /// App's, never the person's whole Documents folder.
    static let documents: URL = {
        #if targetEnvironment(macCatalyst)
        let url = applicationSupport.appendingPathComponent("Documents", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
        #else
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        #endif
    }()

    private static func own(_ directory: FileManager.SearchPathDirectory) -> URL {
        let base = FileManager.default.urls(for: directory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        #if targetEnvironment(macCatalyst)
        let url = base.appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.meng.ExcalidrawZ", isDirectory: true)
        #else
        let url = base
        #endif
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
