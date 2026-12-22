#if os(iOS)
import XCTest
import CoreText
@testable import ExcalidrawZ

/// Agent replies as Markdown: how a reply is cut into blocks, and table column widths.
final class WorkbenchMarkdownTests: XCTestCase {
    typealias Block = WorkbenchMarkdownBlock

    func testTableFromTheScreenshot() {
        let reply = """
        同时,「直连测试改名」的当前内容也变了:

        | 文件 | 大小 |
        |---|---|
        | hello.md | 48 B |
        | 冒烟.md | 7 B |
        | 锁测试3.md | 6 B |

        前两轮写入的 `锁测试.md` 也已消失。
        """
        XCTAssertEqual(Block.parse(reply), [
            .paragraph("同时,「直连测试改名」的当前内容也变了:"),
            .table(header: ["文件", "大小"], alignments: [.leading, .leading], rows: [
                ["hello.md", "48 B"],
                ["冒烟.md", "7 B"],
                ["锁测试3.md", "6 B"],
            ]),
            .paragraph("前两轮写入的 `锁测试.md` 也已消失。"),
        ])
    }

    func testTableAlignmentsPipesAndShortRows() {
        let blocks = Block.parse("""
        a | b | c
        :-- | :-: | --:
        `x|y` | a \\| b
        1 | 2 | 3 | 4
        after
        """)
        XCTAssertEqual(blocks, [
            .table(header: ["a", "b", "c"], alignments: [.leading, .center, .trailing], rows: [
                ["`x|y`", "a | b", ""],
                ["1", "2", "3"],
            ]),
            .paragraph("after"),
        ])
    }

    func testHalfStreamedTableIsTextUntilTheDelimiterRow() {
        XCTAssertEqual(Block.parse("| 文件 | 大小 |"), [.paragraph("| 文件 | 大小 |")])
        XCTAssertEqual(Block.parse("| 文件 | 大小 |\n|---|---|"), [
            .table(header: ["文件", "大小"], alignments: [.leading, .leading], rows: []),
        ])
    }

    func testHeadingsParagraphsAndRules() {
        XCTAssertEqual(Block.parse("# One\n## Two ##\n####### not\nline 1\nline 2\n\n---\n#tag"), [
            .heading(level: 1, text: "One"),
            .heading(level: 2, text: "Two"),
            .paragraph("####### not\nline 1\nline 2"),
            .rule,
            .paragraph("#tag"),
        ])
    }

    func testLists() {
        let blocks = Block.parse("""
        1. first
           more of first
        2) second
           - nested
             - deeper
           - [x] done
           - [ ] todo
        * back out
        """)
        XCTAssertEqual(blocks, [
            .listItem(depth: 0, marker: .number("1."), text: "first\nmore of first"),
            .listItem(depth: 0, marker: .number("2)"), text: "second"),
            .listItem(depth: 1, marker: .bullet, text: "nested"),
            .listItem(depth: 2, marker: .bullet, text: "deeper"),
            .listItem(depth: 1, marker: .task(done: true), text: "done"),
            .listItem(depth: 1, marker: .task(done: false), text: "todo"),
            .listItem(depth: 0, marker: .bullet, text: "back out"),
        ])
    }

    func testCodeFencesQuotesAndUnclosedCode() {
        let blocks = Block.parse("""
        > **注意**
        > - 一
        ```swift
        let a = "```inline```"
          indented
        ```
        - item
          ```
          inside
          ```
        ~~~
        streaming
        """)
        XCTAssertEqual(blocks, [
            .quote([.paragraph("**注意**"), .listItem(depth: 0, marker: .bullet, text: "一")]),
            .code(language: "swift", text: "let a = \"```inline```\"\n  indented"),
            .listItem(depth: 0, marker: .bullet, text: "item"),
            .code(language: nil, text: "inside"),
            .code(language: nil, text: "streaming"),
        ])
    }

    func testBlocksRenderAsOneText() {
        let text = WorkbenchMarkdown.blocks([
            .heading(level: 2, text: "标题"),
            .paragraph("一行\n**两行**"),
            .listItem(depth: 1, marker: .number("3."), text: "项"),
        ])
        XCTAssertEqual(text.string, "标题\n一行\u{2028}两行\n3.\t项")
    }

    func testItalicSlantsChineseToo() {
        for source in ["这是*斜体文字*，", "这是 _斜体文字_ ，", "这是***粗斜体***。"] {
            let text = WorkbenchMarkdown.blocks([.paragraph(source)])
            let start = (text.string as NSString).range(of: "斜体").location
            XCTAssertNotEqual(start, NSNotFound, source)
            let font = text.attribute(.font, at: start, effectiveRange: nil) as? UIFont
            XCTAssertEqual(font.map { CTFontGetMatrix($0 as CTFont).c }, 0.2, source)
        }
    }

    @MainActor
    func testTableColumnsShrinkWidestFirst() {
        // Fits: unchanged.
        XCTAssertEqual(WorkbenchMarkdownTable.fitted([100, 200], into: 400), [100, 200])
        // 100 too wide: the widest column gives it up.
        XCTAssertEqual(WorkbenchMarkdownTable.fitted([100, 340, 60], into: 400), [100, 240, 60])
        // Two wide columns share the cut.
        XCTAssertEqual(WorkbenchMarkdownTable.fitted([300, 300, 60], into: 460), [200, 200, 60])
        // Never below the minimum; the rest scrolls.
        XCTAssertEqual(WorkbenchMarkdownTable.fitted([300, 300, 300], into: 200), [90, 90, 90])
    }
}
#endif
