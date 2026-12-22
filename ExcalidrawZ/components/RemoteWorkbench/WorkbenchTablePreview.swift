//
//  WorkbenchTablePreview.swift
//  ExcalidrawZ
//
//  CSV / TSV as a grid: RFC 4180 parsing (quoted fields, doubled quotes, newlines
//  inside quotes, CRLF, BOM), delimiter detection, a pinned header row, and a
//  switch to the raw text.
//

import Foundation

struct WorkbenchTable {
    var rows: [[String]]
    var columnCount: Int
    /// Parsing stopped at the row limit.
    var isCut: Bool
    var delimiter: Character

    /// `requested` is only a hint for `.csv`: files from other locales use `;`, `|` or tabs.
    static func parse(_ text: String, delimiter requested: Character, maxRows: Int) -> WorkbenchTable {
        let bytes = Array(text.utf8)
        let delimiter = requested == "," ? sniffDelimiter(bytes) : requested
        guard let delimiterByte = delimiter.asciiValue else {
            return WorkbenchTable(rows: [], columnCount: 0, isCut: false, delimiter: delimiter)
        }
        var rows: [[String]] = []
        var row: [String] = []
        var field: [UInt8] = []
        var inQuotes = false
        var cut = false
        var index = bytes.startIndex
        // A byte order mark would end up inside the first header cell.
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF { index = 3 }

        func endField() {
            row.append(String(decoding: field, as: UTF8.self))
            field.removeAll(keepingCapacity: true)
        }
        func endRow() {
            endField()
            // Blank lines are not rows.
            if !(row.count == 1 && row[0].isEmpty) { rows.append(row) }
            row = []
        }

        while index < bytes.endIndex {
            let byte = bytes[index]
            if inQuotes {
                if byte == 0x22 {
                    if index + 1 < bytes.endIndex, bytes[index + 1] == 0x22 {
                        field.append(0x22)
                        index += 2
                        continue
                    }
                    inQuotes = false
                } else {
                    field.append(byte)
                }
            } else if byte == 0x22, field.isEmpty {
                inQuotes = true
            } else if byte == delimiterByte {
                endField()
            } else if byte == 0x0A {
                endRow()
            } else if byte == 0x0D {
                endRow()
                if index + 1 < bytes.endIndex, bytes[index + 1] == 0x0A { index += 1 }
            } else {
                field.append(byte)
            }
            index += 1
            if rows.count >= maxRows {
                cut = index < bytes.endIndex
                break
            }
        }
        if !cut, !field.isEmpty || !row.isEmpty { endRow() }
        return WorkbenchTable(
            rows: rows,
            columnCount: rows.reduce(0) { max($0, $1.count) },
            isCut: cut,
            delimiter: delimiter
        )
    }

    /// The candidate that appears most often in the first line outside quotes.
    static func sniffDelimiter(_ bytes: [UInt8]) -> Character {
        let candidates: [(UInt8, Character)] = [(0x2C, ","), (0x3B, ";"), (0x09, "\t"), (0x7C, "|")]
        var counts = [Int](repeating: 0, count: candidates.count)
        var inQuotes = false
        for byte in bytes.prefix(4096) {
            if byte == 0x22 { inQuotes.toggle(); continue }
            if inQuotes { continue }
            if byte == 0x0A || byte == 0x0D { break }
            if let slot = candidates.firstIndex(where: { $0.0 == byte }) { counts[slot] += 1 }
        }
        guard let best = counts.indices.max(by: { counts[$0] < counts[$1] }), counts[best] > 0 else { return "," }
        return candidates[best].1
    }

    /// Column widths from the first rows (monospace-ish estimate), clamped so one long
    /// cell cannot take the screen.
    func columnWidths(sample: Int = 200) -> [CGFloat] {
        (0..<columnCount).map { column in
            var longest = 0
            for row in rows.prefix(sample) where column < row.count {
                longest = max(longest, row[column].count)
            }
            return min(max(CGFloat(longest) * 7.6 + 28, 72), 360)
        }
    }
}

import SwiftUI

struct WorkbenchTableView: View {
    let table: WorkbenchTable
    let text: String
    let truncated: Bool
    @State private var showsSource = false

    var body: some View {
        VStack(spacing: 0) {
            WorkbenchModeBar(showsSource: $showsSource, detail: detail)
            if showsSource {
                WorkbenchCodeView(text: text, truncated: truncated, language: nil)
            } else {
                if truncated {
                    WorkbenchBanner(text: String(localizable: .workbenchTableCut(WorkbenchFileKind.tableMaxRows.formatted())))
                }
                WorkbenchTableGrid(table: table)
            }
        }
    }

    private var detail: String {
        String(localizable: .workbenchTableSummary(table.rows.count.formatted(), table.columnCount.formatted()))
    }
}

private struct WorkbenchTableGrid: View {
    let table: WorkbenchTable
    private let widths: [CGFloat]
    private let numberWidth: CGFloat

    init(table: WorkbenchTable) {
        self.table = table
        widths = table.columnWidths()
        numberWidth = CGFloat(String(table.rows.count).count) * 8 + 24
    }

    var body: some View {
        ScrollView(.horizontal) {
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    Section {
                        ForEach(1..<max(table.rows.count, 1), id: \.self) { index in
                            rowView(index, cells: table.rows[index], isHeader: false)
                                .background(index.isMultiple(of: 2) ? WB.sunken : Color.clear)
                        }
                    } header: {
                        if let header = table.rows.first {
                            rowView(0, cells: header, isHeader: true)
                                .background(WB.chip)
                                .overlay(alignment: .bottom) { Rectangle().fill(WB.hairline).frame(height: 1) }
                        }
                    }
                }
                .frame(width: numberWidth + widths.reduce(0, +), alignment: .leading)
            }
        }
    }

    private func rowView(_ index: Int, cells: [String], isHeader: Bool) -> some View {
        HStack(spacing: 0) {
            Text(verbatim: isHeader ? "" : String(index))
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(WB.icon)
                .frame(width: numberWidth, alignment: .trailing)
                .padding(.trailing, 8)
            ForEach(0..<widths.count, id: \.self) { column in
                Text(verbatim: column < cells.count ? cells[column] : "")
                    .font(.system(size: 13, weight: isHeader ? .semibold : .regular))
                    .foregroundStyle(isHeader ? WB.text : WB.text2)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.horizontal, 10)
                    .frame(width: widths[column], alignment: .leading)
                    .overlay(alignment: .trailing) { Rectangle().fill(WB.hairline).frame(width: 1) }
            }
        }
        .frame(height: 30)
    }
}

/// "Preview | Source" switch above a rendered file (grid, SVG, HTML), with a short
/// summary on the left.
struct WorkbenchModeBar: View {
    @Binding var showsSource: Bool
    var detail: String

    var body: some View {
        HStack(spacing: 12) {
            Text(detail)
                .font(.system(size: 13))
                .foregroundStyle(WB.text2)
                .lineLimit(1)
            Spacer(minLength: 8)
            Picker("", selection: $showsSource) {
                Text(localizable: .workbenchModePreview).tag(false)
                Text(localizable: .workbenchModeSource).tag(true)
            }
            .pickerStyle(.segmented)
            .frame(width: 180)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 44)
        .background(WB.sunken)
        .overlay(alignment: .bottom) { Rectangle().fill(WB.hairline).frame(height: 1) }
    }
}
