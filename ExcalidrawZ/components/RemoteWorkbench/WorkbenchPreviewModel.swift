//
//  WorkbenchPreviewModel.swift
//  ExcalidrawZ
//
//  标签页里的文件预览:按扩展名判断类型,只读需要的那一段
//  (文本读开头、日志读末尾、压缩包只读目录、音视频边播边取),
//  大文件和二进制文件改为「下载到 iPad」。
//

import SwiftUI
import PDFKit
import UIKit
import Highlightr

enum WorkbenchFileKind: Equatable {
    case code(language: String?)
    case markdown
    case image
    case pdf
    case log
    case office
    case binary
    /// Drawn by the web engine (scripts off, network blocked), with a source toggle.
    case svg
    case html
    /// CSV / TSV, shown as a grid with a source toggle.
    case table(delimiter: Character)
    /// Audio or video AVFoundation can play; remote files are streamed in ranges.
    case media(isVideo: Bool)
    /// Only the table of contents is read.
    case archive(WorkbenchArchiveFormat)

    static let textReadLimit = 512 * 1024

    /// A NUL in the first 8 KB, or bytes that aren't UTF-8 at all.
    static func isLikelyBinary(_ data: Data) -> Bool {
        let head = data.prefix(8_192)
        return head.contains(0) || String(data: head, encoding: .utf8) == nil && String(data: data, encoding: .utf8) == nil
    }
    /// Highlighting runs off the main thread after the plain text is already shown,
    /// so it can cover everything that is read.
    static let highlightLimit = 512 * 1024
    static let logTailBytes = 64 * 1024
    static let imageLimit: Int64 = 25 * 1024 * 1024
    static let pdfLimit: Int64 = 40 * 1024 * 1024
    static let officeLimit: Int64 = 80 * 1024 * 1024
    static let webLimit: Int64 = 8 * 1024 * 1024
    static let tableMaxRows = 10_000

    private static let plainText: Set<String> = ["txt", "csv", "tsv", "lock", "gitignore", "dockerignore", "editorconfig", ""]
    private static let audio: Set<String> = ["mp3", "m4a", "aac", "wav", "aiff", "aif", "caf", "flac"]
    private static let video: Set<String> = ["mp4", "m4v", "mov"]

    static func detect(name: String) -> WorkbenchFileKind {
        let lower = name.lowercased()
        if lower.hasSuffix(".tar.gz") || lower.hasSuffix(".tgz") { return .archive(.tarGz) }
        if let named = WorkbenchLanguage.byFileName[lower] { return .code(language: named == "plaintext" ? nil : named) }
        let ext = (lower as NSString).pathExtension
        if audio.contains(ext) { return .media(isVideo: false) }
        if video.contains(ext) { return .media(isVideo: true) }
        switch ext {
            case "md", "markdown", "mdown": return .markdown
            case "png", "jpg", "jpeg", "gif", "heic", "heif", "webp", "bmp", "tif", "tiff": return .image
            case "svg": return .svg
            case "html", "htm", "xhtml": return .html
            case "csv": return .table(delimiter: ",")
            case "tsv": return .table(delimiter: "\t")
            case "pdf": return .pdf
            case "log", "out": return .log
            case "zip", "jar", "war", "aar", "apk", "ipa": return .archive(.zip)
            case "tar": return .archive(.tar)
            case "doc", "docx", "xls", "xlsx", "ppt", "pptx", "key", "pages", "numbers", "rtf": return .office
            case "gz", "bz2", "xz", "7z", "rar", "zst", "dmg", "iso", "img", "bin",
                    "deb", "rpm", "exe", "dll", "so", "dylib", "o", "a", "class",
                    "mkv", "avi", "webm", "wmv", "flv", "ogg", "opus", "wma", "sqlite", "db":
                return .binary
            default:
                break
        }
        if lower.contains(".log.") { return .log }
        if let language = WorkbenchLanguage.byExtension[ext] { return .code(language: language == "plaintext" ? nil : language) }
        if plainText.contains(ext) { return .code(language: nil) }
        // Unknown: try it as text, the loader falls back to download for binary data.
        return .code(language: nil)
    }

    var badgeIsPreviewable: Bool {
        switch self {
            case .office, .binary: return false
            default: return true
        }
    }
}

/// A file read in ranges, wherever it lives (a remote host over SFTP, or the iPad).
struct WorkbenchByteSource: Sendable {
    let size: Int64
    let read: @Sendable (_ offset: Int64, _ length: Int) async throws -> Data
}

struct WorkbenchMediaItem {
    let name: String
    let isVideo: Bool
    /// Set for iPad files, which AVFoundation opens directly.
    let localURL: URL?
    let source: WorkbenchByteSource
}

struct WorkbenchWebDocument {
    let data: Data
    let text: String
    let isSVG: Bool
}

/// Loads one tab's content from the remote machine or the iPad.
@MainActor
final class WorkbenchPreviewModel: ObservableObject {
    enum Content {
        case loading
        case text(String, truncated: Bool, language: String?)
        case markdown(String)
        case image(UIImage)
        case pdf(PDFDocument)
        case log(String, fileSize: Int64)
        case download(reason: String)
        /// Office and iWork documents, shown by the system previewer from a local copy.
        case quickLook(URL)
        case web(WorkbenchWebDocument)
        case table(WorkbenchTable, text: String, truncated: Bool)
        case media(WorkbenchMediaItem)
        case archive(WorkbenchArchiveListing, format: WorkbenchArchiveFormat)
        case failed(String)
    }

    @Published private(set) var content: Content = .loading
    @Published var followsLog = true

    let tab: WorkbenchTab
    let kind: WorkbenchFileKind
    private var followTask: Task<Void, Never>?
    private var lastLogSize: Int64 = -1

    init(tab: WorkbenchTab) {
        self.tab = tab
        self.kind = WorkbenchFileKind.detect(name: tab.title)
    }

    func load() async {
        guard let node = tab.node else { return }
        // A reload after the file changed keeps the old content up until the new one is read.
        switch content {
            case .loading, .failed, .download: content = .loading
            default: break
        }
        do {
            let size = try await currentSize(of: node)
            switch kind {
                case .markdown:
                    let data = try await read(node, offset: 0, length: WorkbenchFileKind.textReadLimit)
                    content = .markdown(String(decoding: data, as: UTF8.self))
                case .image:
                    guard size <= WorkbenchFileKind.imageLimit else { return tooLarge(size) }
                    let data = try await read(node, offset: 0, length: Int(size))
                    if let image = UIImage(data: data) {
                        content = .image(image)
                    } else {
                        content = .download(reason: String(localizable: .workbenchPreviewUnsupportedImage))
                    }
                case .pdf:
                    guard size <= WorkbenchFileKind.pdfLimit else { return tooLarge(size) }
                    let data = try await read(node, offset: 0, length: Int(size))
                    if let document = PDFDocument(data: data) {
                        content = .pdf(document)
                    } else {
                        content = .failed(String(localizable: .workbenchPreviewBrokenPDF))
                    }
                case .log:
                    try await loadLogTail(node, size: size)
                    startFollowingIfNeeded()
                case .office:
                    guard size <= WorkbenchFileKind.officeLimit else { return tooLarge(size) }
                    // A deck made with python-pptx previews from a repaired copy (see WorkbenchPptxRepair).
                    let copy = try await localCopy(of: node, size: size)
                    content = .quickLook(await Task.detached(priority: .userInitiated) { WorkbenchPptxRepair.previewURL(for: copy) }.value)
                case .binary:
                    content = .download(reason: String(localizable: .workbenchPreviewBinaryHint))
                case .svg, .html:
                    guard size <= WorkbenchFileKind.webLimit else { return tooLarge(size) }
                    let data = try await read(node, offset: 0, length: Int(size))
                    content = .web(WorkbenchWebDocument(
                        data: data,
                        text: String(decoding: data, as: UTF8.self),
                        isSVG: kind == .svg
                    ))
                case .table(let delimiter):
                    let data = try await read(node, offset: 0, length: WorkbenchFileKind.textReadLimit)
                    if WorkbenchFileKind.isLikelyBinary(data) {
                        content = .download(reason: String(localizable: .workbenchPreviewBinaryHint))
                    } else {
                        let text = String(decoding: data, as: UTF8.self)
                        let table = await Task.detached(priority: .userInitiated) {
                            WorkbenchTable.parse(text, delimiter: delimiter, maxRows: WorkbenchFileKind.tableMaxRows)
                        }.value
                        content = .table(table, text: text, truncated: size > Int64(WorkbenchFileKind.textReadLimit) || table.isCut)
                    }
                case .media(let isVideo):
                    var localURL: URL?
                    if case .localFile = tab { localURL = URL(fileURLWithPath: node.path) }
                    content = .media(WorkbenchMediaItem(
                        name: node.name,
                        isVideo: isVideo,
                        localURL: localURL,
                        source: byteSource(of: node, size: size)
                    ))
                case .archive(let format):
                    let listing = try await WorkbenchArchiveReader.list(format, source: byteSource(of: node, size: size))
                    content = .archive(listing, format: format)
                case .code(let language):
                    let data = try await read(node, offset: 0, length: WorkbenchFileKind.textReadLimit)
                    if WorkbenchFileKind.isLikelyBinary(data) {
                        content = .download(reason: String(localizable: .workbenchPreviewBinaryHint))
                    } else {
                        content = .text(
                            String(decoding: data, as: UTF8.self),
                            truncated: size > Int64(WorkbenchFileKind.textReadLimit),
                            language: language ?? WorkbenchLanguage.sniff(head: data)
                        )
                    }
            }
        } catch {
            content = .failed(RemoteSSHSession.describe(error))
        }
    }

    func setFollowing(_ follows: Bool) {
        followsLog = follows
        if follows {
            startFollowingIfNeeded()
        } else {
            followTask?.cancel()
            followTask = nil
        }
    }

    private func tooLarge(_ size: Int64) {
        content = .download(reason: String(localizable: .workbenchPreviewTooLarge(size.formatted(.byteCount(style: .file)))))
    }

    private func loadLogTail(_ node: WorkbenchNode, size: Int64) async throws {
        lastLogSize = size
        let offset = max(0, size - Int64(WorkbenchFileKind.logTailBytes))
        let data = try await read(node, offset: offset, length: WorkbenchFileKind.logTailBytes)
        var text = String(decoding: data, as: UTF8.self)
        if offset > 0, let firstBreak = text.firstIndex(of: "\n") {
            // Drop the partial first line.
            text = String(text[text.index(after: firstBreak)...])
        }
        content = .log(text, fileSize: size)
    }

    private func startFollowingIfNeeded() {
        guard followsLog, followTask == nil, let node = tab.node else { return }
        followTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard let self, !Task.isCancelled, self.followsLog else { return }
                if let size = try? await self.currentSize(of: node), size != self.lastLogSize {
                    try? await self.loadLogTail(node, size: size)
                }
            }
        }
    }

    // MARK: - IO

    /// The file itself for iPad files; a cached copy for remote ones (QuickLook needs a URL).
    private func localCopy(of node: WorkbenchNode, size: Int64) async throws -> URL {
        if case .localFile = tab { return URL(fileURLWithPath: node.path) }
        if case .syncedFile(let ref) = tab { return try await CloudBlobStore.shared.namedCopy(sha: ref.sha, name: ref.node.name, workspaceID: ref.workspaceID) }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkbenchPreview", isDirectory: true)
            .appendingPathComponent(String(node.path.hashValue, radix: 16), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(node.name)
        let data = try await read(node, offset: 0, length: Int(size))
        try data.write(to: url, options: .atomic)
        return url
    }

    private func currentSize(of node: WorkbenchNode) async throws -> Int64 {
        switch tab {
            case .remoteFile(let hostID, _):
                let session = try await RemoteConnectionManager.shared.connectedSession(for: hostID)
                return try await session.stat(node.path).size
            case .localFile:
                let values = try URL(fileURLWithPath: node.path).resourceValues(forKeys: [.fileSizeKey])
                return Int64(values.fileSize ?? 0)
            case .syncedFile(let ref):
                return ref.node.size
        }
    }

    private func read(_ node: WorkbenchNode, offset: Int64, length: Int) async throws -> Data {
        try await byteSource(of: node, size: 0).read(offset, length)
    }

    /// Range reads of this tab's file, usable off the main actor (archives, streaming).
    private func byteSource(of node: WorkbenchNode, size: Int64) -> WorkbenchByteSource {
        let path = node.path
        switch tab {
            case .remoteFile(let hostID, _):
                return WorkbenchByteSource(size: size) { offset, length in
                    let session = try await RemoteConnectionManager.shared.connectedSession(for: hostID)
                    return try await session.read(path, offset: offset, length: length)
                }
            case .localFile:
                return WorkbenchByteSource(size: size) { offset, length in
                    let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
                    defer { try? handle.close() }
                    try handle.seek(toOffset: UInt64(max(0, offset)))
                    return try handle.read(upToCount: length) ?? Data()
                }
            case .syncedFile(let ref):
                let (sha, workspaceID) = (ref.sha, ref.workspaceID)
                return WorkbenchByteSource(size: size) { offset, length in
                    let handle = try FileHandle(forReadingFrom: try await CloudBlobStore.shared.fileURL(sha: sha, workspaceID: workspaceID))
                    defer { try? handle.close() }
                    try handle.seek(toOffset: UInt64(max(0, offset)))
                    return try handle.read(upToCount: length) ?? Data()
                }
        }
    }
}

/// Highlightr is not thread-safe; one instance per theme behind a lock.
final class WorkbenchHighlighter: @unchecked Sendable {
    static let shared = WorkbenchHighlighter()
    static let fontSize: CGFloat = 13

    private let lock = NSLock()
    private var engines: [String: Highlightr] = [:]

    /// Colored text with the monospaced font, or `nil` when the grammar is unknown.
    func highlightNS(_ code: String, language: String, dark: Bool) -> NSAttributedString? {
        lock.lock()
        defer { lock.unlock() }
        let theme = dark ? "atom-one-dark" : "xcode"
        let engine: Highlightr
        if let cached = engines[theme] {
            engine = cached
        } else {
            guard let created = Highlightr(), created.setTheme(to: theme) else { return nil }
            created.theme.codeFont = UIFont.monospacedSystemFont(ofSize: Self.fontSize, weight: .regular)
            engines[theme] = created
            engine = created
        }
        return engine.highlight(code, as: language, fastRender: true)
    }

    func highlight(_ code: String, language: String, dark: Bool) -> AttributedString? {
        guard let result = highlightNS(code, language: language, dark: dark) else { return nil }
        return try? AttributedString(result, including: \.uiKit)
    }
}
