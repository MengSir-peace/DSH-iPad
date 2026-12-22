//
//  WorkbenchPptxRepairTests.swift
//  ExcalidrawZTests
//

import XCTest
@testable import ExcalidrawZ

final class WorkbenchPptxRepairTests: XCTestCase {
    private let rels = """
    <?xml version="1.0"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\
    <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slideMaster" Target="slideMasters/slideMaster1.xml"/>\
    <Relationship Id="rId8" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/notesMaster" Target="notesMasters/notesMaster1.xml"/></Relationships>
    """
    private let presentation = """
    <p:presentation xmlns:p="p" xmlns:r="r"><p:sldMasterIdLst><p:sldMasterId id="2147483648" r:id="rId1"/></p:sldMasterIdLst>\
    <p:sldIdLst><p:sldId id="256" r:id="rId7"/></p:sldIdLst></p:presentation>
    """

    /// A stored (uncompressed) zip of the given entries, as any zip writer would make it.
    private func zip(_ files: [(String, String)]) -> Data {
        let entries = files.map { (name: Data($0.0.utf8), body: Data($0.1.utf8)) }
        var out = Data(), central = Data()
        func le16(_ v: Int, _ d: inout Data) { d.append(contentsOf: [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF)]) }
        func le32(_ v: UInt32, _ d: inout Data) { d.append(contentsOf: [0, 8, 16, 24].map { UInt8(v >> UInt32($0) & 0xFF) }) }
        for entry in entries {
            let offset = out.count, crc = ZipEntries.crc32(entry.body)
            le32(0x0403_4b50, &out); le16(20, &out); le16(0, &out); le16(0, &out); le16(0, &out); le16(0, &out)
            le32(crc, &out); le32(UInt32(entry.body.count), &out); le32(UInt32(entry.body.count), &out)
            le16(entry.name.count, &out); le16(0, &out); out.append(entry.name); out.append(entry.body)
            le32(0x0201_4b50, &central); le16(20, &central); le16(20, &central); le16(0, &central); le16(0, &central)
            le16(0, &central); le16(0, &central); le32(crc, &central); le32(UInt32(entry.body.count), &central)
            le32(UInt32(entry.body.count), &central); le16(entry.name.count, &central); le16(0, &central); le16(0, &central)
            le16(0, &central); le16(0, &central); le32(0, &central); le32(UInt32(offset), &central); central.append(entry.name)
        }
        let start = out.count
        out.append(central)
        le32(0x0605_4b50, &out); le16(0, &out); le16(0, &out); le16(entries.count, &out); le16(entries.count, &out)
        le32(UInt32(central.count), &out); le32(UInt32(start), &out); le16(0, &out)
        return out
    }

    func testTheCrcIsTheStandardOne() {
        XCTAssertEqual(ZipEntries.crc32(Data("123456789".utf8)), 0xCBF4_3926)
    }

    func testADeckWithAnUnlistedNotesMasterGetsItListed() throws {
        let deck = zip([("ppt/presentation.xml", presentation), ("ppt/_rels/presentation.xml.rels", rels), ("ppt/slides/slide1.xml", "<p:sld/>")])
        let fixed = try XCTUnwrap(WorkbenchPptxRepair.repaired(deck))
        let entries = try XCTUnwrap(ZipEntries(fixed))
        let text = try XCTUnwrap(entries.text("ppt/presentation.xml"))
        XCTAssertTrue(text.contains("</p:sldMasterIdLst><p:notesMasterIdLst><p:notesMasterId r:id=\"rId8\"/></p:notesMasterIdLst><p:sldIdLst>"))
        XCTAssertEqual(entries.text("ppt/slides/slide1.xml"), "<p:sld/>")
        XCTAssertEqual(entries.entries.map(\.name), ["ppt/presentation.xml", "ppt/_rels/presentation.xml.rels", "ppt/slides/slide1.xml"])
    }

    func testADeckThatListsItsNotesMasterOrHasNoneIsLeftAlone() {
        let listed = presentation.replacingOccurrences(of: "</p:sldMasterIdLst>", with: "</p:sldMasterIdLst><p:notesMasterIdLst><p:notesMasterId r:id=\"rId8\"/></p:notesMasterIdLst>")
        XCTAssertNil(WorkbenchPptxRepair.repaired(zip([("ppt/presentation.xml", listed), ("ppt/_rels/presentation.xml.rels", rels)])))
        let noNotes = rels.replacingOccurrences(of: "/notesMaster\"", with: "/theme\"")
        XCTAssertNil(WorkbenchPptxRepair.repaired(zip([("ppt/presentation.xml", presentation), ("ppt/_rels/presentation.xml.rels", noNotes)])))
        XCTAssertNil(WorkbenchPptxRepair.repaired(Data("not a zip".utf8)))
    }
}
