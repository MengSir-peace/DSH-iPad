//
//  WorkbenchPptxRepair.swift
//  ExcalidrawZ
//
//  python-pptx (what Agents reach for to make a deck) relates a notes master to the
//  presentation but leaves it out of presentation.xml's <p:notesMasterIdLst>. PowerPoint
//  copes; iPad's QuickLook shows only a file card for any such deck with speaker notes.
//  A preview gets a copy with the entry added. The file itself is never changed.
//

import Foundation
import Compression

enum WorkbenchPptxRepair {
    /// What QuickLook should show for `url`: the file itself, or a repaired copy with the same name.
    static func previewURL(for url: URL) -> URL {
        guard url.pathExtension.lowercased() == "pptx",
              let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let fixed = repaired(data) else { return url }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkbenchPptxPreview", isDirectory: true)
            .appendingPathComponent(String(url.path.hashValue, radix: 16), isDirectory: true)
        let copy = folder.appendingPathComponent(url.lastPathComponent)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try fixed.write(to: copy, options: .atomic)
            return copy
        } catch {
            return url
        }
    }

    /// The deck with the notes master listed, or nil when it needs nothing (or isn't a zip this reads).
    static func repaired(_ data: Data) -> Data? {
        guard let entries = ZipEntries(data),
              let rels = entries.text("ppt/_rels/presentation.xml.rels"),
              let presentation = entries.text("ppt/presentation.xml"),
              !presentation.contains("notesMasterIdLst"),
              let id = notesMasterID(in: rels),
              let anchor = presentation.range(of: "</p:sldMasterIdLst>") else { return nil }
        var fixed = presentation
        fixed.insert(contentsOf: "<p:notesMasterIdLst><p:notesMasterId r:id=\"\(id)\"/></p:notesMasterIdLst>", at: anchor.upperBound)
        return entries.rewritten(replacing: "ppt/presentation.xml", with: Data(fixed.utf8))
    }

    /// The relationship id of the presentation's notes master, from its .rels.
    static func notesMasterID(in rels: String) -> String? {
        for match in rels.components(separatedBy: "<Relationship ").dropFirst() {
            let element = match.prefix { $0 != ">" }
            guard element.contains("/relationships/notesMaster\"") else { continue }
            guard let start = element.range(of: "Id=\"") else { continue }
            let rest = element[start.upperBound...]
            return rest.firstIndex(of: "\"").map { String(rest[..<$0]) }
        }
        return nil
    }
}

/// The entries of a (non-zip64) zip archive, enough to read a few parts and write it back out.
struct ZipEntries {
    struct Entry {
        var name: String
        var nameBytes: Data
        var flags: Int
        var method: Int
        var time: Int
        var date: Int
        var crc: UInt32
        var compressedSize: Int
        var size: Int
        var dataRange: Range<Int>
    }

    let data: Data
    private(set) var entries: [Entry] = []

    init?(_ data: Data) {
        self.data = data
        let bytes = [UInt8](data)
        guard bytes.count >= 22 else { return nil }
        // The end record sits in the last 22 bytes plus a comment of up to 64 KiB.
        var end = -1
        var at = bytes.count - 22
        while at >= max(0, bytes.count - 22 - 65_535) {
            if Self.u32(bytes, at) == 0x0605_4b50 { end = at; break }
            at -= 1
        }
        guard end >= 0 else { return nil }
        let count = Self.u16(bytes, end + 10)
        var offset = Int(Self.u32(bytes, end + 16))
        for _ in 0..<count {
            guard offset + 46 <= bytes.count, Self.u32(bytes, offset) == 0x0201_4b50 else { return nil }
            let nameLength = Self.u16(bytes, offset + 28)
            let extraLength = Self.u16(bytes, offset + 30)
            let commentLength = Self.u16(bytes, offset + 32)
            let compressedSize = Int(Self.u32(bytes, offset + 20))
            let size = Int(Self.u32(bytes, offset + 24))
            let local = Int(Self.u32(bytes, offset + 42))
            // Zip64 keeps the real numbers elsewhere; decks never need it.
            guard compressedSize != 0xFFFF_FFFF, size != 0xFFFF_FFFF, local != 0xFFFF_FFFF,
                  offset + 46 + nameLength <= bytes.count,
                  local + 30 <= bytes.count, Self.u32(bytes, local) == 0x0403_4b50 else { return nil }
            let nameBytes = data.subdata(in: (offset + 46)..<(offset + 46 + nameLength))
            let start = local + 30 + Self.u16(bytes, local + 26) + Self.u16(bytes, local + 28)
            guard start + compressedSize <= bytes.count else { return nil }
            entries.append(Entry(
                name: String(decoding: nameBytes, as: UTF8.self), nameBytes: nameBytes,
                flags: Self.u16(bytes, offset + 8), method: Self.u16(bytes, offset + 10),
                time: Self.u16(bytes, offset + 12), date: Self.u16(bytes, offset + 14),
                crc: Self.u32(bytes, offset + 16), compressedSize: compressedSize, size: size,
                dataRange: start..<(start + compressedSize)
            ))
            offset += 46 + nameLength + extraLength + commentLength
        }
    }

    /// An entry's contents, stored or deflated.
    func contents(_ name: String) -> Data? {
        guard let entry = entries.first(where: { $0.name == name }) else { return nil }
        let raw = data.subdata(in: entry.dataRange)
        switch entry.method {
            case 0: return raw
            case 8:
                guard entry.size > 0 else { return Data() }
                var output = Data(count: entry.size)
                let written = output.withUnsafeMutableBytes { out in
                    raw.withUnsafeBytes { input in
                        compression_decode_buffer(
                            out.bindMemory(to: UInt8.self).baseAddress!, entry.size,
                            input.bindMemory(to: UInt8.self).baseAddress!, raw.count,
                            nil, COMPRESSION_ZLIB
                        )
                    }
                }
                return written == entry.size ? output : nil
            default: return nil
        }
    }

    func text(_ name: String) -> String? { contents(name).map { String(decoding: $0, as: UTF8.self) } }

    /// The archive again, with one entry's contents replaced (stored) and every other entry's
    /// bytes copied as they were. Local headers are written fresh, without data descriptors.
    func rewritten(replacing name: String, with contents: Data) -> Data {
        var out = Data()
        var central = Data()
        for var entry in entries {
            var body = data.subdata(in: entry.dataRange)
            if entry.name == name {
                body = contents
                entry.method = 0
                entry.crc = ZipEntries.crc32(contents)
                entry.compressedSize = contents.count
                entry.size = contents.count
            }
            let flags = entry.flags & ~0x0008
            let localOffset = out.count
            out.append(le32: 0x0403_4b50); out.append(le16: 20); out.append(le16: flags); out.append(le16: entry.method)
            out.append(le16: entry.time); out.append(le16: entry.date); out.append(le32: entry.crc)
            out.append(le32: UInt32(entry.compressedSize)); out.append(le32: UInt32(entry.size))
            out.append(le16: entry.nameBytes.count); out.append(le16: 0)
            out.append(entry.nameBytes)
            out.append(body)

            central.append(le32: 0x0201_4b50); central.append(le16: 20); central.append(le16: 20)
            central.append(le16: flags); central.append(le16: entry.method); central.append(le16: entry.time); central.append(le16: entry.date)
            central.append(le32: entry.crc); central.append(le32: UInt32(entry.compressedSize)); central.append(le32: UInt32(entry.size))
            central.append(le16: entry.nameBytes.count); central.append(le16: 0); central.append(le16: 0)
            central.append(le16: 0); central.append(le16: 0); central.append(le32: 0); central.append(le32: UInt32(localOffset))
            central.append(entry.nameBytes)
        }
        let centralOffset = out.count
        out.append(central)
        out.append(le32: 0x0605_4b50); out.append(le16: 0); out.append(le16: 0)
        out.append(le16: entries.count); out.append(le16: entries.count)
        out.append(le32: UInt32(central.count)); out.append(le32: UInt32(centralOffset)); out.append(le16: 0)
        return out
    }

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }

    private static let crcTable: [UInt32] = (0..<256).map { index in
        var value = UInt32(index)
        for _ in 0..<8 { value = value & 1 == 1 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1 }
        return value
    }

    private static func u16(_ bytes: [UInt8], _ at: Int) -> Int { Int(bytes[at]) | Int(bytes[at + 1]) << 8 }
    private static func u32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        UInt32(bytes[at]) | UInt32(bytes[at + 1]) << 8 | UInt32(bytes[at + 2]) << 16 | UInt32(bytes[at + 3]) << 24
    }
}

private extension Data {
    mutating func append(le16 value: Int) { append(contentsOf: [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)]) }
    mutating func append(le32 value: UInt32) {
        append(contentsOf: [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF), UInt8((value >> 16) & 0xFF), UInt8((value >> 24) & 0xFF)])
    }
}
