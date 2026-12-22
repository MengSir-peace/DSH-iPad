//
//  WorkbenchArchive.swift
//  ExcalidrawZ
//
//  Archive contents without downloading the archive: a zip's central directory is
//  read from the end of the file (ZIP64 included), a tar's headers are read and
//  the file bodies jumped over, and a tar.gz is inflated from the start only as far
//  as the listing needs. Everything goes through ranged reads, so it is the same
//  code for a remote host and for the iPad.
//

import SwiftUI
import Compression

enum WorkbenchArchiveFormat: Equatable {
    case zip
    case tar
    case tarGz
}

struct WorkbenchArchiveEntry {
    var path: String
    var isDirectory: Bool
    var size: Int64
    var compressedSize: Int64?
    var modified: Date?
}

/// One row of the archive outline; folders have children, files have `nil`.
final class WorkbenchArchiveNode: Identifiable {
    let id: String
    let name: String
    let path: String
    var isDirectory: Bool
    var size: Int64
    var modified: Date?
    var children: [WorkbenchArchiveNode]?

    init(name: String, path: String, isDirectory: Bool, size: Int64 = 0, modified: Date? = nil) {
        self.id = path
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
        self.size = size
        self.modified = modified
        self.children = isDirectory ? [] : nil
    }
}

struct WorkbenchArchiveListing {
    var entries: [WorkbenchArchiveEntry]
    /// The listing stops early: the entry limit, or a tar.gz too long to inflate whole.
    var isPartial: Bool
    var tree: [WorkbenchArchiveNode]

    var fileCount: Int { entries.lazy.filter { !$0.isDirectory }.count }
    var totalSize: Int64 { entries.reduce(0) { $0 + $1.size } }
}

enum WorkbenchArchiveError: LocalizedError {
    case notAnArchive

    var errorDescription: String? {
        String(localizable: .workbenchArchiveInvalid)
    }
}

enum WorkbenchArchiveReader {
    static let maxEntries = 20_000
    /// How much of a tar.gz is inflated before the listing is cut off.
    static let maxCompressedBytes: Int64 = 32 * 1024 * 1024
    static let maxDirectoryBytes = 24 * 1024 * 1024

    static func list(_ format: WorkbenchArchiveFormat, source: WorkbenchByteSource) async throws -> WorkbenchArchiveListing {
        let result: (entries: [WorkbenchArchiveEntry], partial: Bool)
        switch format {
            case .zip: result = try await listZip(source)
            case .tar: result = try await listTar(source)
            case .tarGz: result = try await listTarGz(source)
        }
        let entries = result.entries
        let tree = await Task.detached(priority: .userInitiated) { buildTree(entries) }.value
        return WorkbenchArchiveListing(entries: entries, isPartial: result.partial, tree: tree)
    }

    // MARK: - Tree

    static func buildTree(_ entries: [WorkbenchArchiveEntry]) -> [WorkbenchArchiveNode] {
        let root = WorkbenchArchiveNode(name: "", path: "", isDirectory: true)
        var folders: [String: WorkbenchArchiveNode] = ["": root]

        func folder(_ path: String) -> WorkbenchArchiveNode {
            if let existing = folders[path] { return existing }
            let parentPath = (path as NSString).deletingLastPathComponent
            let node = WorkbenchArchiveNode(name: (path as NSString).lastPathComponent, path: path, isDirectory: true)
            folders[path] = node
            folder(parentPath == "/" ? "" : parentPath).children?.append(node)
            return node
        }

        for entry in entries {
            let path = entry.path
            guard !path.isEmpty else { continue }
            if entry.isDirectory {
                let node = folder(path)
                node.modified = entry.modified
            } else {
                let parentPath = (path as NSString).deletingLastPathComponent
                let node = WorkbenchArchiveNode(
                    name: (path as NSString).lastPathComponent, path: path, isDirectory: false,
                    size: entry.size, modified: entry.modified
                )
                folder(parentPath).children?.append(node)
            }
        }

        // Folder sizes are the sum of what is inside; folders first, then by name.
        @discardableResult
        func finish(_ node: WorkbenchArchiveNode) -> Int64 {
            guard node.isDirectory, var children = node.children else { return node.size }
            children.sort {
                if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            node.children = children
            node.size = children.reduce(0) { $0 + finish($1) }
            return node.size
        }
        finish(root)
        return root.children ?? []
    }

    // MARK: - Zip

    private static func listZip(_ source: WorkbenchByteSource) async throws -> (entries: [WorkbenchArchiveEntry], partial: Bool) {
        let size = source.size
        guard size >= 22 else { throw WorkbenchArchiveError.notAnArchive }
        // The end-of-central-directory record sits in the last 22 + 65535 bytes.
        let tailLength = Int(min(size, 22 + 65_535))
        let tail = ByteView(bytes: Array(try await source.read(size - Int64(tailLength), tailLength)))
        guard let eocd = tail.findLast(signature: [0x50, 0x4B, 0x05, 0x06], before: tail.count - 22) else {
            throw WorkbenchArchiveError.notAnArchive
        }
        var total = Int64(tail.u16(eocd + 10))
        var directorySize = Int64(tail.u32(eocd + 12))
        var directoryOffset = Int64(tail.u32(eocd + 16))

        if total == 0xFFFF || directorySize == 0xFFFF_FFFF || directoryOffset == 0xFFFF_FFFF {
            // ZIP64: a locator 20 bytes before points at the real record.
            let locator = eocd - 20
            if locator >= 0, tail.u32(locator) == 0x0706_4B50 {
                let recordOffset = Int64(bitPattern: tail.u64(locator + 8))
                let record = ByteView(bytes: Array(try await source.read(recordOffset, 56)))
                if record.count >= 56, record.u32(0) == 0x0606_4B50 {
                    total = Int64(bitPattern: record.u64(32))
                    directorySize = Int64(bitPattern: record.u64(40))
                    directoryOffset = Int64(bitPattern: record.u64(48))
                }
            }
        }
        guard directoryOffset >= 0, directoryOffset < size, directorySize > 0 else { return ([], false) }

        let readLength = Int(min(directorySize, Int64(maxDirectoryBytes), size - directoryOffset))
        let directory = ByteView(bytes: Array(try await source.read(directoryOffset, readLength)))

        var entries: [WorkbenchArchiveEntry] = []
        var position = 0
        while position + 46 <= directory.count, directory.u32(position) == 0x0201_4B50, entries.count < maxEntries {
            let flags = directory.u16(position + 8)
            let time = directory.u16(position + 12)
            let date = directory.u16(position + 14)
            var compressed = Int64(directory.u32(position + 20))
            var uncompressed = Int64(directory.u32(position + 24))
            let nameLength = directory.u16(position + 28)
            let extraLength = directory.u16(position + 30)
            let commentLength = directory.u16(position + 32)
            let nameStart = position + 46
            guard nameStart + nameLength + extraLength + commentLength <= directory.count else { break }

            if uncompressed == 0xFFFF_FFFF || compressed == 0xFFFF_FFFF {
                var extra = nameStart + nameLength
                let extraEnd = extra + extraLength
                while extra + 4 <= extraEnd {
                    let id = directory.u16(extra)
                    let length = directory.u16(extra + 2)
                    if id == 0x0001 {
                        var field = extra + 4
                        if uncompressed == 0xFFFF_FFFF, field + 8 <= extraEnd {
                            uncompressed = Int64(bitPattern: directory.u64(field)); field += 8
                        }
                        if compressed == 0xFFFF_FFFF, field + 8 <= extraEnd {
                            compressed = Int64(bitPattern: directory.u64(field))
                        }
                    }
                    extra += 4 + length
                }
            }

            let nameBytes = directory.slice(nameStart, nameLength)
            var path = decodeName(nameBytes, utf8Flag: flags & 0x0800 != 0)
            let isDirectory = path.hasSuffix("/")
            while path.hasPrefix("./") { path.removeFirst(2) }
            while path.hasSuffix("/") { path.removeLast() }
            if !path.isEmpty {
                entries.append(WorkbenchArchiveEntry(
                    path: path, isDirectory: isDirectory, size: uncompressed,
                    compressedSize: compressed, modified: dosDate(date: date, time: time)
                ))
            }
            position = nameStart + nameLength + extraLength + commentLength
        }
        let partial = Int64(entries.count) < total || directorySize > Int64(readLength)
        return (entries, partial)
    }

    /// UTF-8 when flagged or valid; otherwise the legacy encoding Chinese Windows tools
    /// write (GB 18030), then Latin-1 as the last resort.
    static func decodeName(_ bytes: [UInt8], utf8Flag: Bool) -> String {
        if let utf8 = String(bytes: bytes, encoding: .utf8) { return utf8 }
        if !utf8Flag {
            let gb18030 = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
            if let legacy = String(bytes: bytes, encoding: String.Encoding(rawValue: gb18030)) { return legacy }
        }
        return String(bytes: bytes, encoding: .isoLatin1) ?? String(decoding: bytes, as: UTF8.self)
    }

    private static func dosDate(date: Int, time: Int) -> Date? {
        guard date != 0 else { return nil }
        var parts = DateComponents()
        parts.year = 1980 + (date >> 9)
        parts.month = (date >> 5) & 0xF
        parts.day = date & 0x1F
        parts.hour = time >> 11
        parts.minute = (time >> 5) & 0x3F
        parts.second = (time & 0x1F) * 2
        return Calendar(identifier: .gregorian).date(from: parts)
    }

    // MARK: - Tar

    private static func listTar(_ source: WorkbenchByteSource) async throws -> (entries: [WorkbenchArchiveEntry], partial: Bool) {
        var parser = TarStreamParser(maxEntries: maxEntries)
        var position: Int64 = 0
        var reads = 0
        let window = 1024 * 1024
        while position < source.size, !parser.isFinished, reads < 4_000 {
            let data = try await source.read(position, Int(min(Int64(window), source.size - position)))
            reads += 1
            if data.isEmpty { break }
            try parser.feed(data)
            position += Int64(data.count)
            // The window ended inside a file body: jump over the rest instead of reading it.
            position += parser.takeSkip()
        }
        if parser.entries.isEmpty, !parser.isFinished { throw WorkbenchArchiveError.notAnArchive }
        return (parser.entries, parser.stoppedAtLimit || (!parser.reachedEnd && position < source.size))
    }

    private static func listTarGz(_ source: WorkbenchByteSource) async throws -> (entries: [WorkbenchArchiveEntry], partial: Bool) {
        var parser = TarStreamParser(maxEntries: maxEntries)
        let inflater = StreamInflater()
        var position: Int64 = 0
        var header = Data()
        var headerDone = false
        var failed = false
        let chunk = 256 * 1024
        while position < source.size, position < maxCompressedBytes, !parser.isFinished, !failed {
            let data = try await source.read(position, Int(min(Int64(chunk), source.size - position)))
            if data.isEmpty { break }
            position += Int64(data.count)
            var input = data
            if !headerDone {
                header.append(data)
                guard let length = gzipHeaderLength(header) else {
                    if header.count > 64 * 1024 { throw WorkbenchArchiveError.notAnArchive }
                    continue
                }
                input = Data(header.dropFirst(length))
                headerDone = true
            }
            let result = inflater.process(input, isLast: position >= source.size)
            for piece in result.output { try parser.feed(piece) }
            failed = result.ended || result.failed
        }
        if !headerDone || (parser.entries.isEmpty && !parser.isFinished) { throw WorkbenchArchiveError.notAnArchive }
        return (parser.entries, parser.stoppedAtLimit || (!parser.reachedEnd && (position < source.size || failed)))
    }

    /// Length of the gzip member header, or `nil` while more bytes are needed.
    static func gzipHeaderLength(_ data: Data) -> Int? {
        let bytes = [UInt8](data.prefix(64 * 1024))
        guard bytes.count >= 10 else { return nil }
        guard bytes[0] == 0x1F, bytes[1] == 0x8B, bytes[2] == 8 else { return nil }
        let flags = bytes[3]
        var index = 10
        if flags & 4 != 0 {
            guard index + 2 <= bytes.count else { return nil }
            index += 2 + Int(bytes[index]) + Int(bytes[index + 1]) << 8
        }
        for flag in [UInt8(8), UInt8(16)] where flags & flag != 0 {
            guard let end = bytes[min(index, bytes.count)...].firstIndex(of: 0) else { return nil }
            index = end + 1
        }
        if flags & 2 != 0 { index += 2 }
        return index <= bytes.count ? index : nil
    }
}

/// Little-endian reads that stay in bounds (anything past the end reads as 0).
struct ByteView {
    let bytes: [UInt8]
    var count: Int { bytes.count }

    func u16(_ offset: Int) -> Int {
        guard offset >= 0, offset + 2 <= bytes.count else { return 0 }
        return Int(bytes[offset]) | Int(bytes[offset + 1]) << 8
    }

    func u32(_ offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= bytes.count else { return 0 }
        return UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
    }

    func u64(_ offset: Int) -> UInt64 {
        guard offset >= 0, offset + 8 <= bytes.count else { return 0 }
        return UInt64(u32(offset)) | UInt64(u32(offset + 4)) << 32
    }

    func slice(_ offset: Int, _ length: Int) -> [UInt8] {
        guard offset >= 0, length >= 0, offset + length <= bytes.count else { return [] }
        return Array(bytes[offset..<offset + length])
    }

    /// The last offset at or before `start` where `signature` begins.
    func findLast(signature: [UInt8], before start: Int) -> Int? {
        var index = min(start, bytes.count - signature.count)
        while index >= 0 {
            if bytes[index] == signature[0], Array(bytes[index..<index + signature.count]) == signature { return index }
            index -= 1
        }
        return nil
    }
}

extension WorkbenchArchiveReader {
    static func octal(_ bytes: ArraySlice<UInt8>) -> Int64 {
        // Base-256 (GNU) for values that do not fit in the octal field.
        if let first = bytes.first, first & 0x80 != 0 {
            var value: Int64 = Int64(first & 0x7F)
            for byte in bytes.dropFirst() { value = (value << 8) | Int64(byte) }
            return value
        }
        var value: Int64 = 0
        for byte in bytes {
            if byte >= 0x30, byte <= 0x37 { value = value * 8 + Int64(byte - 0x30) } else if value > 0 || byte == 0 { break }
        }
        return value
    }

    static func cString(_ bytes: ArraySlice<UInt8>) -> String {
        String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
    }
}

/// Incremental tar header reader. Feed it bytes in order; it lists entries and drops
/// file bodies, and reports how many body bytes are still to come (`takeSkip`) so a
/// caller reading ranges can jump over them.
struct TarStreamParser {
    private(set) var entries: [WorkbenchArchiveEntry] = []
    private(set) var reachedEnd = false
    private var buffer: [UInt8] = []
    private var skipBytes: Int64 = 0
    private var zeroBlocks = 0
    private(set) var stoppedAtLimit = false
    private let maxEntries: Int

    // Names and sizes set by a preceding GNU 'L' or pax 'x' record.
    private var longName: String?
    private var paxPath: String?
    private var paxSize: Int64?
    private var collecting: (type: UInt8, length: Int, padded: Int)?
    private var globalPax: [String: String] = [:]

    init(maxEntries: Int) { self.maxEntries = maxEntries }

    var isFinished: Bool { reachedEnd || stoppedAtLimit }

    /// Body bytes still ahead that the caller may skip itself; the parser forgets them.
    mutating func takeSkip() -> Int64 {
        defer { skipBytes = 0 }
        return skipBytes
    }

    mutating func feed(_ data: Data) throws {
        guard !isFinished else { return }
        var start = 0
        if skipBytes > 0 {
            let dropped = Int(min(Int64(data.count), skipBytes))
            skipBytes -= Int64(dropped)
            start = dropped
        }
        if start < data.count { buffer.append(contentsOf: data.dropFirst(start)) }

        while !isFinished {
            if let pending = collecting {
                guard buffer.count >= pending.padded else { return }
                let content = Array(buffer[0..<pending.length])
                buffer.removeFirst(pending.padded)
                collecting = nil
                applyMeta(type: pending.type, content: content)
                continue
            }
            guard buffer.count >= 512 else { return }
            let block = buffer[0..<512]
            if block.allSatisfy({ $0 == 0 }) {
                buffer.removeFirst(512)
                zeroBlocks += 1
                if zeroBlocks >= 2 { reachedEnd = true }
                continue
            }
            zeroBlocks = 0
            guard checksumMatches(block) else {
                // Not (or no longer) a tar stream.
                if entries.isEmpty { throw WorkbenchArchiveError.notAnArchive }
                reachedEnd = true
                return
            }
            let header = Array(block)
            buffer.removeFirst(512)
            consumeHeader(header)
        }
    }

    private func checksumMatches(_ block: ArraySlice<UInt8>) -> Bool {
        let stored = WorkbenchArchiveReader.octal(block[(block.startIndex + 148)..<(block.startIndex + 156)])
        var sum: Int64 = 0
        for (offset, byte) in block.enumerated() {
            sum += (148..<156).contains(offset) ? 0x20 : Int64(byte)
        }
        return sum == stored
    }

    private mutating func consumeHeader(_ header: [UInt8]) {
        let type = header[156]
        let rawSize = WorkbenchArchiveReader.octal(header[124..<136])
        let padded = (rawSize + 511) / 512 * 512

        switch type {
            case UInt8(ascii: "L"), UInt8(ascii: "x"), UInt8(ascii: "g"), UInt8(ascii: "K"):
                if rawSize > 1_048_576 {
                    skipBody(padded)
                } else {
                    collecting = (type, Int(rawSize), Int(padded))
                }
                return
            default:
                break
        }

        var name = WorkbenchArchiveReader.cString(header[0..<100])
        let isUstar = header[257..<262] == [0x75, 0x73, 0x74, 0x61, 0x72]
        if isUstar {
            let prefix = WorkbenchArchiveReader.cString(header[345..<500])
            if !prefix.isEmpty { name = prefix + "/" + name }
        }
        let path = longName ?? paxPath ?? globalPax["path"] ?? name
        let size = paxSize ?? rawSize
        longName = nil
        paxPath = nil
        paxSize = nil

        let isDirectory = type == UInt8(ascii: "5") || path.hasSuffix("/")
        var cleaned = path
        while cleaned.hasPrefix("./") { cleaned.removeFirst(2) }
        while cleaned.hasSuffix("/") { cleaned.removeLast() }
        let mtime = WorkbenchArchiveReader.octal(header[136..<148])
        // Links, devices and directories carry no body even when the size field says otherwise.
        let hasBody = !(UInt8(ascii: "1")...UInt8(ascii: "6")).contains(type)
        if !cleaned.isEmpty, cleaned != "." {
            entries.append(WorkbenchArchiveEntry(
                path: cleaned, isDirectory: isDirectory, size: hasBody ? size : 0,
                compressedSize: nil, modified: mtime > 0 ? Date(timeIntervalSince1970: TimeInterval(mtime)) : nil
            ))
        }
        if entries.count >= maxEntries { stoppedAtLimit = true }
        if hasBody { skipBody((max(size, 0) + 511) / 512 * 512) }
    }

    /// Drops `count` body bytes: from the buffer first, then from what comes next.
    private mutating func skipBody(_ count: Int64) {
        let fromBuffer = min(Int64(buffer.count), count)
        if fromBuffer > 0 { buffer.removeFirst(Int(fromBuffer)) }
        skipBytes = count - fromBuffer
    }

    private mutating func applyMeta(type: UInt8, content: [UInt8]) {
        switch type {
            case UInt8(ascii: "L"):
                longName = String(decoding: content.prefix(while: { $0 != 0 }), as: UTF8.self)
            case UInt8(ascii: "x"), UInt8(ascii: "g"):
                let records = Self.paxRecords(content)
                if type == UInt8(ascii: "g") { globalPax.merge(records) { $1 } }
                if let path = records["path"] { paxPath = path }
                if let size = records["size"], let value = Int64(size) { paxSize = value }
            default:
                break
        }
    }

    /// `"<length> key=value\n"` records.
    static func paxRecords(_ bytes: [UInt8]) -> [String: String] {
        var result: [String: String] = [:]
        var index = 0
        while index < bytes.count {
            guard let space = bytes[index...].firstIndex(of: 0x20),
                  let length = Int(String(decoding: bytes[index..<space], as: UTF8.self)),
                  length > 0, index + length <= bytes.count else { break }
            let record = bytes[(space + 1)..<(index + length)]
            let text = String(decoding: record, as: UTF8.self).trimmingCharacters(in: .newlines)
            if let equals = text.firstIndex(of: "=") {
                result[String(text[..<equals])] = String(text[text.index(after: equals)...])
            }
            index += length
        }
        return result
    }
}

/// Raw-deflate decoder fed in pieces (Apple's Compression framework, `COMPRESSION_ZLIB`).
final class StreamInflater {
    struct Result {
        var output: [Data]
        /// The deflate stream ended (a tar.gz's trailer follows).
        var ended: Bool
        var failed: Bool
    }

    private var stream: compression_stream
    private let scratch: UnsafeMutablePointer<UInt8>
    private let output: UnsafeMutablePointer<UInt8>
    private let outputSize = 256 * 1024
    private var ready = false

    init() {
        scratch = .allocate(capacity: 1)
        output = .allocate(capacity: outputSize)
        stream = compression_stream(dst_ptr: scratch, dst_size: 0, src_ptr: UnsafePointer(scratch), src_size: 0, state: nil)
        ready = compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK
    }

    deinit {
        if ready { compression_stream_destroy(&stream) }
        scratch.deallocate()
        output.deallocate()
    }

    func process(_ input: Data, isLast: Bool) -> Result {
        guard ready else { return Result(output: [], ended: false, failed: true) }
        var pieces: [Data] = []
        var ended = false
        var failed = false
        input.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress, raw.count > 0 else { return }
            stream.src_ptr = base
            stream.src_size = raw.count
            let flags = isLast ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
            while true {
                stream.dst_ptr = output
                stream.dst_size = outputSize
                let status = compression_stream_process(&stream, flags)
                let produced = outputSize - stream.dst_size
                if produced > 0 { pieces.append(Data(bytes: output, count: produced)) }
                if status == COMPRESSION_STATUS_END { ended = true; break }
                if status == COMPRESSION_STATUS_ERROR { failed = true; break }
                if stream.src_size == 0 && stream.dst_size > 0 { break }
            }
        }
        return Result(output: pieces, ended: ended, failed: failed)
    }
}

// MARK: - View

struct WorkbenchArchiveView: View {
    let name: String
    let listing: WorkbenchArchiveListing
    let compressedSize: Int64

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(summary)
                    .font(.system(size: 13))
                    .foregroundStyle(WB.text2)
                    .lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 44)
            .background(WB.sunken)
            .overlay(alignment: .bottom) { Rectangle().fill(WB.hairline).frame(height: 1) }
            if listing.isPartial {
                WorkbenchBanner(text: String(localizable: .workbenchArchivePartial))
            }
            if listing.tree.isEmpty {
                WorkbenchMessageView(
                    systemImage: "archivebox",
                    title: name,
                    message: String(localizable: .workbenchArchiveEmpty)
                )
            } else {
                List(listing.tree, children: \.children) { node in
                    row(node)
                        .listRowBackground(WB.surface)
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
    }

    private var summary: String {
        String(localizable: .workbenchArchiveSummary(
            listing.fileCount.formatted(),
            listing.totalSize.formatted(.byteCount(style: .file)),
            compressedSize.formatted(.byteCount(style: .file))
        ))
    }

    private func row(_ node: WorkbenchArchiveNode) -> some View {
        let probe = WorkbenchNode(name: node.name, path: node.path, isDirectory: node.isDirectory, size: node.size, modified: node.modified)
        return HStack(spacing: 10) {
            Image(systemName: WorkbenchFileIcon.symbol(for: probe))
                .font(.system(size: 15))
                .foregroundStyle(WorkbenchFileIcon.color(for: probe))
                .frame(width: 22)
            Text(node.name)
                .font(.system(size: 15))
                .foregroundStyle(WB.text)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 12)
            Text(node.size.formatted(.byteCount(style: .file)))
                .font(.system(size: 13))
                .foregroundStyle(WB.text3)
                .monospacedDigit()
        }
        .frame(minHeight: 34)
    }
}
