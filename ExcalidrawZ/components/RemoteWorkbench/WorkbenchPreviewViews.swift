//
//  WorkbenchPreviewViews.swift
//  ExcalidrawZ
//
//  各类文件的预览视图:Markdown、图片、PDF、日志末尾,以及「下载到 iPad」。
//  代码、表格、网页、压缩包、音视频各在自己的文件里(WorkbenchCodeTextView 等)。
//

import SwiftUI
import PDFKit
import MarkdownUI
import QuickLook

struct WorkbenchFilePreview: View {
    let tab: WorkbenchTab
    /// Bumped when the file changed; the preview reads it again.
    var revision = 0
    @StateObject private var model: WorkbenchPreviewModel
    @Environment(\.colorScheme) private var colorScheme

    init(tab: WorkbenchTab, revision: Int = 0) {
        self.tab = tab
        self.revision = revision
        _model = StateObject(wrappedValue: WorkbenchPreviewModel(tab: tab))
    }

    var body: some View {
        SwiftUI.Group {
            switch model.content {
                case .loading:
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .text(let text, let truncated, let language):
                    WorkbenchCodeView(text: text, truncated: truncated, language: language)
                case .markdown(let text):
                    ScrollView {
                        Markdown(text)
                            .markdownTheme(.gitHub)
                            .markdownCodeSyntaxHighlighter(WorkbenchMarkdownHighlighter(dark: colorScheme == .dark))
                            .textSelection(.enabled)
                            .frame(maxWidth: 760, alignment: .leading)
                            .padding(.horizontal, 40)
                            .padding(.vertical, 32)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                case .image(let image):
                    WorkbenchImageView(image: image)
                case .pdf(let document):
                    // PDFView and QuickLook don't pick up new content by themselves.
                    WorkbenchPDFView(document: document)
                        .id(revision)
                case .log(let text, let fileSize):
                    WorkbenchLogView(text: text, fileSize: fileSize, model: model)
                case .download(let reason):
                    WorkbenchDownloadView(tab: tab, reason: reason)
                case .quickLook(let url):
                    WorkbenchQuickLookView(url: url)
                        .id(revision)
                case .web(let document):
                    WorkbenchWebPreviewView(document: document)
                case .table(let table, let text, let truncated):
                    WorkbenchTableView(table: table, text: text, truncated: truncated)
                case .media(let item):
                    WorkbenchMediaView(item: item, tab: tab)
                case .archive(let listing, _):
                    WorkbenchArchiveView(name: tab.title, listing: listing, compressedSize: tab.node?.size ?? 0)
                case .failed(let message):
                    WorkbenchMessageView(
                        systemImage: "exclamationmark.triangle",
                        title: String(localizable: .workbenchPreviewFailed),
                        message: message,
                        actionTitle: String(localizable: .workbenchRetry)
                    ) {
                        Task { await model.load() }
                    }
            }
        }
        .task(id: "\(tab.id)#\(revision)") {
            await model.load()
        }
        .onDisappear {
            model.setFollowing(false)
        }
    }
}

// MARK: - Markdown code blocks

/// Fenced code in Markdown gets the same highlight.js colors as the code viewer.
struct WorkbenchMarkdownHighlighter: CodeSyntaxHighlighter {
    let dark: Bool

    func highlightCode(_ code: String, language: String?) -> Text {
        guard let name = WorkbenchLanguage.language(forFence: language),
              code.utf8.count <= WorkbenchFileKind.highlightLimit,
              let colored = WorkbenchHighlighter.shared.highlight(code, language: name, dark: dark) else {
            return Text(code)
        }
        return Text(colored)
    }
}

/// A two-axis scroll view that pins short or narrow content to the top-leading
/// corner; a plain `ScrollView` centers content smaller than itself.
struct WorkbenchTopLeadingScrollView<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        GeometryReader { proxy in
            ScrollView([.vertical, .horizontal]) {
                content
                    .frame(minWidth: proxy.size.width, minHeight: proxy.size.height, alignment: .topLeading)
            }
        }
    }
}

// MARK: - Image

struct WorkbenchImageView: View {
    let image: UIImage
    @State private var scale: CGFloat = 1
    @GestureState private var pinch: CGFloat = 1

    var body: some View {
        VStack(spacing: 8) {
            GeometryReader { proxy in
                // A two-axis scroll view proposes unlimited space, so size the image
                // explicitly: fit the viewport (never upscale), then apply the zoom.
                let width = fittedWidth(in: proxy.size) * scale * pinch
                ScrollView([.vertical, .horizontal]) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(width: width)
                        .padding(24)
                        .frame(minWidth: proxy.size.width, minHeight: proxy.size.height)
                }
            }
            .gesture(
                MagnificationGesture()
                    .updating($pinch) { value, state, _ in state = value }
                    .onEnded { value in scale = min(max(scale * value, 0.3), 6) }
            )
            Text(verbatim: "\(Int(image.size.width * image.scale)) × \(Int(image.size.height * image.scale))")
                .font(.system(size: 13))
                .foregroundStyle(WB.text2)
                .padding(.bottom, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WB.sidebar)
    }

    private func fittedWidth(in size: CGSize) -> CGFloat {
        let available = CGSize(width: max(size.width - 48, 1), height: max(size.height - 48, 1))
        guard image.size.width > 0, image.size.height > 0 else { return available.width }
        let fit = min(available.width / image.size.width, available.height / image.size.height, 1)
        return image.size.width * fit
    }
}

// MARK: - PDF

struct WorkbenchPDFView: View {
    let document: PDFDocument
    @State private var page = 0

    var body: some View {
        VStack(spacing: 0) {
            PDFViewRepresentable(document: document, currentPage: $page)
            Text(localizable: .workbenchPDFPage(String(page + 1), String(document.pageCount)))
                .font(.system(size: 13))
                .foregroundStyle(WB.text2)
                .frame(maxWidth: .infinity, minHeight: 32)
                .background(WB.sunken)
        }
    }
}

// MARK: - Log

struct WorkbenchLogView: View {
    let text: String
    let fileSize: Int64
    @ObservedObject var model: WorkbenchPreviewModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(localizable: .workbenchLogTailHint(fileSize.formatted(.byteCount(style: .file))))
                    .font(.system(size: 13))
                    .foregroundStyle(WB.text2)
                Spacer()
                Toggle(String(localizable: .workbenchLogFollow), isOn: Binding(
                    get: { model.followsLog },
                    set: { model.setFollowing($0) }
                ))
                .toggleStyle(.switch)
                .tint(WB.accent)
                .fixedSize()
                .font(.system(size: 13))
                .foregroundStyle(WB.text2)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 44)
            .background(WB.sunken)
            .overlay(alignment: .bottom) {
                Rectangle().fill(WB.hairline).frame(height: 1)
            }
            ScrollViewReader { proxy in
                WorkbenchTopLeadingScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(colored)
                            .font(.system(size: 12, design: .monospaced))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: true, vertical: true)
                            .padding(14)
                        Color.clear.frame(height: 1).id("end")
                    }
                }
                .onAppear { proxy.scrollTo("end", anchor: .bottomLeading) }
                .onChange(of: text) { _, _ in
                    if model.followsLog { proxy.scrollTo("end", anchor: .bottomLeading) }
                }
            }
        }
    }

    /// Errors red, warnings orange, everything else plain.
    private var colored: AttributedString {
        var result = AttributedString()
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var part = AttributedString(String(line) + "\n")
            let lower = line.lowercased()
            if lower.contains("error") || lower.contains("fatal") || lower.contains("critical") || lower.contains(" 500 ") || lower.contains(" 502 ") || lower.contains(" 503 ") {
                part.foregroundColor = .red
            } else if lower.contains("warn") || lower.contains(" 404 ") {
                part.foregroundColor = .orange
            }
            result.append(part)
        }
        return result
    }
}

// MARK: - Download

struct WorkbenchDownloadView: View {
    let tab: WorkbenchTab
    let reason: String

    @EnvironmentObject private var workbench: RemoteWorkbenchState
    @ObservedObject private var manager = RemoteConnectionManager.shared
    @State private var quickLookURL: URL?
    @State private var shareAnchor = WorkbenchViewAnchor.Box()

    var body: some View {
        VStack(spacing: 14) {
            WBIconTile(
                systemName: "archivebox",
                size: 72,
                radius: 18,
                iconSize: 30,
                foreground: WB.iconArchive,
                background: WB.archiveTile
            )
            Text(tab.title)
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(WB.text)
                .multilineTextAlignment(.center)
            Text(subtitle)
                .font(.system(size: 14))
                .foregroundStyle(WB.text3)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 440)
            actions
        }
        .frame(maxWidth: 440)
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .quickLookPreview($quickLookURL)
    }

    /// "1.2 GB · 压缩包不能直接预览".
    private var subtitle: String {
        guard let node = tab.node else { return reason }
        return "\(node.size.formatted(.byteCount(style: .file))) · \(reason)"
    }

    @ViewBuilder
    private var actions: some View {
        switch tab {
            case .remoteFile(let hostID, let node):
                if let transfer = manager.transfers.first(where: {
                    $0.direction == .download && $0.hostID == hostID && $0.remotePath == node.path && $0.state != .cancelled
                }) {
                    transferView(transfer)
                } else if let preparing = workbench.preparing,
                          preparing.location == WorkbenchTreeLocation(host: .remote(hostID), path: node.path) {
                    WorkbenchPreparingView(preparing: preparing)
                } else {
                    Button {
                        manager.download(hostID: hostID, entry: RemoteFileEntry(
                            name: node.name, path: node.path, isDirectory: false, isSymlink: false,
                            size: node.size, modified: node.modified, permissions: nil
                        ))
                    } label: {
                        Label(String(localizable: .workbenchDownloadToIPad), systemImage: "arrow.down.to.line")
                            .padding(.horizontal, 4)
                    }
                    .buttonStyle(WBPrimaryButtonStyle(height: 48, fontSize: 16, radius: 12))
                    // Fetched to a temporary copy first; the file isn't kept on the iPad.
                    HStack(spacing: 12) {
                        Button {
                            workbench.withLocalCopy(of: WorkbenchTreeLocation(host: .remote(hostID), path: node.path), name: node.name) { url in
                                quickLookURL = url
                            }
                        } label: {
                            Label(String(localizable: .workbenchQuickLook), systemImage: "eye")
                        }
                        .buttonStyle(WBOutlineButtonStyle(height: 48, fontSize: 15))
                        Button {
                            let anchor = shareAnchor
                            workbench.withLocalCopy(of: WorkbenchTreeLocation(host: .remote(hostID), path: node.path), name: node.name) { url in
                                WorkbenchRowAction.presentShare(url, from: anchor.view) {}
                            }
                        } label: {
                            Label(String(localizable: .workbenchShare), systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(WBOutlineButtonStyle(height: 48, fontSize: 15))
                        .background(WorkbenchViewAnchor(box: shareAnchor))
                    }
                    Text(localizable: .workbenchDownloadResumeHint)
                        .font(.system(size: 13))
                        .foregroundStyle(WB.text3)
                        .multilineTextAlignment(.center)
                }
            case .localFile(let node):
                let url = URL(fileURLWithPath: node.path)
                HStack(spacing: 12) {
                    Button {
                        quickLookURL = url
                    } label: {
                        Label(String(localizable: .workbenchQuickLook), systemImage: "eye")
                    }
                    .buttonStyle(WBPrimaryButtonStyle(height: 48, fontSize: 16, radius: 12))
                    ShareLink(item: url) {
                        Label(String(localizable: .workbenchShare), systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(WBOutlineButtonStyle(height: 48, fontSize: 15))
                }
            case .syncedFile(let ref):
                HStack(spacing: 12) {
                    Button {
                        Task { quickLookURL = try? await CloudBlobStore.shared.namedCopy(sha: ref.sha, name: ref.node.name, workspaceID: ref.workspaceID) }
                    } label: {
                        Label(String(localizable: .workbenchQuickLook), systemImage: "eye")
                    }
                    .buttonStyle(WBPrimaryButtonStyle(height: 48, fontSize: 16, radius: 12))
                    Button {
                        let anchor = shareAnchor
                        Task {
                            if let url = try? await CloudBlobStore.shared.namedCopy(sha: ref.sha, name: ref.node.name, workspaceID: ref.workspaceID) {
                                WorkbenchRowAction.presentShare(url, from: anchor.view) {}
                            }
                        }
                    } label: {
                        Label(String(localizable: .workbenchShare), systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(WBOutlineButtonStyle(height: 48, fontSize: 15))
                    .background(WorkbenchViewAnchor(box: shareAnchor))
                }
        }
    }

    @ViewBuilder
    private func transferView(_ transfer: RemoteConnectionManager.Transfer) -> some View {
        switch transfer.state {
            case .running:
                VStack(spacing: 8) {
                    WorkbenchProgressBar(fraction: transfer.fraction)
                    HStack {
                        Text(verbatim: "\(transfer.transferredBytes.formatted(.byteCount(style: .file))) / \(transfer.totalBytes.formatted(.byteCount(style: .file)))")
                        Spacer()
                        Text(verbatim: "\(Int(transfer.fraction * 100))%")
                    }
                    .font(.system(size: 13).monospacedDigit())
                    .foregroundStyle(WB.text2)
                    Text(localizable: .workbenchDownloadBackgroundHint)
                        .font(.system(size: 13))
                        .foregroundStyle(WB.text3)
                        .multilineTextAlignment(.center)
                    Button(String(localizable: .workbenchCancel), role: .cancel) {
                        manager.cancelTransfer(transfer.id)
                    }
                    .buttonStyle(WBOutlineButtonStyle())
                }
            case .paused(let message):
                VStack(spacing: 8) {
                    Text(message)
                        .font(.system(size: 13))
                        .foregroundStyle(WB.text3)
                        .multilineTextAlignment(.center)
                    Button(String(localizable: .workbenchResume)) {
                        manager.resumeTransfer(transfer.id)
                    }
                    .buttonStyle(WBPrimaryButtonStyle(height: 48, fontSize: 16, radius: 12))
                }
            case .done:
                VStack(spacing: 10) {
                    Label(transfer.doneText, systemImage: "checkmark.circle.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(WB.success)
                    Button(String(localizable: .workbenchOpenOnIPad)) {
                        let url = transfer.localURL
                        workbench.open(.localFile(node: WorkbenchNode(
                            name: url.lastPathComponent, path: url.path, isDirectory: false,
                            size: transfer.totalBytes, modified: Date()
                        )))
                    }
                    .buttonStyle(WBOutlineButtonStyle(fontSize: 15))
                    Text(localizable: .workbenchDownloadShareHint)
                        .font(.system(size: 13))
                        .foregroundStyle(WB.text3)
                }
            case .cancelled:
                EmptyView()
        }
    }
}

// MARK: - Office / iWork

/// System preview (QuickLook) embedded in the tab: rendered on the iPad, offline.
struct WorkbenchQuickLookView: View {
    let url: URL

    var body: some View {
        VStack(spacing: 0) {
            QuickLookPreview(url: url)
            Text(localizable: .workbenchQuickLookNote)
                .font(.system(size: 13))
                .foregroundStyle(WB.text2)
                .frame(maxWidth: .infinity, minHeight: 32)
                .background(WB.sunken)
                .overlay(alignment: .top) { Rectangle().fill(WB.hairline).frame(height: 1) }
        }
    }
}

private struct QuickLookPreview: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {
        if context.coordinator.url != url {
            context.coordinator.url = url
            controller.reloadData()
        }
    }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        var url: URL

        init(url: URL) { self.url = url }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}

// MARK: - Shared bits

struct WorkbenchMessageView: View {
    let systemImage: String
    let title: String
    let message: String
    var actionTitle: String?
    var isBusy = false
    var action: (() -> Void)?

    var body: some View {
        VStack(spacing: 12) {
            WBIconTile(systemName: systemImage, size: 72, radius: 18, iconSize: 30, foreground: WB.text2, background: WB.chip)
            Text(title)
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(WB.text)
                .multilineTextAlignment(.center)
            Text(message)
                .font(.system(size: 14))
                .foregroundStyle(WB.text3)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 440)
            if let actionTitle, let action {
                Button(action: action) {
                    if isBusy {
                        ProgressView()
                    } else {
                        Text(actionTitle)
                    }
                }
                .buttonStyle(WBPrimaryButtonStyle(height: 48, fontSize: 16, radius: 12))
                .disabled(isBusy)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct WorkbenchBanner: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(WB.text2)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .padding(.horizontal, 16)
            .background(WB.sunken)
            .overlay(alignment: .bottom) {
                Rectangle().fill(WB.hairline).frame(height: 1)
            }
    }
}
