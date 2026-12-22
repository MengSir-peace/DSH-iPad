//
//  CloudFolderEdits.swift
//  ExcalidrawZ
//
//  A person's own changes to the drive from the iPad: uploading files, renaming, deleting.
//  Each one is a new revision made straight from the latest one, with the bytes going to object
//  storage directly. Nothing needs the cloud to be running or the computer to be on: whichever side
//  holds the folder picks the revision up like any other.
//

#if os(iOS)
import CryptoKit
import Foundation

@MainActor
final class CloudFolderEdits: ObservableObject {
    static let shared = CloudFolderEdits()

    /// A file or folder of a synced folder, by its path relative to the folder ("" is the folder).
    struct Target: Equatable, Identifiable {
        var workspaceID: String
        var relative: String
        var name: String
        var isDirectory: Bool

        var id: String { workspaceID + "|" + relative }
        var parent: String { (relative as NSString).deletingLastPathComponent }
    }

    /// Where the file picker uploads to, while it's open.
    @Published var importInto: Target?
    @Published var renaming: Target?
    @Published var deleting: Target?
    /// What's being saved, by folder: "正在上传 2 个文件…".
    @Published private(set) var working: [String: String] = [:]
    /// Why the last change didn't go through, by folder.
    @Published var failure: (workspaceID: String, message: String)?

    private static let retries = 4

    // MARK: Changes

    func upload(_ urls: [URL], into folder: Target) {
        let label = urls.count == 1 ? urls[0].lastPathComponent : String(urls.count)
        run(folder.workspaceID, String(localizable: .syncedUploading(label))) {
            let files = try await Task.detached(priority: .userInitiated) { try Self.prepare(urls) }.value
            guard let client = CloudSettings.shared.client(forWorkspace: folder.workspaceID) else { throw CloudError.notConfigured }
            for file in files { try await client.upload(sha: file.sha, file: file.url) }
            try await Self.commit(folder.workspaceID) { existing in
                var next = existing
                for file in files {
                    let path = Self.freePath(Self.join(folder.relative, file.relative), in: next)
                    next[path] = ["type": "file", "sha": file.sha, "size": file.size, "exec": false]
                }
                return next
            }
            for file in files where file.isCopy { try? FileManager.default.removeItem(at: file.url) }
        }
    }

    func delete(_ target: Target) {
        run(target.workspaceID, String(localizable: .syncedSaving)) {
            try await Self.commit(target.workspaceID) { existing in
                existing.filter { path, _ in !Self.isInside(path, target.relative) }
            }
        }
    }

    func rename(_ target: Target, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        guard Self.isValidName(name) else {
            failure = (target.workspaceID, String(localizable: .syncedNameInvalid))
            return
        }
        guard name != target.name else { return }
        let destination = Self.join(target.parent, name)
        run(target.workspaceID, String(localizable: .syncedSaving)) {
            try await Self.commit(target.workspaceID) { existing in
                // Taken by something else; a change of case alone is the same item.
                if destination.lowercased() != target.relative.lowercased(), existing.keys.contains(where: { Self.isInside($0, destination) }) {
                    throw EditError.nameTaken(name)
                }
                var next: [String: Any] = [:]
                for (path, entry) in existing {
                    if Self.isInside(path, target.relative) {
                        next[destination + path.dropFirst(target.relative.count)] = entry
                    } else {
                        next[path] = entry
                    }
                }
                return next
            }
        }
    }

    /// How many files a folder holds, for the question before deleting it.
    func fileCount(_ target: Target) -> Int {
        guard let tree = CloudHub.shared.trees[target.workspaceID] else { return 0 }
        return tree.shas.keys.filter { Self.isInside($0, target.relative) }.count
    }

    private func run(_ workspaceID: String, _ label: String, _ work: @escaping () async throws -> Void) {
        guard working[workspaceID] == nil else { return }
        working[workspaceID] = label
        Task {
            do {
                try await work()
            } catch let error as EditError {
                failure = (workspaceID, error.message)
            } catch {
                failure = (workspaceID, (error as? CloudError)?.message ?? RemoteSSHSession.describe(error))
            }
            working[workspaceID] = nil
            await CloudHub.shared.refresh(workspaceID: workspaceID)
        }
    }

    // MARK: Revisions

    enum EditError: Error {
        case nameTaken(String)

        var message: String {
            switch self {
                case .nameTaken(let name): return String(localizable: .syncedNameTaken(name))
            }
        }
    }

    /// Applies the change to the latest file table and sends it as the next revision. Someone else
    /// may commit in between: then it starts again from theirs.
    private static func commit(_ workspaceID: String, change: ([String: Any]) throws -> [String: Any]) async throws {
        guard let client = CloudSettings.shared.client(forWorkspace: workspaceID) else { throw CloudError.notConfigured }
        for attempt in 1...retries {
            let (rev, files) = try await client.rawFiles(workspaceID: workspaceID)
            let next = try change(files)
            do {
                try await client.contribute(workspaceID: workspaceID, parentRev: rev, files: next)
                return
            } catch CloudError.refused(code: "revision/behind") where attempt < retries {
                continue
            }
        }
    }

    // MARK: Files

    private struct Prepared: Sendable {
        var url: URL
        var relative: String
        var sha: String
        var size: Int64
        /// A copy made because the picked file can't be read later; removed once uploaded.
        var isCopy: Bool
    }

    /// Every file under the picked items, hashed. Names starting with "." don't sync, so they're left out.
    nonisolated private static func prepare(_ urls: [URL]) throws -> [Prepared] {
        var prepared: [Prepared] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let name = url.lastPathComponent.precomposedStringWithCanonicalMapping
            guard !name.hasPrefix(".") else { continue }
            var isDirectory: ObjCBool = false
            FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            if isDirectory.boolValue {
                let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
                while let file = walker?.nextObject() as? URL {
                    guard (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
                    let inner = file.path.dropFirst(url.path.count).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    prepared.append(try hashed(file, relative: name + "/" + inner.precomposedStringWithCanonicalMapping))
                }
            } else {
                prepared.append(try hashed(url, relative: name))
            }
        }
        return prepared
    }

    /// Copied out first: a picked file is only readable while its access lasts, and the upload
    /// reads it again later.
    nonisolated private static func hashed(_ source: URL, relative: String) throws -> Prepared {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("WorkbenchUploads", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appendingPathComponent(UUID().uuidString)
        try FileManager.default.copyItem(at: source, to: copy)
        let handle = try FileHandle(forReadingFrom: copy)
        defer { try? handle.close() }
        var hasher = SHA256()
        var size: Int64 = 0
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
            size += Int64(chunk.count)
        }
        let sha = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return Prepared(url: copy, relative: relative, sha: sha, size: size, isCopy: true)
    }

    // MARK: Paths

    nonisolated static func join(_ parent: String, _ name: String) -> String {
        parent.isEmpty ? name : parent + "/" + name
    }

    /// The path itself, or something inside it when it's a folder.
    nonisolated static func isInside(_ path: String, _ target: String) -> Bool {
        target.isEmpty || path == target || path.hasPrefix(target + "/")
    }

    nonisolated static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("/") && !name.hasPrefix(".") && name != ".." && name.utf8.count <= 255
    }

    /// "报告.md", or "报告 2.md" when that's taken, as Finder does.
    nonisolated static func freePath(_ path: String, in files: [String: Any]) -> String {
        let taken = { (candidate: String) in files.keys.contains { isInside($0, candidate) } }
        guard taken(path) else { return path }
        let parent = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        let ext = (name as NSString).pathExtension
        let stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        var number = 2
        while true {
            let candidate = join(parent, ext.isEmpty ? "\(stem) \(number)" : "\(stem) \(number).\(ext)")
            if !taken(candidate) { return candidate }
            number += 1
        }
    }
}
#endif
