//
//  AIChatAttachmentRepository.swift
//  ExcalidrawZ
//
//  Domain-specific façade for AI chat attachments. Owns:
//
//  - The boundary translation between LLMCore's `ChatMessageContent.File`
//    (a value type with two cases — http URL or base64 data URI) and
//    our `PersistedFile` (the JSON-serializable record stored in the
//    `AIConversationMessage.filesData` column).
//  - The path-namespacing convention: every attachment lives under
//    `AIChatAttachments/<conversationID>/<UUID>.<ext>` so deleting a
//    conversation reduces to deleting one subdirectory and GC can
//    cross-reference per conversation cheaply.
//  - File lifecycle: cleanup on conversation delete, periodic GC for
//    attachments orphaned by stream errors / partial deletes.
//
//  The files live under `<Application Support>/FileStorage/AIChatAttachments`,
//  where they have always been kept. UI / `LLMPersistenceProvider` should
//  only ever talk to this repo for attachment paths, since the namespace
//  conventions and JSON shape are this repo's responsibility.
//

import Foundation
import LLMCore
import Logging

// MARK: - Persisted shape

/// What gets JSON-encoded into `AIConversationMessage.filesData`.
///
/// Two kinds:
/// - `.remote` — file already lives on a content-addressable URL we
///   don't manage (typically an upload-provider URL produced by LLMKit's
///   automatic upload). We just remember the URL.
/// - `.local` — bytes we wrote to disk. `fileID` reconstructs the
///   relative path; we never persist absolute paths because the
///   container path differs per device and per install.
///
/// `mimeType` is informational only — useful when we need to rebuild a
/// `data:<mime>;base64,...` URI later (e.g. for re-upload).
struct PersistedFile: Codable, Sendable, Equatable {
    enum Kind: String, Codable, Sendable {
        case remote
        case local
    }

    var kind: Kind
    /// For `.remote`: the http(s) URL string. For `.local`: nil.
    var url: String?
    /// For `.local`: the storage `fileID` we used (`<conversationID>/<UUID>`).
    /// Combined with `ext` it reconstructs the relative path under the
    /// `AIChatAttachments` namespace. For `.remote`: nil.
    var fileID: String?
    /// For `.local`: file extension (no dot). For `.remote`: nil. Pulled
    /// out of `fileID` to avoid string-splitting at every resolve.
    var ext: String?
    /// MIME type if known. Always optional, used when reconstructing
    /// data URIs for outbound provider requests.
    var mimeType: String?
}

// MARK: - Repository

actor AIChatAttachmentRepository {
    private let logger = Logger(label: "AIChatAttachmentRepository")

    /// `<Application Support>/FileStorage/AIChatAttachments`.
    private static var root: URL {
        AppDirectories.applicationSupport
            .appendingPathComponent("FileStorage", isDirectory: true)
            .appendingPathComponent("AIChatAttachments", isDirectory: true)
    }

    private static func fileURL(fileID: String, ext: String) -> URL {
        root.appendingPathComponent("\(fileID).\(ext)")
    }

    // MARK: - Save

    /// Translate one `ChatMessageContent.File` into a persisted record,
    /// writing bytes to disk if necessary.
    ///
    /// - Parameters:
    ///   - file: The LLMCore-side file value to persist.
    ///   - conversationID: The conversation this attachment belongs to.
    ///     Used as a namespace under `AIChatAttachments/` so the whole
    ///     subdirectory can be wiped when the conversation is deleted.
    /// - Returns: A `PersistedFile` ready to be JSON-encoded into
    ///   `AIConversationMessage.filesData`.
    func persist(
        _ file: ChatMessageContent.File,
        conversationID: String
    ) async throws -> PersistedFile {
        switch file {
            case .image(let url):
                if url.isFileURL {
                    return try await persistLocalFileURL(url, conversationID: conversationID)
                } else {
                    // http(s) — already remote, nothing to write.
                    return PersistedFile(
                        kind: .remote,
                        url: url.absoluteString,
                        fileID: nil,
                        ext: nil,
                        mimeType: nil
                    )
                }

            case .base64EncodedImage(let dataURI):
                return try await persistDataURI(dataURI, conversationID: conversationID)
        }
    }

    private func persistLocalFileURL(
        _ source: URL,
        conversationID: String
    ) async throws -> PersistedFile {
        let originalData = try Data(contentsOf: source)
        // Ext from source is already correct; fall back to "dat" for
        // path-less or extension-less file URLs (rare but possible for
        // temp files).
        let originalExt = source.pathExtension.isEmpty ? "dat" : source.pathExtension.lowercased()
        let originalMIME = Self.mimeType(for: originalExt)
        let optimized = AIImagePayloadOptimizer.optimize(data: originalData, mimeType: originalMIME)
        let data = optimized?.data ?? originalData
        let mime = optimized?.mimeType ?? originalMIME
        let ext = optimized.map { Self.fileExtension(for: $0.mimeType) } ?? originalExt
        return try await writeLocal(
            data: data,
            ext: ext,
            mimeType: mime,
            conversationID: conversationID
        )
    }

    private func persistDataURI(
        _ dataURI: String,
        conversationID: String
    ) async throws -> PersistedFile {
        guard let parsed = parseDataURI(dataURI) else {
            throw AttachmentError.invalidDataURI
        }
        let optimized = AIImagePayloadOptimizer.optimize(data: parsed.data, mimeType: parsed.mimeType)
        let data = optimized?.data ?? parsed.data
        let mimeType = optimized?.mimeType ?? parsed.mimeType
        let ext = Self.fileExtension(for: mimeType)
        return try await writeLocal(
            data: data,
            ext: ext,
            mimeType: mimeType,
            conversationID: conversationID
        )
    }

    /// The single funnel for writing attachment bytes to managed
    /// storage. Centralized so the fileID format and content-type
    /// choice can't drift across the two save paths.
    private func writeLocal(
        data: Data,
        ext: String,
        mimeType: String?,
        conversationID: String
    ) async throws -> PersistedFile {
        let attachmentUUID = UUID().uuidString
        let fileID = "\(conversationID)/\(attachmentUUID)"
        let url = Self.fileURL(fileID: fileID, ext: ext)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        return PersistedFile(
            kind: .local,
            url: nil,
            fileID: fileID,
            ext: ext,
            mimeType: mimeType
        )
    }

    // MARK: - Resolve

    /// Reverse of `persist`: rebuild an LLMCore `File` value from a
    /// stored record.
    ///
    /// Returns nil only when the record is malformed (missing fields
    /// for its kind, invalid URL string, etc.) or the local attachment
    /// bytes are unavailable. Local attachments are restored as data URLs
    /// rather than file URLs because LLMKit may immediately re-inline active
    /// context images before a provider request; handing it a missing local
    /// URL turns a stale attachment into a hard send failure.
    func resolve(_ persisted: PersistedFile) async -> ChatMessageContent.File? {
        switch persisted.kind {
            case .remote:
                guard let raw = persisted.url, let url = URL(string: raw) else {
                    logger.warning("Skipping malformed remote file record: \(String(describing: persisted))")
                    return nil
                }
                return .image(url)

            case .local:
                guard let fileID = persisted.fileID, let ext = persisted.ext else {
                    logger.warning("Skipping malformed local file record: \(String(describing: persisted))")
                    return nil
                }
                do {
                    let data = try Data(contentsOf: Self.fileURL(fileID: fileID, ext: ext))
                    let mimeType = persisted.mimeType ?? Self.mimeType(for: ext)
                    let dataURI = "data:\(mimeType);base64,\(data.base64EncodedString())"
                    return .base64EncodedImage(dataURI)
                } catch {
                    logger.debug("Skipping unavailable local attachment bytes: \(error.localizedDescription)")
                    return nil
                }
        }
    }

    // MARK: - Delete

    /// Drop every `.local` attachment for a conversation. Best-effort:
    /// individual delete failures are logged and skipped so a single
    /// dangling file can't block deleting the rest.
    ///
    /// `referencedFiles` is the union of `PersistedFile` records found
    /// across every message of the conversation — caller decodes them
    /// from `filesData` JSON. We don't query Core Data here so the
    /// repo doesn't reach across domain boundaries.
    func deleteAll(referencedFiles: [PersistedFile]) async {
        for file in referencedFiles where file.kind == .local {
            guard let fileID = file.fileID, let ext = file.ext else { continue }
            let url = Self.fileURL(fileID: fileID, ext: ext)
            guard FileManager.default.fileExists(at: url) else { continue }
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                logger.warning("Failed to delete attachment \(fileID).\(ext): \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Garbage collection

    /// Sweep the AIChatAttachments root and delete any file not in the
    /// caller-supplied "still referenced" set. Run once on app launch
    /// (debounced) — catches leaks from crashed inserts, partial
    /// deletes, or schema drift across versions.
    ///
    /// `referencedFileIDs` is the set of `<conversationID>/<UUID>`
    /// fileIDs harvested from every message's persisted records. Files
    /// on disk are mapped back to fileIDs by stripping the directory
    /// prefix and the extension. Anything not in the set is junk.
    func garbageCollect(referencedFileIDs: Set<String>) async {
        let attachmentsRoot = Self.root
        guard FileManager.default.fileExists(at: attachmentsRoot) else {
            // Directory hasn't been created yet — nothing to GC.
            return
        }

        // Two-level enumeration: <conversationID>/<UUID>.<ext>. We walk
        // each conversation subdir and consider each leaf file. Empty
        // conversation dirs (whose every file got deleted) are removed too.
        guard let convoIter = try? FileManager.default.contentsOfDirectory(
            at: attachmentsRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        for conversationDir in convoIter {
            let conversationID = conversationDir.lastPathComponent
            guard let isDir = (try? conversationDir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory),
                  isDir else { continue }

            let fileIter = (try? FileManager.default.contentsOfDirectory(
                at: conversationDir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )) ?? []

            for fileURL in fileIter {
                let attachmentUUID = fileURL.deletingPathExtension().lastPathComponent
                let fileID = "\(conversationID)/\(attachmentUUID)"
                if referencedFileIDs.contains(fileID) { continue }

                do {
                    try FileManager.default.removeItem(at: fileURL)
                    logger.info("GC: removed orphan attachment \(fileID).\(fileURL.pathExtension)")
                } catch {
                    logger.warning("GC: failed to remove \(fileURL.lastPathComponent): \(error.localizedDescription)")
                }
            }

            // Drop empty conversation subdir to keep the root tidy.
            if let remaining = try? FileManager.default.contentsOfDirectory(atPath: conversationDir.filePath),
               remaining.isEmpty {
                try? FileManager.default.removeItem(at: conversationDir)
            }
        }
    }

    // MARK: - Helpers

    enum AttachmentError: LocalizedError {
        case invalidDataURI

        var errorDescription: String? { "Invalid data URI for AI chat attachment" }
    }

    static func fileExtension(for mimeType: String) -> String {
        switch mimeType {
            case "image/png": return "png"
            case "image/jpeg", "image/jpg": return "jpg"
            case "image/gif": return "gif"
            case "image/svg+xml": return "svg"
            case "application/pdf": return "pdf"
            case "image/webp": return "webp"
            default: return "dat"
        }
    }

    static func mimeType(for fileExtension: String) -> String {
        switch fileExtension.lowercased() {
            case "png": return "image/png"
            case "jpg", "jpeg": return "image/jpeg"
            case "gif": return "image/gif"
            case "svg": return "image/svg+xml"
            case "pdf": return "application/pdf"
            case "webp": return "image/webp"
            default: return "application/octet-stream"
        }
    }

    private func parseDataURI(_ raw: String) -> (mimeType: String, data: Data)? {
        guard raw.hasPrefix("data:") else { return nil }
        let parts = raw.dropFirst(5).split(separator: ",", maxSplits: 1)
        guard parts.count == 2 else { return nil }
        let header = String(parts[0])
        let base64 = String(parts[1])
        let mime = header.split(separator: ";").first.map(String.init) ?? "application/octet-stream"
        guard let data = Data(base64Encoded: base64) else { return nil }
        return (mime, data)
    }
}
