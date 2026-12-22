//
//  WorkbenchMarkdownBlocks.swift
//  ExcalidrawZ
//
//  Agent 回复的块级 Markdown:标题、段落、列表(有序/无序/任务/嵌套)、引用、代码块、
//  表格、分割线。按行切块,不依赖 UIKit,方便单测;行内样式(粗体、代码、链接)留给
//  WorkbenchMarkdown 处理。回复是流式来的,半截的表格、没闭合的代码块也要能显示。
//

import Foundation

enum WorkbenchMarkdownBlock: Equatable {
    enum ListMarker: Equatable {
        case bullet
        /// "1." / "2)" as typed.
        case number(String)
        case task(done: Bool)
    }

    enum Alignment: Equatable {
        case leading, center, trailing
    }

    case heading(level: Int, text: String)
    /// Lines kept as typed: replies use single newlines as line breaks.
    case paragraph(String)
    case listItem(depth: Int, marker: ListMarker, text: String)
    case quote([WorkbenchMarkdownBlock])
    case code(language: String?, text: String)
    case table(header: [String], alignments: [Alignment], rows: [[String]])
    case rule

    /// Text blocks run together into one selectable text; the rest are views of their own.
    var isText: Bool {
        switch self {
            case .heading, .paragraph, .listItem: true
            default: false
        }
    }
}

extension WorkbenchMarkdownBlock {
    static func parse(_ text: String) -> [WorkbenchMarkdownBlock] {
        var parser = Parser(lines: text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n"))
        return parser.run()
    }

    private struct Parser {
        let lines: [String]
        var index = 0
        var blocks: [WorkbenchMarkdownBlock] = []
        var paragraph: [String] = []
        /// Indents of the open list levels, outermost first.
        var listIndents: [Int] = []

        init(lines: [String]) { self.lines = lines }

        mutating func run() -> [WorkbenchMarkdownBlock] {
            while index < lines.count {
                let line = lines[index]
                let trimmed = line.trimmingCharacters(in: .whitespaces)

                if trimmed.isEmpty {
                    flushParagraph()
                    index += 1
                    continue
                }
                if let fence = Self.fence(trimmed) {
                    flushParagraph()
                    listIndents = []
                    readCode(fence: fence)
                    continue
                }
                if trimmed.hasPrefix(">") {
                    flushParagraph()
                    listIndents = []
                    readQuote()
                    continue
                }
                if case let (level, title)? = Self.heading(trimmed) {
                    flushParagraph()
                    listIndents = []
                    blocks.append(.heading(level: level, text: title))
                    index += 1
                    continue
                }
                if Self.isRule(trimmed) {
                    flushParagraph()
                    listIndents = []
                    blocks.append(.rule)
                    index += 1
                    continue
                }
                if trimmed.contains("|"), index + 1 < lines.count,
                   let alignments = Self.delimiterRow(lines[index + 1]) {
                    let header = Self.cells(trimmed)
                    if header.count == alignments.count {
                        flushParagraph()
                        listIndents = []
                        readTable(header: header, alignments: alignments)
                        continue
                    }
                }
                if case let (indent, marker, body)? = Self.listItem(line) {
                    flushParagraph()
                    blocks.append(.listItem(depth: depth(for: indent), marker: marker, text: body))
                    index += 1
                    continue
                }
                // An indented line right under a list item belongs to that item.
                if paragraph.isEmpty, !listIndents.isEmpty, Self.indent(of: line) > 0,
                   case .listItem(let depth, let marker, let body)? = blocks.last {
                    blocks[blocks.count - 1] = .listItem(depth: depth, marker: marker, text: body + "\n" + trimmed)
                    index += 1
                    continue
                }
                listIndents = []
                paragraph.append(line)
                index += 1
            }
            flushParagraph()
            return blocks
        }

        private mutating func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            blocks.append(.paragraph(paragraph.joined(separator: "\n")))
            paragraph = []
        }

        private mutating func depth(for indent: Int) -> Int {
            while let last = listIndents.last, indent < last { listIndents.removeLast() }
            if listIndents.last.map({ indent > $0 }) ?? true {
                // A small extra indent (1 space) is the same level, not a new one.
                if let last = listIndents.last, indent - last < 2 { return listIndents.count - 1 }
                listIndents.append(indent)
            }
            return listIndents.count - 1
        }

        private mutating func readCode(fence: (marker: String, language: String?)) {
            let openIndent = Self.indent(of: lines[index])
            index += 1
            var body: [String] = []
            while index < lines.count {
                let line = lines[index]
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                index += 1
                if trimmed.hasPrefix(fence.marker), trimmed.allSatisfy({ $0 == fence.marker.first }) { break }
                // Code inside a list item is indented with it; drop that indent.
                var dropped = 0
                body.append(String(line.drop { ch in
                    guard ch == " ", dropped < openIndent else { return false }
                    dropped += 1
                    return true
                }))
            }
            blocks.append(.code(language: fence.language, text: body.joined(separator: "\n")))
        }

        private mutating func readQuote() {
            var inner: [String] = []
            while index < lines.count {
                let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
                guard trimmed.hasPrefix(">") else { break }
                var rest = trimmed.dropFirst()
                if rest.first == " " { rest = rest.dropFirst() }
                inner.append(String(rest))
                index += 1
            }
            blocks.append(.quote(WorkbenchMarkdownBlock.parse(inner.joined(separator: "\n"))))
        }

        private mutating func readTable(header: [String], alignments: [Alignment]) {
            index += 2
            var rows: [[String]] = []
            while index < lines.count {
                let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty, trimmed.contains("|") else { break }
                var row = Self.cells(trimmed)
                if row.count < header.count {
                    row += Array(repeating: "", count: header.count - row.count)
                } else if row.count > header.count {
                    row = Array(row.prefix(header.count))
                }
                rows.append(row)
                index += 1
            }
            blocks.append(.table(header: header, alignments: alignments, rows: rows))
        }

        // MARK: Line kinds

        static func indent(of line: String) -> Int {
            var count = 0
            for ch in line {
                if ch == " " { count += 1 } else if ch == "\t" { count += 4 } else { break }
            }
            return count
        }

        static func fence(_ trimmed: String) -> (marker: String, language: String?)? {
            for ch in ["`", "~"] {
                let run = trimmed.prefix { String($0) == ch }
                guard run.count >= 3 else { continue }
                let info = trimmed.dropFirst(run.count).trimmingCharacters(in: .whitespaces)
                // "```js" opens; a backtick later on the line makes it inline code instead.
                if ch == "`", info.contains("`") { return nil }
                let language = info.split(separator: " ").first.map(String.init)
                return (String(run), language)
            }
            return nil
        }

        static func heading(_ trimmed: String) -> (Int, String)? {
            let hashes = trimmed.prefix { $0 == "#" }
            guard (1...6).contains(hashes.count) else { return nil }
            let rest = trimmed.dropFirst(hashes.count)
            guard rest.isEmpty || rest.first == " " || rest.first == "\t" else { return nil }
            var title = rest.trimmingCharacters(in: .whitespaces)
            // Closing hashes: "## Title ##".
            if let range = title.range(of: #"\s+#+$"#, options: .regularExpression) {
                title.removeSubrange(range)
            } else if title.allSatisfy({ $0 == "#" }) {
                title = ""
            }
            return (hashes.count, title)
        }

        static func isRule(_ trimmed: String) -> Bool {
            let compact = trimmed.filter { $0 != " " }
            guard compact.count >= 3, let first = compact.first, "-*_".contains(first) else { return false }
            return compact.allSatisfy { $0 == first }
        }

        static func listItem(_ line: String) -> (Int, ListMarker, String)? {
            let indent = indent(of: line)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            var marker: ListMarker
            var body: Substring
            if let first = trimmed.first, "-*+".contains(first),
               trimmed.dropFirst().first == " " || trimmed.count == 1 {
                marker = .bullet
                body = trimmed.dropFirst().drop { $0 == " " }
            } else if let range = trimmed.range(of: #"^\d{1,9}[.)](\s+|$)"#, options: .regularExpression) {
                marker = .number(trimmed[range].trimmingCharacters(in: .whitespaces))
                body = trimmed[range.upperBound...]
            } else {
                return nil
            }
            if case .bullet = marker, let range = body.range(of: #"^\[[ xX]\](\s+|$)"#, options: .regularExpression) {
                marker = .task(done: body[range].contains { $0 == "x" || $0 == "X" })
                body = body[range.upperBound...]
            }
            return (indent, marker, String(body))
        }

        /// "| :--- | :-: | --: |": the alignments, or nil when the line isn't one.
        static func delimiterRow(_ line: String) -> [Alignment]? {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.contains("-") else { return nil }
            let parts = cells(trimmed)
            guard !parts.isEmpty, trimmed.contains("|") || parts.count > 1 else { return nil }
            var result: [Alignment] = []
            for part in parts {
                guard part.range(of: #"^:?-+:?$"#, options: .regularExpression) != nil else { return nil }
                switch (part.hasPrefix(":"), part.hasSuffix(":")) {
                    case (true, true): result.append(.center)
                    case (false, true): result.append(.trailing)
                    default: result.append(.leading)
                }
            }
            return result
        }

        /// A row's cells: outer pipes dropped, `\|` and pipes inside `code` kept.
        static func cells(_ trimmed: String) -> [String] {
            var row = Substring(trimmed)
            if row.hasPrefix("|") { row = row.dropFirst() }
            if row.hasSuffix("|"), !row.hasSuffix("\\|") { row = row.dropLast() }
            var result: [String] = []
            var current = ""
            var inCode = false
            var escaped = false
            for ch in row {
                if escaped {
                    current.append(ch == "|" ? "|" : "\\" + String(ch))
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "`" {
                    inCode.toggle()
                    current.append(ch)
                } else if ch == "|", !inCode {
                    result.append(current.trimmingCharacters(in: .whitespaces))
                    current = ""
                } else {
                    current.append(ch)
                }
            }
            if escaped { current.append("\\") }
            result.append(current.trimmingCharacters(in: .whitespaces))
            return result
        }
    }
}
