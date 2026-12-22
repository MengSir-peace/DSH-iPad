//
//  WorkbenchAgentRows.swift
//  ExcalidrawZ
//
//  工作台对话里的每一行,样式照原型:用户气泡、Agent 文字、工具行、命令输出卡片、
//  错误和「正在处理」,以及每轮回复下面的复制按钮。
//  用户气泡长按:复制、选择文本(气泡里原地全选);Agent 回复直接可选(长按选词)。
//

import SwiftUI
import LLMCore

struct WorkbenchChatRow: View {
    let item: WorkbenchChatItem

    var body: some View {
        switch item {
            case .user(_, let text, let mentions):
                WorkbenchUserBubble(text: text, mentions: mentions)
            case .text(_, let text):
                WorkbenchRichText(text: text)
            case .tool(let tool):
                WorkbenchToolRow(item: tool)
            case .output(let output):
                WorkbenchOutputCard(item: output)
            case .notice(_, let text):
                Text(text)
                    .font(.system(size: 12.5))
                    .foregroundStyle(WB.text3)
                    .frame(maxWidth: .infinity)
            case .error(_, let text):
                WorkbenchErrorRow(text: text, retry: nil)
        }
    }
}

// MARK: - User

struct WorkbenchUserBubble: View {
    let text: String
    let mentions: [String]

    /// "选择文本" turned the bubble into a selectable text, all selected.
    @State private var isSelecting = false

    var body: some View {
        HStack {
            Spacer(minLength: 48)
            VStack(alignment: .trailing, spacing: 4) {
                if !text.isEmpty {
                    if isSelecting {
                        // In place, like any selectable text; gone once the selection is.
                        WorkbenchTextView(
                            text: WorkbenchMarkdown.plain(text),
                            source: text,
                            hugs: true,
                            selectsAllOnAppear: true,
                            onSelectionEnd: { isSelecting = false }
                        )
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(Self.bubbleShape.fill(WB.accentSoft))
                    } else {
                        // Long-press opens the menu (Copy, Select Text), so the text is not selectable.
                        Text(text)
                            .font(.system(size: 15))
                            .foregroundStyle(WB.text)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(Self.bubbleShape.fill(WB.accentSoft))
                            .contentShape(.contextMenuPreview, Self.bubbleShape)
                            .contextMenu { menu }
                    }
                }
                if !mentions.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(mentions, id: \.self) { path in
                            Text(verbatim: "@" + (path as NSString).lastPathComponent)
                                .font(.system(size: 12))
                                .foregroundStyle(WB.text2)
                                .lineLimit(1)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(RoundedRectangle(cornerRadius: 6).fill(WB.trackSoft))
                        }
                    }
                }
            }
        }
    }

    private static let bubbleShape = UnevenRoundedRectangle(
        topLeadingRadius: 14,
        bottomLeadingRadius: 14,
        bottomTrailingRadius: 4,
        topTrailingRadius: 14
    )

    @ViewBuilder
    private var menu: some View {
        Button {
            UIPasteboard.general.string = ([text] + mentions.map { "@" + $0 }).filter { !$0.isEmpty }.joined(separator: "\n")
        } label: {
            Label(String(localizable: .workbenchCopyMessage), systemImage: "doc.on.doc")
        }
        Button {
            // After the menu has closed, or the new text view can't take the selection.
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(350))
                isSelecting = true
            }
        } label: {
            Label(String(localizable: .workbenchSelectText), systemImage: "selection.pin.in.out")
        }
    }
}

// MARK: - Agent text

/// Agent text as Markdown: headings, paragraphs and lists run together as native
/// selectable text (long-press selects, as anywhere in iOS); code, tables, quotes and
/// rules are blocks of their own. The whole reply is copied from the turn's action bar.
struct WorkbenchRichText: View {
    let text: String

    var body: some View {
        WorkbenchMarkdownView(blocks: WorkbenchMarkdownBlock.parse(text))
    }
}

struct WorkbenchMarkdownView: View {
    let blocks: [WorkbenchMarkdownBlock]
    var color: Color = WB.text

    private enum Part {
        case text([WorkbenchMarkdownBlock])
        case block(WorkbenchMarkdownBlock)
    }

    private var parts: [Part] {
        var result: [Part] = []
        for block in blocks {
            if block.isText, case .text(let run)? = result.last {
                result[result.count - 1] = .text(run + [block])
            } else {
                result.append(block.isText ? .text([block]) : .block(block))
            }
        }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                switch part {
                    case .text(let run):
                        WorkbenchTextView(
                            text: WorkbenchMarkdown.blocks(run, color: UIColor(color)),
                            source: String(describing: run)
                        )
                        .frame(maxWidth: .infinity, alignment: .leading)
                    case .block(let block):
                        blockView(block)
                }
            }
        }
    }

    @ViewBuilder
    private func blockView(_ block: WorkbenchMarkdownBlock) -> some View {
        switch block {
            case .code(_, let code):
                ScrollView(.horizontal, showsIndicators: false) {
                    WorkbenchTextView(text: WorkbenchMarkdown.code(code), source: code, wraps: false)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(WB.codeBlock))
            case .table(let header, let alignments, let rows):
                WorkbenchMarkdownTable(header: header, alignments: alignments, rows: rows)
            case .quote(let inner):
                HStack(alignment: .top, spacing: 12) {
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(WB.border)
                        .frame(width: 3)
                    WorkbenchMarkdownView(blocks: inner, color: WB.text2)
                }
                .fixedSize(horizontal: false, vertical: true)
            case .rule:
                Rectangle()
                    .fill(WB.border)
                    .frame(height: 1)
                    .padding(.vertical, 4)
            default:
                EmptyView()
        }
    }
}

/// A Markdown table: header on a grey band, lines between rows, columns as wide as
/// their text up to a cap. Columns shrink to fit the pane; what still doesn't fit
/// scrolls sideways, like a code block.
struct WorkbenchMarkdownTable: View {
    let header: [String]
    let alignments: [WorkbenchMarkdownBlock.Alignment]
    let rows: [[String]]

    @State private var available: CGFloat = 0

    private static let cellPadding: CGFloat = 10
    private static let maxColumn: CGFloat = 320
    private static let minColumn: CGFloat = 90

    private func cell(_ text: String, column: Int, isHeader: Bool) -> NSAttributedString {
        WorkbenchMarkdown.tableCell(
            text,
            isHeader: isHeader,
            alignment: column < alignments.count ? alignments[column] : .leading
        )
    }

    /// Natural column widths (text plus padding), capped.
    private var naturalWidths: [CGFloat] {
        header.indices.map { column in
            let texts = [cell(header[column], column: column, isHeader: true)]
                + rows.map { cell($0[column], column: column, isHeader: false) }
            let widest = texts.map(WorkbenchMarkdown.naturalWidth).max() ?? 0
            return min(Self.maxColumn, max(28, widest)) + Self.cellPadding * 2
        }
    }

    /// Shrinks the widest columns first until the table fits, none below the minimum.
    static func fitted(_ natural: [CGFloat], into available: CGFloat) -> [CGFloat] {
        var widths = natural
        guard available > 0, widths.reduce(0, +) > available else { return widths }
        while widths.reduce(0, +) > available + 0.5 {
            let overflow = widths.reduce(0, +) - available
            guard let widest = widths.max(), widest > minColumn else { break }
            let next = widths.filter { $0 < widest }.max() ?? minColumn
            let count = CGFloat(widths.filter { $0 == widest }.count)
            let target = max(minColumn, next, widest - overflow / count)
            widths = widths.map { $0 == widest ? target : $0 }
        }
        return widths
    }

    var body: some View {
        let widths = Self.fitted(naturalWidths, into: available - 2)
        ScrollView(.horizontal, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                row(header, widths: widths, isHeader: true)
                    .background(WB.codeBlock)
                ForEach(Array(rows.enumerated()), id: \.offset) { _, cells in
                    Rectangle().fill(WB.border).frame(height: 1)
                    row(cells, widths: widths, isHeader: false)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(WB.border, lineWidth: 1))
            .padding(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { available = $0 }
    }

    private func row(_ cells: [String], widths: [CGFloat], isHeader: Bool) -> some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(Array(cells.enumerated()), id: \.offset) { column, text in
                WorkbenchTextView(text: cell(text, column: column, isHeader: isHeader), source: text)
                    .padding(.horizontal, Self.cellPadding)
                    .padding(.vertical, 7)
                    .frame(width: column < widths.count ? widths[column] : Self.minColumn, alignment: .topLeading)
            }
        }
    }
}

// MARK: - Turn actions

/// Under each finished turn, like the chat apps: copy the reply. An icon only, quiet.
struct WorkbenchTurnActionBar: View {
    var copyText: String

    @State private var copied = false

    var body: some View {
        HStack(spacing: 2) {
            button(copied ? "checkmark" : "doc.on.doc", label: copied ? .workbenchCopied : .workbenchCopyMessage) {
                UIPasteboard.general.string = copyText
                copied = true
                Task {
                    try? await Task.sleep(for: .seconds(1.5))
                    copied = false
                }
            }
        }
        // The icons' own padding lines them up with the text above.
        .padding(.leading, -10)
        .padding(.top, -6)
    }

    private func button(_ systemImage: String, label: String.Localizable, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(WB.text3)
                .frame(width: 40, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(WBTurnActionButtonStyle())
        .help(Text(localizable: label))
        .accessibilityLabel(Text(localizable: label))
    }
}

private struct WBTurnActionButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(RoundedRectangle(cornerRadius: 8).fill(configuration.isPressed ? WB.trackSoft : Color.clear))
            .hoverEffect(.highlight)
    }
}

// MARK: - Tool row

struct WorkbenchToolRow: View {
    let item: WorkbenchToolItem

    @EnvironmentObject private var workbench: RemoteWorkbenchState

    var body: some View {
        HStack(spacing: 10) {
            statusIcon
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: item.name)
                    .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(WB.text)
                if let subject = item.subject, !subject.isEmpty {
                    Text(subject)
                        .font(.system(size: 12.5))
                        .foregroundStyle(WB.text2)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 4)
            if let host = item.remoteHost {
                WorkbenchRemoteBadge(text: host)
                    .padding(.trailing, item.summary == nil && item.openPath == nil && !item.isAutoApproved ? 6 : 0)
            }
            if item.isAutoApproved {
                Text(localizable: .workbenchToolAuto)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(WB.warningText)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(RoundedRectangle(cornerRadius: 5).fill(WB.warningSoft))
                    .padding(.trailing, item.summary == nil && item.openPath == nil ? 6 : 0)
            }
            if let summary = item.summary {
                Text(summary)
                    .font(.system(size: 12))
                    .foregroundStyle(item.state == .failed ? WB.danger : WB.text3)
                    .lineLimit(1)
                    .padding(.trailing, item.openPath == nil ? 6 : 0)
            }
            if let path = item.openPath {
                Button {
                    workbench.openAgentPath(path)
                } label: {
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(WB.text)
                        .frame(width: 44, height: 44)
                        .background(RoundedRectangle(cornerRadius: 8).fill(WB.sidebar))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(localizable: .workbenchToolOpen((path as NSString).lastPathComponent)))
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .padding(.vertical, 4)
        .frame(minHeight: 44)
        .wbCard(radius: 10)
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch item.state {
            case .running:
                ProgressView().controlSize(.small)
            case .done:
                Image(systemName: "checkmark").font(.system(size: 13, weight: .bold)).foregroundStyle(WB.success)
            case .failed:
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 12)).foregroundStyle(WB.danger)
            case .denied:
                Image(systemName: "hand.raised.fill").font(.system(size: 12)).foregroundStyle(WB.text3)
            case .stopped:
                Image(systemName: "stop.circle").font(.system(size: 13)).foregroundStyle(WB.text3)
        }
    }
}

// MARK: - Command output

struct WorkbenchOutputCard: View {
    let item: WorkbenchOutputItem

    private static let maxLines = 14

    private var lines: [Substring] {
        item.body.split(separator: "\n", omittingEmptySubsequences: false)
    }

    private var visibleBody: String {
        let shown = lines.prefix(Self.maxLines).joined(separator: "\n")
        return shown.isEmpty ? " " : shown
    }

    private var hiddenLineCount: Int { max(0, lines.count - Self.maxLines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(verbatim: item.title)
                    .font(.system(size: 12, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if let code = item.exitCode {
                    Text(verbatim: "exit \(code)")
                        .foregroundStyle(code == 0 ? WB.text2 : WB.danger)
                }
            }
            .font(.system(size: 12))
            .foregroundStyle(WB.text2)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(WB.sidebar)
            ScrollView(.horizontal, showsIndicators: false) {
                Text(verbatim: visibleBody)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(WB.text)
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .fixedSize()
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
            }
            if hiddenLineCount > 0 {
                Text(localizable: .workbenchOutputMoreLines(String(hiddenLineCount)))
                    .font(.system(size: 12))
                    .foregroundStyle(WB.text3)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 8)
            }
        }
        .background(WB.surface)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(WB.border, lineWidth: 1))
    }
}

// MARK: - Status rows

struct WorkbenchErrorRow: View {
    let text: String
    let retry: (() -> Void)?
    /// A second way out, e.g. editing the question whose turn caused the error.
    var secondary: (title: String, action: () -> Void)? = nil

    var body: some View {
        // Two buttons go under the text; one fits beside it.
        VStack(alignment: .trailing, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 13))
                Text(text)
                    .font(.system(size: 13))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                Spacer(minLength: 0)
                if secondary == nil { retryButton }
            }
            if let secondary {
                HStack(spacing: 8) {
                    Button(secondary.title, action: secondary.action)
                        .buttonStyle(WBOutlineButtonStyle(height: 36, fontSize: 13))
                    retryButton
                }
            }
        }
        .foregroundStyle(WB.danger)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 10).fill(WB.danger.opacity(0.08)))
    }

    @ViewBuilder
    private var retryButton: some View {
        if let retry {
            Button(String(localizable: .workbenchRetry), action: retry)
                .buttonStyle(WBOutlineButtonStyle(height: 36, fontSize: 13))
        }
    }
}

/// "● ● ● Agent 正在处理", the dots pulsing in turn.
struct WorkbenchBusyRow: View {
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.2)) { context in
            let phase = Int(context.date.timeIntervalSinceReferenceDate / 0.2) % 6
            HStack(spacing: 6) {
                ForEach(0..<3) { index in
                    Text(verbatim: "●")
                        .opacity(phase == index || phase == index + 1 ? 1 : 0.25)
                }
                Text(localizable: .workbenchAgentBusy)
            }
            .font(.system(size: 13))
            .foregroundStyle(WB.text3)
        }
        .accessibilityElement(children: .combine)
    }
}
