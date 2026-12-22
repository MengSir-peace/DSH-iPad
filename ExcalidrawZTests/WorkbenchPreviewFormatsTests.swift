#if os(iOS)
import XCTest
import Compression
@testable import ExcalidrawZ

/// File-type detection, the CSV parser, and the archive readers (zip, tar, tar.gz),
/// run on archives built byte by byte so no tool or fixture is needed.
final class WorkbenchPreviewFormatsTests: XCTestCase {
    // MARK: - Detection

    func testDetectsTheNewKinds() {
        XCTAssertEqual(WorkbenchFileKind.detect(name: "a.svg"), .svg)
        XCTAssertEqual(WorkbenchFileKind.detect(name: "index.HTML"), .html)
        XCTAssertEqual(WorkbenchFileKind.detect(name: "data.csv"), .table(delimiter: ","))
        XCTAssertEqual(WorkbenchFileKind.detect(name: "data.tsv"), .table(delimiter: "\t"))
        XCTAssertEqual(WorkbenchFileKind.detect(name: "clip.mov"), .media(isVideo: true))
        XCTAssertEqual(WorkbenchFileKind.detect(name: "song.flac"), .media(isVideo: false))
        XCTAssertEqual(WorkbenchFileKind.detect(name: "src.zip"), .archive(.zip))
        XCTAssertEqual(WorkbenchFileKind.detect(name: "src.tar"), .archive(.tar))
        XCTAssertEqual(WorkbenchFileKind.detect(name: "src.tar.gz"), .archive(.tarGz))
        XCTAssertEqual(WorkbenchFileKind.detect(name: "src.tgz"), .archive(.tarGz))
        // Excalidraw's own files get no special treatment.
        XCTAssertEqual(WorkbenchFileKind.detect(name: "sketch.excalidraw.png"), .image)
        XCTAssertEqual(WorkbenchFileKind.detect(name: "sketch.excalidraw.svg"), .svg)
        // Not playable by AVFoundation: still a download.
        XCTAssertEqual(WorkbenchFileKind.detect(name: "movie.mkv"), .binary)
    }

    func testLanguagesByNameExtensionAndContent() {
        XCTAssertEqual(WorkbenchFileKind.detect(name: "main.dart"), .code(language: "dart"))
        XCTAssertEqual(WorkbenchFileKind.detect(name: "api.proto"), .code(language: "protobuf"))
        XCTAssertEqual(WorkbenchFileKind.detect(name: "Dockerfile"), .code(language: "dockerfile"))
        XCTAssertEqual(WorkbenchFileKind.detect(name: "CMakeLists.txt"), .code(language: "cmake"))
        XCTAssertEqual(WorkbenchFileKind.detect(name: "App.vue"), .code(language: "xml"))
        XCTAssertEqual(WorkbenchLanguage.sniff(head: Data("#!/usr/bin/env python3\nprint(1)".utf8)), "python")
        XCTAssertEqual(WorkbenchLanguage.sniff(head: Data("#!/bin/bash\n".utf8)), "bash")
        XCTAssertEqual(WorkbenchLanguage.sniff(head: Data("<?xml version=\"1.0\"?>".utf8)), "xml")
        XCTAssertEqual(WorkbenchLanguage.sniff(head: Data("  {\"a\": 1}".utf8)), "json")
        XCTAssertNil(WorkbenchLanguage.sniff(head: Data("just words".utf8)))
        XCTAssertEqual(WorkbenchLanguage.language(forFence: "js"), "javascript")
        XCTAssertEqual(WorkbenchLanguage.language(forFence: "Swift {highlight}"), "swift")
        XCTAssertNil(WorkbenchLanguage.language(forFence: nil))
    }

    func testLongLinesAreClipped() {
        let long = String(repeating: "x", count: 9_000)
        let result = WorkbenchCodeView.clipLongLines("short\n\(long)\nend", limit: 8_000)
        XCTAssertTrue(result.clipped)
        XCTAssertEqual(result.text.split(separator: "\n").map(\.count), [5, 8_001, 3])
        XCTAssertFalse(WorkbenchCodeView.clipLongLines("a\nb", limit: 8_000).clipped)
        XCTAssertEqual(WorkbenchCodeContainer.measure("ab\nabcd\n").lines, 3)
    }

    // MARK: - CSV

    func testCSVQuotedFieldsNewlinesAndCRLF() {
        let text = "name,note\r\n\"Smith, J\",\"said \"\"hi\"\"\"\r\nline,\"two\nlines\"\r\n"
        let table = WorkbenchTable.parse(text, delimiter: ",", maxRows: 100)
        XCTAssertEqual(table.rows, [
            ["name", "note"],
            ["Smith, J", "said \"hi\""],
            ["line", "two\nlines"],
        ])
        XCTAssertEqual(table.columnCount, 2)
        XCTAssertFalse(table.isCut)
    }

    func testCSVBOMBlankLinesAndRowLimit() {
        let table = WorkbenchTable.parse("\u{FEFF}a,b\n\n1,2\n3,4\n5,6", delimiter: ",", maxRows: 3)
        XCTAssertEqual(table.rows.first, ["a", "b"])
        XCTAssertEqual(table.rows.count, 3)
        XCTAssertTrue(table.isCut)
    }

    func testCSVDetectsSemicolonsAndTabs() {
        XCTAssertEqual(WorkbenchTable.parse("a;b;c\n1;2;3", delimiter: ",", maxRows: 10).delimiter, ";")
        XCTAssertEqual(WorkbenchTable.parse("a\tb\n1\t2", delimiter: ",", maxRows: 10).delimiter, "\t")
        XCTAssertEqual(WorkbenchTable.parse("a,b;c\n1,2", delimiter: ",", maxRows: 10).delimiter, ",")
        // A quoted comma is not a delimiter.
        XCTAssertEqual(WorkbenchTable.parse("\"a,b,c\";d\n1;2", delimiter: ",", maxRows: 10).delimiter, ";")
    }

    // MARK: - Archives

    private func source(_ data: Data) -> WorkbenchByteSource {
        WorkbenchByteSource(size: Int64(data.count)) { offset, length in
            let start = Int(offset)
            guard start < data.count else { return Data() }
            return data.subdata(in: start..<min(data.count, start + length))
        }
    }

    private func le(_ value: Int, _ bytes: Int) -> [UInt8] {
        (0..<bytes).map { UInt8((value >> (8 * $0)) & 0xFF) }
    }

    /// Stored (uncompressed) zip with a central directory.
    private func makeZip(_ files: [(name: String, body: String)], utf8Flag: Bool = true) -> Data {
        var out: [UInt8] = []
        var directory: [UInt8] = []
        let flags = utf8Flag ? 0x0800 : 0
        for file in files {
            let name = Array(file.name.utf8)
            let body = Array(file.body.utf8)
            let offset = out.count
            // Local file header.
            out += [0x50, 0x4B, 0x03, 0x04]
            out += le(20, 2); out += le(flags, 2); out += le(0, 2)      // version, flags, method
            out += le(0, 2); out += le(0x5821, 2); out += le(0, 4)      // time, date, crc
            out += le(body.count, 4); out += le(body.count, 4)          // sizes
            out += le(name.count, 2); out += le(0, 2)                   // name, extra
            out += name; out += body
            // Central directory header.
            directory += [0x50, 0x4B, 0x01, 0x02]
            directory += le(20, 2); directory += le(20, 2); directory += le(flags, 2); directory += le(0, 2)
            directory += le(0, 2); directory += le(0x5821, 2); directory += le(0, 4)
            directory += le(body.count, 4); directory += le(body.count, 4)
            directory += le(name.count, 2); directory += le(0, 2); directory += le(0, 2)   // name, extra, comment
            directory += le(0, 2); directory += le(0, 2); directory += le(0, 4)            // disk, internal, external
            directory += le(offset, 4)
            directory += name
        }
        let directoryOffset = out.count
        out += directory
        out += [0x50, 0x4B, 0x05, 0x06]
        out += le(0, 2); out += le(0, 2)
        out += le(files.count, 2); out += le(files.count, 2)
        out += le(directory.count, 4); out += le(directoryOffset, 4); out += le(0, 2)
        return Data(out)
    }

    func testZipListing() async throws {
        let zip = makeZip([("docs/", ""), ("docs/readme.md", "hello"), ("src/main.swift", "print(1)"), ("中文/说明.txt", "x")])
        let listing = try await WorkbenchArchiveReader.list(.zip, source: source(zip))
        XCTAssertEqual(listing.entries.map(\.path), ["docs", "docs/readme.md", "src/main.swift", "中文/说明.txt"])
        XCTAssertEqual(listing.entries.map(\.isDirectory), [true, false, false, false])
        XCTAssertEqual(listing.entries[1].size, 5)
        XCTAssertFalse(listing.isPartial)
        XCTAssertEqual(listing.fileCount, 3)
        // Folders first (their order among themselves is the locale's), sizes summed.
        XCTAssertEqual(Set(listing.tree.map(\.name)), ["docs", "src", "中文"])
        XCTAssertTrue(listing.tree.allSatisfy(\.isDirectory))
        let src = try XCTUnwrap(listing.tree.first { $0.name == "src" })
        XCTAssertEqual(src.children?.first?.name, "main.swift")
        XCTAssertEqual(listing.tree.first { $0.name == "docs" }?.size, 5)
    }

    func testZipWithGBKNames() async throws {
        // "说明.txt" in GBK, with the UTF-8 flag off.
        let gbk: [UInt8] = [0xCB, 0xB5, 0xC3, 0xF7] + Array(".txt".utf8)
        XCTAssertEqual(WorkbenchArchiveReader.decodeName(gbk, utf8Flag: false), "说明.txt")
    }

    func testNotAZip() async {
        do {
            _ = try await WorkbenchArchiveReader.list(.zip, source: source(Data(repeating: 7, count: 100)))
            XCTFail("expected an error")
        } catch {
            XCTAssertTrue(error is WorkbenchArchiveError)
        }
    }

    private func tarHeader(name: String, size: Int, type: UInt8 = UInt8(ascii: "0")) -> [UInt8] {
        var header = [UInt8](repeating: 0, count: 512)
        for (index, byte) in name.utf8.prefix(100).enumerated() { header[index] = byte }
        let sizeField = Array(String(format: "%011o", size).utf8)
        for (index, byte) in sizeField.enumerated() { header[124 + index] = byte }
        for (index, byte) in Array("00000000000".utf8).enumerated() { header[136 + index] = byte }
        header[156] = type
        for (index, byte) in Array("ustar\0".utf8).enumerated() { header[257 + index] = byte }
        for index in 148..<156 { header[index] = 0x20 }
        let sum = header.reduce(0) { $0 + Int($1) }
        for (index, byte) in Array(String(format: "%06o", sum).utf8).enumerated() { header[148 + index] = byte }
        header[154] = 0
        header[155] = 0x20
        return header
    }

    private func makeTar(_ files: [(name: String, body: String)]) -> Data {
        var out = Data()
        for file in files {
            let isDirectory = file.name.hasSuffix("/")
            let body = Array(file.body.utf8)
            out.append(contentsOf: tarHeader(name: file.name, size: body.count, type: isDirectory ? UInt8(ascii: "5") : UInt8(ascii: "0")))
            out.append(contentsOf: body)
            out.append(contentsOf: [UInt8](repeating: 0, count: (512 - body.count % 512) % 512))
        }
        out.append(Data(repeating: 0, count: 1024))
        return out
    }

    func testTarListingJumpsOverBodies() async throws {
        // A body longer than the 1 MiB read window forces the jump path.
        let big = String(repeating: "z", count: 1_500_000)
        let tar = makeTar([("app/", ""), ("app/big.bin", big), ("app/small.txt", "hi")])
        let listing = try await WorkbenchArchiveReader.list(.tar, source: source(tar))
        XCTAssertEqual(listing.entries.map(\.path), ["app", "app/big.bin", "app/small.txt"])
        XCTAssertEqual(listing.entries[1].size, 1_500_000)
        XCTAssertEqual(listing.entries[2].size, 2)
        XCTAssertFalse(listing.isPartial)
    }

    func testTarGzListing() async throws {
        let tar = makeTar([("a.txt", "alpha"), ("dir/", ""), ("dir/b.txt", String(repeating: "b", count: 5_000))])
        let deflated = try deflate(tar)
        var gz = Data([0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 3])
        gz.append(deflated)
        gz.append(Data(repeating: 0, count: 8))
        let listing = try await WorkbenchArchiveReader.list(.tarGz, source: source(gz))
        XCTAssertEqual(listing.entries.map(\.path), ["a.txt", "dir", "dir/b.txt"])
        XCTAssertEqual(listing.entries[2].size, 5_000)
        XCTAssertFalse(listing.isPartial)
    }

    func testNotATar() async {
        do {
            _ = try await WorkbenchArchiveReader.list(.tar, source: source(Data(repeating: 65, count: 2_048)))
            XCTFail("expected an error")
        } catch {
            XCTAssertTrue(error is WorkbenchArchiveError)
        }
    }

    func testGzipHeaderLengthSkipsOptionalFields() {
        let plain = Data([0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 3, 0xAA])
        XCTAssertEqual(WorkbenchArchiveReader.gzipHeaderLength(plain), 10)
        var namedBytes: [UInt8] = [0x1F, 0x8B, 8, 8, 0, 0, 0, 0, 0, 3]
        namedBytes += Array("a.tar".utf8)
        namedBytes += [0, 0xAA]
        let named = Data(namedBytes)
        XCTAssertEqual(WorkbenchArchiveReader.gzipHeaderLength(named), 16)
        XCTAssertNil(WorkbenchArchiveReader.gzipHeaderLength(Data([0x1F, 0x8B, 8, 8, 0, 0, 0, 0, 0, 3, 0x61])))
    }

    private func deflate(_ data: Data) throws -> Data {
        var output = Data(count: data.count + 1024)
        let written = output.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { input in
                compression_encode_buffer(
                    out.bindMemory(to: UInt8.self).baseAddress!, out.count,
                    input.bindMemory(to: UInt8.self).baseAddress!, input.count,
                    nil, COMPRESSION_ZLIB
                )
            }
        }
        XCTAssertGreaterThan(written, 0)
        return output.prefix(written)
    }
}
#endif
