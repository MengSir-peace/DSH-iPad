//
//  LocalFileImport.swift
//  ExcalidrawZ
//
//  上传之前先把文件收到这台设备上的暂存目录:从别的 App 拖进来的、从「文件」App 选的。
//  重名时自动改成「名字 2」,不覆盖已有文件。新建文件夹的名字也在这里检查。
//

import Foundation
import UniformTypeIdentifiers

enum LocalFileImport {
    enum Failure: LocalizedError, Equatable {
        case unsupported
        case invalidName
        case exists(String)

        var errorDescription: String? {
            switch self {
                case .unsupported: return String(localizable: .workbenchImportUnsupported)
                case .invalidName: return String(localizable: .workbenchFolderNameInvalid)
                case .exists(let name): return String(localizable: .workbenchFolderExists(name))
            }
        }
    }

    // MARK: Drops

    /// The representation to copy: a folder or file content, never a link or one of
    /// the app's own rows, which are URLs.
    static func typeIdentifier(for provider: NSItemProvider) -> String? {
        provider.registeredTypeIdentifiers.first { identifier in
            guard !identifier.hasPrefix("com.meng.dshipad."), let type = UTType(identifier) else { return false }
            if type.conforms(to: .directory) { return true }
            return type.conforms(to: .data) && !type.conforms(to: .url)
        }
    }

    static func canImport(_ providers: [NSItemProvider]) -> Bool {
        providers.contains { typeIdentifier(for: $0) != nil }
    }

    /// The name a dropped item is saved under. `suggestedName` often lacks the
    /// extension ("IMG_0042"), so the received file's extension is added back.
    static func fileName(suggested: String?, received: URL, typeIdentifier: String) -> String {
        let receivedName = received.lastPathComponent
        guard let suggested = suggested.map(RemoteLocalFiles.sanitizedName), !suggested.isEmpty else { return receivedName }
        guard (suggested as NSString).pathExtension.isEmpty else { return suggested }
        let ext = received.pathExtension.isEmpty
            ? (UTType(typeIdentifier)?.preferredFilenameExtension ?? "")
            : received.pathExtension
        return ext.isEmpty ? suggested : "\(suggested).\(ext)"
    }

    /// Copies one dropped item into `directory` and returns where it landed.
    static func copy(_ provider: NSItemProvider, into directory: URL) async throws -> URL {
        guard let identifier = typeIdentifier(for: provider) else { throw Failure.unsupported }
        let suggested = provider.suggestedName
        do {
            return try await withCheckedThrowingContinuation { continuation in
                // The temporary copy is deleted when this handler returns, so copy it here.
                _ = provider.loadFileRepresentation(forTypeIdentifier: identifier) { url, error in
                    guard let url else {
                        continuation.resume(throwing: error ?? Failure.unsupported)
                        return
                    }
                    continuation.resume(with: Result {
                        try place(url, name: fileName(suggested: suggested, received: url, typeIdentifier: identifier), in: directory)
                    })
                }
            }
        } catch {
            // Some sources (folders from the Files app among them) only hand out the original.
            return try await withCheckedThrowingContinuation { continuation in
                _ = provider.loadInPlaceFileRepresentation(forTypeIdentifier: identifier) { url, _, inPlaceError in
                    guard let url else {
                        continuation.resume(throwing: inPlaceError ?? error)
                        return
                    }
                    continuation.resume(with: Result { try copy(url, into: directory) })
                }
            }
        }
    }

    // MARK: Picked files

    /// Copies a file or folder the user picked (security-scoped, maybe still in iCloud).
    static func copy(_ source: URL, into directory: URL) throws -> URL {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        var result: Result<URL, Error> = .failure(Failure.unsupported)
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &coordinationError) { readable in
            result = Result { try place(readable, name: RemoteLocalFiles.sanitizedName(source.lastPathComponent), in: directory) }
        }
        if let coordinationError { throw coordinationError }
        return try result.get()
    }

    // MARK: Folders

    /// A folder name the tree can show and a host can hold.
    static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") && !name.contains(":")
    }

    // MARK: Helpers

    private static func place(_ source: URL, name: String, in directory: URL) throws -> URL {
        let destination = RemoteLocalFiles.uniqueURL(for: name.isEmpty ? source.lastPathComponent : name, in: directory)
        try FileManager.default.copyItem(at: source, to: destination)
        return destination
    }
}
