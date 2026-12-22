//
//  WorkbenchTextView.swift
//  ExcalidrawZ
//
//  对话里可以原生选择的文字:只读、不滚动、按内容定高的 UITextView。Agent 的回复
//  直接用它,长按就是 iOS 的选词(选择柄、拷贝/查询菜单);用户气泡平时是普通文字
//  (长按给菜单),选「选择文本」后换成它并全选,点别处或选区清空就恢复。
//  Markdown 的行内样式(粗体、斜体、行内代码、链接)和标题、列表的排版在这里转成
//  NSAttributedString;块怎么切见 WorkbenchMarkdownBlocks.swift。
//

import SwiftUI
import UIKit

struct WorkbenchTextView: UIViewRepresentable {
    let text: NSAttributedString
    /// What `text` was made from. The view takes new text only when this changes:
    /// attributed strings with dynamic colors never compare equal, and every
    /// reassignment would drop the selection and re-measure the row.
    let source: String
    /// Code keeps its lines (sits in a horizontal scroll view); prose wraps.
    var wraps = true
    /// Narrower than the offer when the text is short, like a bubble.
    var hugs = false
    /// Becomes the selection right away, with the edit menu.
    var selectsAllOnAppear = false
    /// The selection went away (tapped elsewhere, cleared, or another text took over).
    var onSelectionEnd: (() -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WBTextView {
        let view = WBTextView()
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.dataDetectorTypes = []
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.tintColor = UIColor(WB.accent)
        view.linkTextAttributes = [.foregroundColor: UIColor(WB.accentText)]
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.delegate = context.coordinator
        view.attributedText = text
        context.coordinator.source = source
        view.selectsAllWhenShown = selectsAllOnAppear
        return view
    }

    func updateUIView(_ view: WBTextView, context: Context) {
        apply(to: view, context: context)
        context.coordinator.onSelectionEnd = onSelectionEnd
        // A tapped link goes where SwiftUI's openURL sends it: the transcript opens a folder's
        // file the Agent named ("output/a.pptx") in a tab.
        context.coordinator.openURL = context.environment.openURL
        view.onResign = onSelectionEnd
    }

    private func apply(to view: WBTextView, context: Context) {
        guard context.coordinator.source != source else { return }
        context.coordinator.source = source
        context.coordinator.sizes = [:]
        view.attributedText = text
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView view: WBTextView, context: Context) -> CGSize? {
        apply(to: view, context: context)
        let key = proposal.width.map { $0.isFinite ? $0.rounded() : -1 } ?? -1
        if let cached = context.coordinator.sizes[key] { return cached }
        let natural = text.boundingRect(
            with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            context: nil
        )
        let naturalWidth = ceil(natural.width) + 2
        var width: CGFloat
        if !wraps {
            width = naturalWidth
        } else if let offered = proposal.width, offered.isFinite {
            width = hugs ? min(offered, naturalWidth) : offered
        } else {
            width = naturalWidth
        }
        width = max(width, 1)
        let height = view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        let size = CGSize(width: width, height: ceil(height))
        context.coordinator.sizes[key] = size
        return size
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var source = ""
        /// Measured sizes by offered width, so a selection or a menu never re-measures.
        var sizes: [CGFloat: CGSize] = [:]
        var onSelectionEnd: (() -> Void)?
        var openURL: OpenURLAction?
        private var hadSelection = false

        @available(iOS 17.0, *)
        func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction) -> UIAction? {
            guard case .link(let url) = textItem.content, let openURL else { return defaultAction }
            return UIAction { _ in openURL(url) }
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            if textView.selectedRange.length > 0 {
                hadSelection = true
            } else if hadSelection {
                hadSelection = false
                onSelectionEnd?()
            }
        }
    }
}

/// Reports losing first responder (the selection disappears with it) and can select
/// everything once it is on screen. It takes the selection only from a touch on it:
/// when another text gives up its selection, UIKit would otherwise hand first
/// responder (and a selection) to the next text view in the transcript.
final class WBTextView: UITextView {
    var selectsAllWhenShown = false
    var onResign: (() -> Void)?

    /// The text view holding the selection, cleared by a tap elsewhere in the transcript.
    static weak var selecting: WBTextView?

    private var lastTouch = Date.distantPast
    private var allowsProgrammaticFocus = false

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        if hit != nil, event?.type == .touches { lastTouch = Date() }
        return hit
    }

    override var canBecomeFocused: Bool { false }

    override func becomeFirstResponder() -> Bool {
        guard allowsProgrammaticFocus || Date().timeIntervalSince(lastTouch) < 1.5 else { return false }
        let became = super.becomeFirstResponder()
        if became { Self.selecting = self }
        return became
    }

    /// A tap outside the selected text: the selection goes, nothing else takes it.
    static func clearSelection() {
        guard let view = selecting else { return }
        view.selectedRange = NSRange(location: 0, length: 0)
        _ = view.resignFirstResponder()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil, selectsAllWhenShown else { return }
        selectsAllWhenShown = false
        DispatchQueue.main.async { [weak self] in self?.selectEverything() }
    }

    private func selectEverything() {
        allowsProgrammaticFocus = true
        defer { allowsProgrammaticFocus = false }
        guard becomeFirstResponder() else { return }
        selectedRange = NSRange(location: 0, length: attributedText.length)
        // The menu a long-press selection would show (Copy, Look Up, …).
        if let menu = interactions.compactMap({ $0 as? UIEditMenuInteraction }).first {
            let configuration = UIEditMenuConfiguration(identifier: nil, sourcePoint: CGPoint(x: bounds.midX, y: bounds.minY))
            menu.presentEditMenu(with: configuration)
        }
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            if Self.selecting === self { Self.selecting = nil }
            onResign?()
        }
        return resigned
    }
}

// MARK: - Markdown

enum WorkbenchMarkdown {
    static let bodySize: CGFloat = 15

    /// Inline Markdown (bold, italic, code, links); lines kept as typed.
    static func inlineMarkdown(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }

    /// Inline Markdown already parsed, in the given font and color.
    static func inline(
        _ markdown: AttributedString,
        font base: UIFont,
        color: UIColor,
        paragraph: NSParagraphStyle
    ) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for run in markdown.runs {
            let piece = String(markdown[run.range].characters)
            var font = base
            var attributes: [NSAttributedString.Key: Any] = [
                .foregroundColor: color,
                .paragraphStyle: paragraph,
            ]
            if let intent = run.inlinePresentationIntent {
                if intent.contains(.code) {
                    font = UIFont.monospacedSystemFont(ofSize: base.pointSize - 1.5, weight: .regular)
                    attributes[.backgroundColor] = UIColor(WB.codeBlock)
                }
                var traits: UIFontDescriptor.SymbolicTraits = []
                if intent.contains(.stronglyEmphasized) { traits.insert(.traitBold) }
                if !traits.isEmpty, let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(traits)) {
                    font = UIFont(descriptor: descriptor, size: font.pointSize)
                }
                if intent.contains(.emphasized) { font = slanted(font) }
                if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            }
            if let link = run.link { attributes[.link] = link }
            attributes[.font] = font
            result.append(NSAttributedString(string: piece, attributes: attributes))
        }
        return result
    }

    /// Italic as a slanted font. Chinese fonts have no italic face, and the text view
    /// doesn't draw `.obliqueness`; the slant goes into the font and its Chinese fallback.
    static func slanted(_ font: UIFont) -> UIFont {
        let skew = CGAffineTransform(a: 1, b: 0, c: 0.2, d: 1, tx: 0, ty: 0)
        var chinese = UIFontDescriptor(fontAttributes: [.family: "PingFang SC"])
        let bold = font.fontDescriptor.symbolicTraits.contains(.traitBold)
        if bold, let descriptor = chinese.withSymbolicTraits(.traitBold) { chinese = descriptor }
        let descriptor = font.fontDescriptor.addingAttributes([
            .matrix: skew,
            .cascadeList: [chinese.addingAttributes([.matrix: skew])],
        ])
        return UIFont(descriptor: descriptor, size: font.pointSize)
    }

    /// Headings, paragraphs and list items as one text: sizes for headings, hanging
    /// indents for list items, space between blocks.
    static func blocks(_ blocks: [WorkbenchMarkdownBlock], color: UIColor = UIColor(WB.text)) -> NSAttributedString {
        let result = NSMutableAttributedString()
        var previous: WorkbenchMarkdownBlock?
        for block in blocks {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 3
            paragraph.paragraphSpacingBefore = spacing(before: block, after: previous)
            let piece: NSAttributedString
            switch block {
                case .heading(let level, let text):
                    piece = inline(inlineMarkdown(lineBreaks(text)), font: headingFont(level), color: color, paragraph: paragraph)
                case .paragraph(let text):
                    piece = inline(inlineMarkdown(lineBreaks(text)), font: .systemFont(ofSize: bodySize), color: color, paragraph: paragraph)
                case .listItem(let depth, let marker, let text):
                    piece = listItem(depth: depth, marker: marker, text: text, color: color, paragraph: paragraph)
                default:
                    continue
            }
            if previous != nil {
                result.append(NSAttributedString(string: "\n", attributes: [
                    .font: UIFont.systemFont(ofSize: bodySize),
                    .paragraphStyle: result.attribute(.paragraphStyle, at: result.length - 1, effectiveRange: nil) ?? paragraph,
                ]))
            }
            result.append(piece)
            previous = block
        }
        return result
    }

    /// Line breaks inside a block without starting a new paragraph (no space before).
    private static func lineBreaks(_ text: String) -> String {
        text.replacingOccurrences(of: "\n", with: "\u{2028}")
    }

    private static func spacing(before block: WorkbenchMarkdownBlock, after previous: WorkbenchMarkdownBlock?) -> CGFloat {
        guard let previous else { return 0 }
        switch (block, previous) {
            case (.heading, _): return 14
            case (_, .heading): return 6
            case (.listItem, .listItem): return 4
            default: return 10
        }
    }

    static func headingFont(_ level: Int) -> UIFont {
        switch level {
            case 1: .systemFont(ofSize: 21, weight: .bold)
            case 2: .systemFont(ofSize: 18.5, weight: .bold)
            case 3: .systemFont(ofSize: 16.5, weight: .bold)
            default: .systemFont(ofSize: bodySize, weight: .semibold)
        }
    }

    private static func listItem(
        depth: Int,
        marker: WorkbenchMarkdownBlock.ListMarker,
        text: String,
        color: UIColor,
        paragraph: NSMutableParagraphStyle
    ) -> NSAttributedString {
        let font = UIFont.systemFont(ofSize: bodySize)
        var markerText: String
        var markerColor = UIColor(WB.text2)
        var markerFont = font
        switch marker {
            case .bullet:
                markerText = ["•", "◦", "▪︎"][depth % 3]
                markerFont = .systemFont(ofSize: bodySize, weight: .bold)
            case .number(let number):
                markerText = number
                markerFont = .monospacedDigitSystemFont(ofSize: bodySize, weight: .regular)
            case .task(let done):
                markerText = done ? "☑︎" : "☐"
                if done { markerColor = UIColor(WB.accent) }
        }
        let markerWidth = max(18, ceil((markerText as NSString).size(withAttributes: [.font: markerFont]).width) + 8)
        let start = CGFloat(min(depth, 6)) * 20 + 4
        paragraph.firstLineHeadIndent = start
        paragraph.headIndent = start + markerWidth
        paragraph.tabStops = [NSTextTab(textAlignment: .left, location: start + markerWidth)]
        paragraph.defaultTabInterval = 20
        let result = NSMutableAttributedString(string: markerText + "\t", attributes: [
            .font: markerFont,
            .foregroundColor: markerColor,
            .paragraphStyle: paragraph,
        ])
        result.append(inline(inlineMarkdown(lineBreaks(text)), font: font, color: color, paragraph: paragraph))
        return result
    }

    static func tableCell(_ text: String, isHeader: Bool, alignment: WorkbenchMarkdownBlock.Alignment) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 2
        paragraph.alignment = switch alignment {
            case .leading: .natural
            case .center: .center
            case .trailing: .right
        }
        // Models break lines inside cells with <br>.
        let lines = text.replacingOccurrences(of: #"<br\s*/?>"#, with: "\u{2028}", options: [.regularExpression, .caseInsensitive])
        return inline(
            inlineMarkdown(lines),
            font: .systemFont(ofSize: 14, weight: isHeader ? .semibold : .regular),
            color: UIColor(WB.text),
            paragraph: paragraph
        )
    }

    /// Width on one line (longest line when it has breaks), as the text view measures it.
    static func naturalWidth(_ text: NSAttributedString) -> CGFloat {
        let rect = text.boundingRect(
            with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            context: nil
        )
        return ceil(rect.width) + 2
    }

    static func plain(_ text: String, size: CGFloat = 15) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .font: UIFont.systemFont(ofSize: size),
            .foregroundColor: UIColor(WB.text),
        ])
    }

    static func code(_ text: String) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byClipping
        return NSAttributedString(string: text, attributes: [
            .font: UIFont.monospacedSystemFont(ofSize: 12.5, weight: .regular),
            .foregroundColor: UIColor(WB.text),
            .paragraphStyle: paragraph,
        ])
    }
}
