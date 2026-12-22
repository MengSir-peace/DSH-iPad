//
//  WorkbenchCodeTextView.swift
//  ExcalidrawZ
//
//  The code viewer. A SwiftUI `Text` lays out its whole string at once, which is what
//  made big files slow; this is a TextKit 1 `UITextView` with non-contiguous layout
//  (only what is on screen gets laid out), the way code-editor components on iOS do it,
//  plus a fixed line-number gutter drawn only for the visible lines, the system's Find
//  bar, selection and copy, and highlighting that arrives after the plain text is
//  already on screen and is swapped in without moving the scroll position.
//

import SwiftUI
import UIKit

/// Highlighted text together with the source it was made from, so a result that
/// arrives after the file changed can be told apart and ignored.
struct WorkbenchHighlight {
    let source: String
    let attributed: NSAttributedString
}

final class WorkbenchCodeHandle {
    weak var container: WorkbenchCodeContainer?

    func presentFind() { container?.presentFind() }
}

struct WorkbenchCodeTextView: UIViewRepresentable {
    let text: String
    let highlight: WorkbenchHighlight?
    let handle: WorkbenchCodeHandle
    /// What assistive technology announces for a file too big to expose line by line.
    var accessibilitySummary = ""

    func makeUIView(context: Context) -> WorkbenchCodeContainer {
        let container = WorkbenchCodeContainer()
        handle.container = container
        return container
    }

    func updateUIView(_ container: WorkbenchCodeContainer, context: Context) {
        handle.container = container
        container.apply(text: text, highlight: highlight, summary: accessibilitySummary)
    }
}

final class WorkbenchCodeContainer: UIView, UITextViewDelegate {
    static let maxLineCharacters = 8_000

    private let textView: UITextView
    private let gutter = WorkbenchGutterView()
    private let font: UIFont
    private let paragraph = NSMutableParagraphStyle()
    private let lineHeight: CGFloat
    private let charWidth: CGFloat
    private let verticalInset: CGFloat = 12

    private var refreshLink: CADisplayLink?
    private var refreshFrames = 0
    private var appliedText: String?
    private var appliedHighlight: NSAttributedString?
    private var gutterWidth: CGFloat = 44
    /// UTF-16 offset where each line starts, for turning a layout position into a line number.
    private var lineStarts: [Int] = [0]
    private var endsWithNewline = false

    override init(frame: CGRect) {
        // A TextKit 1 stack with non-contiguous layout: only what is on screen gets laid out.
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        layoutManager.allowsNonContiguousLayout = true
        let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = true
        container.lineBreakMode = .byCharWrapping
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        textView = UITextView(frame: .zero, textContainer: container)

        let monoFont = UIFont.monospacedSystemFont(ofSize: WorkbenchHighlighter.fontSize, weight: .regular)
        font = monoFont
        lineHeight = ceil(monoFont.lineHeight)
        charWidth = ("0" as NSString).size(withAttributes: [.font: monoFont]).width
        super.init(frame: frame)

        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        paragraph.lineBreakMode = .byCharWrapping
        paragraph.defaultTabInterval = charWidth * 4

        textView.isEditable = false
        textView.isSelectable = true
        textView.backgroundColor = .clear
        textView.delegate = self
        textView.textContainerInset = UIEdgeInsets(top: verticalInset, left: 10, bottom: verticalInset, right: 16)
        textView.alwaysBounceVertical = true
        textView.dataDetectorTypes = []
        textView.isFindInteractionEnabled = true
        addSubview(textView)

        gutter.font = font
        gutter.lineHeight = lineHeight
        gutter.isOpaque = false
        gutter.backgroundColor = UIColor(WB.sunken)
        gutter.isAccessibilityElement = false
        gutter.linePositions = { [weak self] in self?.visibleLinePositions() ?? [] }
        addSubview(gutter)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func presentFind() {
        textView.becomeFirstResponder()
        textView.findInteraction?.presentFindNavigator(showingReplace: false)
    }

    // MARK: - Content

    /// Above this size the text view is hidden from accessibility and the container stands
    /// in as one element: UIKit builds the accessibility value of a highlighted text view
    /// (one attribute run per token) eagerly, and for a few hundred KB that blocks the main
    /// thread for minutes whenever VoiceOver or UI testing asks for the hierarchy.
    static let accessibilityTextLimit = 48 * 1024

    func apply(text: String, highlight: WorkbenchHighlight?, summary: String) {
        if appliedText != text {
            let large = text.utf8.count > Self.accessibilityTextLimit
            textView.isAccessibilityElement = !large
            isAccessibilityElement = large
            accessibilityTraits = .staticText
            accessibilityLabel = summary
            appliedText = text
            appliedHighlight = nil
            indexLines(of: text)
            textView.textStorage.setAttributedString(plain(text))
            textView.setContentOffset(CGPoint(x: 0, y: -textView.adjustedContentInset.top), animated: false)
            updateGutterWidth(lines: lineStarts.count)
            gutter.setNeedsDisplay()
            refreshGutterForAWhile()
        }
        // Swapped in place, so the scroll position and selection survive the recoloring.
        if let highlight, highlight.source == text, appliedHighlight !== highlight.attributed {
            appliedHighlight = highlight.attributed
            let styled = NSMutableAttributedString(attributedString: highlight.attributed)
            styled.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: styled.length))
            let storage = textView.textStorage
            storage.beginEditing()
            storage.setAttributedString(styled)
            storage.endEditing()
            refreshGutterForAWhile()
        }
    }

    private func plain(_ text: String) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .font: font,
            .foregroundColor: UIColor(WB.text),
            .paragraphStyle: paragraph,
        ])
    }

    private func indexLines(of text: String) {
        var starts = [0]
        var offset = 0
        for unit in text.utf16 {
            offset += 1
            if unit == 0x0A { starts.append(offset) }
        }
        lineStarts = starts
        endsWithNewline = text.utf16.last == 0x0A
    }

    /// Number of lines (what the header shows).
    static func measure(_ text: String) -> (lines: Int, columns: Int) {
        var lines = 1
        var widest = 0
        var run = 0
        for scalar in text.unicodeScalars {
            if scalar == "\n" {
                lines += 1
                widest = max(widest, run)
                run = 0
            } else {
                run += 1
            }
        }
        return (lines, max(widest, run))
    }

    private func updateGutterWidth(lines: Int) {
        let digits = max(3, String(lines).count)
        let width = ceil(CGFloat(digits) * charWidth) + 24
        if width != gutterWidth {
            gutterWidth = width
            setNeedsLayout()
        }
    }

    /// The numbers to draw and where, in the gutter's coordinates. A wrapped line is
    /// several visual lines but has one number, at its first.
    private func visibleLinePositions() -> [(number: Int, y: CGFloat)] {
        let layoutManager = textView.layoutManager
        let container = textView.textContainer
        let inset = textView.textContainerInset
        let offsetY = textView.contentOffset.y
        var result: [(number: Int, y: CGFloat)] = []
        let visible = CGRect(x: 0, y: offsetY - inset.top, width: max(container.size.width, 1), height: bounds.height)
        // Settle what is on screen first: right after a width change the fragments are stale.
        layoutManager.ensureLayout(forBoundingRect: visible, in: container)
        let glyphRange = layoutManager.glyphRange(forBoundingRect: visible, in: container)
        let nsText = textView.textStorage.string as NSString
        layoutManager.enumerateLineFragments(forGlyphRange: glyphRange) { rect, _, _, fragmentGlyphs, _ in
            let location = layoutManager.characterIndexForGlyph(at: fragmentGlyphs.location)
            guard location == 0 || nsText.character(at: location - 1) == 0x0A else { return }
            result.append((self.lineNumber(at: location), rect.minY + inset.top - offsetY))
        }
        // The empty line after a trailing newline has no glyphs, only an "extra" fragment.
        if endsWithNewline, layoutManager.extraLineFragmentRect != .zero {
            let y = layoutManager.extraLineFragmentRect.minY + inset.top - offsetY
            if y < bounds.height, y > -lineHeight { result.append((lineStarts.count, y)) }
        }
        return result
    }

    private func lineNumber(at location: Int) -> Int {
        var low = 0
        var high = lineStarts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if lineStarts[mid] <= location { low = mid } else { high = mid - 1 }
        }
        return low + 1
    }

    // MARK: - Layout and scrolling

    override func layoutSubviews() {
        super.layoutSubviews()
        gutter.frame = CGRect(x: 0, y: 0, width: gutterWidth, height: bounds.height)
        textView.frame = CGRect(x: gutterWidth, y: 0, width: max(0, bounds.width - gutterWidth), height: bounds.height)
        gutter.setNeedsDisplay()
        refreshGutterForAWhile()
    }

    /// UITextView owns its layout manager's delegate, so there is no "layout finished"
    /// callback to hook. The numbers follow the layout, which settles over the frames after
    /// a new text, a new width or a recoloring; redraw them for a short while after each.
    private func refreshGutterForAWhile() {
        refreshFrames = 120
        guard refreshLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(refreshTick))
        link.add(to: .main, forMode: .common)
        refreshLink = link
    }

    @objc private func refreshTick() {
        gutter.setNeedsDisplay()
        refreshFrames -= 1
        if refreshFrames <= 0 {
            refreshLink?.invalidate()
            refreshLink = nil
        }
    }

    deinit { refreshLink?.invalidate() }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        gutter.setNeedsDisplay()
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        gutter.backgroundColor = UIColor(WB.sunken)
        gutter.setNeedsDisplay()
    }
}

/// Line numbers, fixed at the leading edge. It draws only the lines in view.
final class WorkbenchGutterView: UIView {
    var font = UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    var lineHeight: CGFloat = 16
    var linePositions: () -> [(number: Int, y: CGFloat)] = { [] }

    override func draw(_ rect: CGRect) {
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor(WB.icon)]
        for position in linePositions() where position.y < rect.maxY && position.y + lineHeight > rect.minY {
            let label = String(position.number) as NSString
            let size = label.size(withAttributes: attributes)
            label.draw(at: CGPoint(x: bounds.width - 10 - size.width, y: position.y + (lineHeight - size.height) / 2), withAttributes: attributes)
        }
        UIColor(WB.hairline).setFill()
        UIRectFill(CGRect(x: bounds.width - 1, y: rect.minY, width: 1, height: rect.height))
    }
}

// MARK: - SwiftUI

struct WorkbenchCodeView: View {
    let text: String
    let truncated: Bool
    let language: String?
    var showsHeader = true

    @Environment(\.colorScheme) private var colorScheme
    @State private var highlight: WorkbenchHighlight?
    @State private var handle = WorkbenchCodeHandle()

    private let displayText: String
    private let clipped: Bool

    init(text: String, truncated: Bool, language: String?, showsHeader: Bool = true) {
        self.text = text
        self.truncated = truncated
        self.language = language
        self.showsHeader = showsHeader
        let result = Self.clipLongLines(text, limit: WorkbenchCodeContainer.maxLineCharacters)
        displayText = result.text
        clipped = result.clipped
    }

    var body: some View {
        VStack(spacing: 0) {
            if showsHeader { header }
            if truncated {
                WorkbenchBanner(text: String(localizable: .workbenchPreviewTruncated))
            }
            if clipped {
                WorkbenchBanner(text: String(localizable: .workbenchPreviewLongLines))
            }
            WorkbenchCodeTextView(text: displayText, highlight: highlight, handle: handle, accessibilitySummary: summary)
        }
        // The hash, not the length: a rewritten file can keep its length.
        .task(id: "\(language ?? "")|\(colorScheme == .dark)|\(displayText.hashValue)") {
            if highlight?.source != displayText { highlight = nil }
            guard let language, displayText.utf8.count <= WorkbenchFileKind.highlightLimit else { return }
            let source = displayText
            let dark = colorScheme == .dark
            let result = await Task.detached(priority: .userInitiated) {
                WorkbenchHighlighter.shared.highlightNS(source, language: language, dark: dark)
            }.value
            if !Task.isCancelled, let result { highlight = WorkbenchHighlight(source: source, attributed: result) }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text(summary)
                .font(.system(size: 13))
                .foregroundStyle(WB.text2)
                .lineLimit(1)
            Spacer(minLength: 8)
            Button {
                handle.presentFind()
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(WB.text2)
                    .frame(width: 36, height: 32)
            }
            .accessibilityLabel(String(localizable: .workbenchCodeFind))
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .frame(minHeight: 40)
        .background(WB.sunken)
        .overlay(alignment: .bottom) { Rectangle().fill(WB.hairline).frame(height: 1) }
    }

    private var summary: String {
        let name = language.map(WorkbenchLanguage.displayName) ?? String(localizable: .workbenchCodePlainText)
        let lines = WorkbenchCodeContainer.measure(displayText).lines
        return "\(name) · \(String(localizable: .workbenchCodeLineCount(lines.formatted())))"
    }

    /// Lines longer than `limit` characters are cut (and end in "…"): one megabyte-long
    /// line (minified JS) would otherwise stall the layout.
    static func clipLongLines(_ text: String, limit: Int) -> (text: String, clipped: Bool) {
        var run = 0
        var maybeLong = false
        for byte in text.utf8 {
            if byte == 0x0A {
                run = 0
            } else {
                run += 1
                if run > limit { maybeLong = true; break }
            }
        }
        guard maybeLong else { return (text, false) }
        var clipped = false
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            guard line.count > limit else { return String(line) }
            clipped = true
            return String(line.prefix(limit)) + "…"
        }
        return clipped ? (lines.joined(separator: "\n"), true) : (text, false)
    }
}
