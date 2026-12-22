//
//  WorkbenchCenter.swift
//  ExcalidrawZ
//
//  工作台中间:标签栏、文件工具栏(路径、类型、发给 Agent)、预览区,
//  以及底部的「命令记录 / 传输」面板。
//

import SwiftUI

struct WorkbenchCenter: View {
    @EnvironmentObject private var workbench: RemoteWorkbenchState
    /// The conversation beside the files resizes when the first file opens or the last one
    /// closes, which takes a moment; the files fade on either side of that, never across it.
    @State private var isShown = false
    @State private var isFadingOut = false

    private static let fade = Animation.easeOut(duration: 0.2)

    var body: some View {
        VStack(spacing: 0) {
            WorkbenchTabStrip(closeLast: closeLast)
            if let tab = workbench.activeTab {
                WorkbenchFileToolbar(tab: tab)
            }
            ZStack {
                if let tab = workbench.activeTab {
                    WorkbenchFilePreview(tab: tab, revision: workbench.revision(of: tab))
                        .id(tab.id)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(WB.surface)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if workbench.isPanelOpen {
                WorkbenchBottomPanel()
                    .frame(height: 236)
            }
        }
        .background(WB.surface)
        .opacity(isShown && !isFadingOut ? 1 : 0)
        .allowsHitTesting(!isFadingOut)
        .onAppear {
            // From the frame after the one that laid out the resized conversation.
            DispatchQueue.main.async {
                withAnimation(Self.fade) { isShown = true }
            }
        }
    }

    /// The last file fades out first; then the conversation takes the room, with nothing moving.
    private func closeLast(_ id: String) {
        withAnimation(Self.fade) {
            isFadingOut = true
        } completion: {
            workbench.close(id)
            // Still here when another file was opened meanwhile.
            isFadingOut = false
        }
    }
}

// MARK: - Tabs

struct WorkbenchTabStrip: View {
    @EnvironmentObject private var workbench: RemoteWorkbenchState
    /// Closes the last tab, which takes the files pane with it.
    let closeLast: (String) -> Void

    var body: some View {
        tabRow
            .frame(height: WB.headerBandHeight)
            // No line under the strip: its darker colour against the toolbar's is the edge.
            // Reaches under the status bar, so the strip's colour is also the band above the tabs.
            .background(WB.sidebar)
    }

    private var tabRow: some View {
        HStack(spacing: 0) {
            WorkbenchSidebarButton()
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 0) {
                        ForEach(workbench.tabs) { tab in
                            tabButton(tab)
                                .id(tab.id)
                        }
                    }
                    // Room for the active tab's feet, which stick out beside it and would be clipped.
                    .padding(.horizontal, Self.tabFoot)
                }
                // Newly opened files are appended; keep the active tab in view.
                .onChange(of: workbench.activeTabID) { _, id in
                    guard let id else { return }
                    withAnimation(.snappy(duration: 0.25)) { proxy.scrollTo(id) }
                }
                .onAppear {
                    if let id = workbench.activeTabID { proxy.scrollTo(id) }
                }
            }
            Spacer(minLength: 0)
        }
    }

    /// Gap above the tabs, and the radius of their rounded top corners and of the feet blending them into the content.
    private static let tabTopInset: CGFloat = 6
    private static let tabFoot: CGFloat = 10

    private func tabButton(_ tab: WorkbenchTab) -> some View {
        let isActive = tab.id == workbench.activeTabID
        return HStack(spacing: 0) {
            Button {
                activate(tab)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: tab.node.map(WorkbenchFileIcon.symbol(for:)) ?? "square.on.circle")
                        .font(.system(size: 14))
                        .foregroundStyle(tab.node.map(WorkbenchFileIcon.color(for:)) ?? WB.accent)
                    Text(tab.title)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 170, alignment: .leading)
                }
                .font(.system(size: 14, weight: isActive ? .semibold : .regular))
                .foregroundStyle(isActive ? WB.text : WB.text2)
                .padding(.leading, 14)
                .padding(.trailing, 2)
                .padding(.top, Self.tabTopInset)
                .frame(height: 44)
            }
            .buttonStyle(.plain)
            Button {
                close(tab)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(WB.icon)
                    .padding(.top, Self.tabTopInset)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(localizable: .workbenchCloseTab(tab.title)))
        }
        .background(alignment: .bottom) {
            if isActive {
                // Same colour as the toolbar and content below, so the tab reads as part of them.
                FolderTabShape(radius: Self.tabFoot)
                    .fill(WB.surface)
                    .padding(.horizontal, -Self.tabFoot)
                    .padding(.top, Self.tabTopInset)
            }
        }
    }

    private func activate(_ tab: WorkbenchTab) {
        workbench.select(tab.id)
    }

    private func close(_ tab: WorkbenchTab) {
        guard workbench.tabs.count > 1 else { return closeLast(tab.id) }
        withAnimation(.snappy(duration: 0.3)) { workbench.close(tab.id) }
    }
}

/// A tab that grows out of the content under it: rounded top corners, and at each foot a concave curve
/// that blends it into the surface. The shape is one radius wider than its tab on each side.
private struct FolderTabShape: Shape {
    let radius: CGFloat

    func path(in rect: CGRect) -> Path {
        let r = radius
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addArc(tangent1End: CGPoint(x: rect.minX + r, y: rect.maxY), tangent2End: CGPoint(x: rect.minX + r, y: rect.minY), radius: r)
        path.addArc(tangent1End: CGPoint(x: rect.minX + r, y: rect.minY), tangent2End: CGPoint(x: rect.maxX - r, y: rect.minY), radius: r)
        path.addArc(tangent1End: CGPoint(x: rect.maxX - r, y: rect.minY), tangent2End: CGPoint(x: rect.maxX - r, y: rect.maxY), radius: r)
        path.addArc(tangent1End: CGPoint(x: rect.maxX - r, y: rect.maxY), tangent2End: CGPoint(x: rect.maxX, y: rect.maxY), radius: r)
        path.closeSubpath()
        return path
    }
}

// MARK: - File toolbar

struct WorkbenchFileToolbar: View {
    let tab: WorkbenchTab

    @EnvironmentObject private var workbench: RemoteWorkbenchState
    @EnvironmentObject private var agent: WorkbenchAgentController
    @ObservedObject private var hostStore = RemoteHostStore.shared

    var body: some View {
        // Narrow centers (portrait, Slide Over) drop leading path parts first, then the badge and button title.
        ViewThatFits(in: .horizontal) {
            row(crumbs: crumbs, compact: false)
            row(crumbs: Array(crumbs.suffix(2)), compact: false)
            row(crumbs: Array(crumbs.suffix(1)), compact: false)
            row(crumbs: Array(crumbs.suffix(1)), compact: true)
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .frame(height: WB.toolbarBandHeight)
        .overlay(alignment: .bottom) {
            Rectangle().fill(WB.hairline).frame(height: 1)
        }
    }

    private func row(crumbs parts: [String], compact: Bool) -> some View {
        HStack(spacing: 8) {
            breadcrumbs(parts, truncates: compact)
            Spacer(minLength: 8)
            if !compact {
                WBBadge(text: badge, style: .plain)
                    .fixedSize()
            }
            if let node = tab.node {
                Text(node.size.formatted(.byteCount(style: .file)))
                    .font(.system(size: 13).monospacedDigit())
                    .foregroundStyle(WB.text3)
                    .lineLimit(1)
                    .fixedSize()
            }
            // A file downloaded to the iPad is out of every Agent's reach.
            if let agentPath { sendButton(agentPath, compact: compact) }
            Button {
                withAnimation(.snappy(duration: 0.25)) { workbench.isPanelOpen.toggle() }
            } label: {
                Image(systemName: "rectangle.bottomthird.inset.filled")
                    .font(.system(size: 15))
                    .foregroundStyle(WB.text)
                    .frame(width: 44, height: 44)
                    .wbCard(radius: 10, fill: workbench.isPanelOpen ? WB.accentSoft : WB.surface)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(localizable: .workbenchTogglePanel))
        }
    }

    private func breadcrumbs(_ parts: [String], truncates: Bool) -> some View {
        HStack(spacing: 6) {
            ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                if index > 0 {
                    Text(verbatim: "›").foregroundStyle(WB.icon)
                }
                Text(part)
                    .fontWeight(index == parts.count - 1 ? .semibold : .regular)
                    .foregroundStyle(index == parts.count - 1 ? WB.text : WB.text3)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .fixedSize(horizontal: !truncates, vertical: false)
            }
        }
        .font(.system(size: 13))
    }

    private func sendButton(_ agentPath: String, compact: Bool) -> some View {
        Button {
            if case .syncedFile(let ref) = tab {
                agent.mention(ref)
            } else {
                agent.mention(WorkbenchMention(name: tab.title, path: agentPath))
            }
        } label: {
            SwiftUI.Group {
                if compact {
                    Image(systemName: "sparkles")
                } else {
                    Label(String(localizable: .workbenchSendToAgent), systemImage: "sparkles")
                        .lineLimit(1)
                }
            }
            .frame(minWidth: compact ? 20 : nil)
            .fixedSize()
        }
        .buttonStyle(WBOutlineButtonStyle())
        .accessibilityLabel(Text(localizable: .workbenchSendToAgent))
    }

    private var crumbs: [String] {
        guard let node = tab.node else { return [tab.title] }
        switch tab {
            case .remoteFile(let hostID, _):
                let hostName = hostStore.host(id: hostID)?.name ?? "?"
                return [hostName] + node.path.split(separator: "/").map(String.init).suffix(4)
            case .localFile:
                let root = RemoteLocalFiles.rootURL.path
                let relative = node.path.hasPrefix(root) ? String(node.path.dropFirst(root.count)) : node.path
                return [String(localizable: .workbenchThisDevice)] + relative.split(separator: "/").map(String.init)
            case .syncedFile(let ref):
                return [ref.isLatestInCloud
                    ? String(localizable: .syncedSourceCloud)
                    : String(localizable: .syncedSourceRevision(ref.folderName, CloudTime.text(ref.syncedAt)))]
        }
    }

    private var badge: String {
        if WorkbenchFileKind.detect(name: tab.title) == .office {
            return String(localizable: .workbenchBadgeSystemPreview)
        }
        switch tab {
            case .remoteFile: return String(localizable: .workbenchBadgeRemotePreview)
            case .localFile: return String(localizable: .workbenchBadgeLocalFile)
            case .syncedFile: return String(localizable: .syncedReadOnly)
        }
    }

    /// Nil for a file downloaded to the iPad.
    private var agentPath: String? {
        guard let node = tab.node else { return tab.title }
        switch tab {
            case .remoteFile(let hostID, _): return WorkbenchAgentPath.path(for: .remote(hostID), filePath: node.path)
            case .localFile: return nil
            case .syncedFile: return tab.title
        }
    }
}

// MARK: - Bottom panel

struct WorkbenchBottomPanel: View {
    @EnvironmentObject private var workbench: RemoteWorkbenchState
    @ObservedObject private var manager = RemoteConnectionManager.shared

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                panelTab(.commands, title: String(localizable: .workbenchPanelCommands(String(manager.commandLog.count))))
                panelTab(.transfers, title: String(localizable: .workbenchPanelTransfers(String(manager.transfers.count))))
                Spacer()
                if workbench.panelTab == .transfers, manager.transfers.contains(where: { $0.state == .done || $0.state == .cancelled }) {
                    Button(String(localizable: .workbenchClearFinished)) {
                        manager.clearFinishedTransfers()
                    }
                    .font(.system(size: 13))
                    .foregroundStyle(WB.accentText)
                }
                Button {
                    withAnimation(.snappy(duration: 0.25)) { workbench.isPanelOpen = false }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .frame(width: 44, height: 44)
                }
                .foregroundStyle(WB.icon)
                .accessibilityLabel(Text(localizable: .workbenchClosePanel))
            }
            .padding(.horizontal, 8)
            .frame(height: 44)
            .overlay(alignment: .bottom) {
                Rectangle().fill(WB.hairline).frame(height: 1)
            }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        switch workbench.panelTab {
                            case .commands: commands
                            case .transfers: transfers
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 12)
                }
        }
        .background(WB.panel)
        .overlay(alignment: .top) {
            Rectangle().fill(WB.border).frame(height: 1)
        }
    }

    private func panelTab(_ tab: RemoteWorkbenchState.PanelTab, title: String) -> some View {
        Button {
            workbench.panelTab = tab
        } label: {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(WB.text)
                .padding(.horizontal, 12)
                .frame(height: 44)
                .overlay(alignment: .bottom) {
                    if workbench.panelTab == tab {
                        Rectangle().fill(WB.accent).frame(height: 2)
                    }
                }
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var commands: some View {
        Text(localizable: .workbenchCommandsHint)
            .font(.system(size: 12.5))
            .foregroundStyle(WB.text3)
        if manager.commandLog.isEmpty {
            Text(localizable: .workbenchNoCommands)
                .font(.system(size: 14))
                .foregroundStyle(WB.text2)
        }
        ForEach(manager.commandLog) { record in
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: record.command)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(WB.text)
                    .textSelection(.enabled)
                    .lineLimit(4)
                Text(verbatim: "\(record.hostName) · \(record.startedAt.formatted(date: .omitted, time: .shortened)) · \(record.summary)")
                    .font(.system(size: 12.5))
                    .foregroundStyle(WB.text3)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .wbCard(radius: 10, stroke: WB.hairline)
        }
    }

    @ViewBuilder
    private var transfers: some View {
        if manager.transfers.isEmpty {
            Text(localizable: .workbenchNoTransfers)
                .font(.system(size: 14))
                .foregroundStyle(WB.text2)
        }
        ForEach(manager.transfers) { transfer in
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 12) {
                    Image(systemName: transfer.symbolName)
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(WB.icon)
                        .accessibilityLabel(Text(transfer.directionTitle))
                    Text(transfer.name).font(.system(size: 14, weight: .semibold)).foregroundStyle(WB.text).lineLimit(1)
                    Spacer()
                    Text(transferText(transfer))
                        .font(.system(size: 14).monospacedDigit())
                        .foregroundStyle(WB.text2)
                    switch transfer.state {
                        case .running:
                            Button(String(localizable: .workbenchCancel)) { manager.cancelTransfer(transfer.id) }
                                .font(.caption)
                        case .paused where transfer.resumable:
                            Button(String(localizable: .workbenchResume)) { manager.resumeTransfer(transfer.id) }
                                .font(.caption)
                        case .paused, .done, .cancelled:
                            EmptyView()
                    }
                }
                WorkbenchProgressBar(
                    fraction: transfer.fraction,
                    color: transfer.state == .done ? WB.success : WB.accent,
                    height: 6
                )
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .wbCard(radius: 10, stroke: WB.hairline)
        }
    }

    private func transferText(_ transfer: RemoteConnectionManager.Transfer) -> String {
        switch transfer.state {
            case .running:
                return "\(Int(transfer.fraction * 100))% · \(transfer.route)"
            case .paused(let message):
                return message
            case .done:
                return transfer.doneText
            case .cancelled:
                return String(localizable: .workbenchTransferCancelled)
        }
    }
}

/// Under the file tree while anything is transferring, so its progress shows whatever
/// the center is showing (the transfers panel lives there): the newest two, and how
/// many more.
struct WorkbenchActiveTransfersView: View {
    let transfers: [RemoteConnectionManager.Transfer]

    @ObservedObject private var manager = RemoteConnectionManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(transfers.prefix(2)) { transfer in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Image(systemName: transfer.symbolName)
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(WB.icon)
                            .accessibilityLabel(Text(transfer.directionTitle))
                        Text(transfer.name)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(WB.text)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        switch transfer.state {
                            case .paused where transfer.resumable:
                                Button(String(localizable: .workbenchResume)) { manager.resumeTransfer(transfer.id) }
                                    .font(.system(size: 13, weight: .semibold))
                                    .frame(minHeight: 32)
                            case .running:
                                Button(String(localizable: .workbenchCancel)) { manager.cancelTransfer(transfer.id) }
                                    .font(.system(size: 13, weight: .semibold))
                                    .frame(minHeight: 32)
                            default:
                                EmptyView()
                        }
                    }
                    Text(transfer.activeText)
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(WB.text2)
                        .lineLimit(1)
                    WorkbenchProgressBar(fraction: transfer.fraction, height: 6)
                }
            }
            if transfers.count > 2 {
                Text(localizable: .workbenchMoreTransfers(String(transfers.count - 2)))
                    .font(.system(size: 12))
                    .foregroundStyle(WB.text2)
            }
        }
    }
}

extension RemoteConnectionManager.Transfer {
    /// Running, or stopped part way.
    var isActive: Bool {
        switch state {
            case .running, .paused: return true
            case .done, .cancelled: return false
        }
    }

    /// "37% · 110 MB / 300 MB · lab → backup", or why it stopped.
    var activeText: String {
        if case .paused(let message) = state { return message }
        var parts = ["\(Int(fraction * 100))%"]
        if totalBytes > 0 {
            parts.append(transferredBytes.formatted(.byteCount(style: .file)) + " / " + totalBytes.formatted(.byteCount(style: .file)))
        }
        parts.append(route)
        return parts.joined(separator: " · ")
    }

    var symbolName: String {
        switch direction {
            case .download: return "arrow.down"
            case .upload: return "arrow.up"
            case .relay: return "arrow.right"
        }
    }

    var directionTitle: String {
        switch direction {
            case .download: return String(localizable: .workbenchDownload)
            case .upload: return String(localizable: .workbenchUpload)
            case .relay: return String(localizable: .workbenchCopy)
        }
    }

    /// The host it's going on with: "lab", or "lab → backup" for a copy between hosts.
    var route: String {
        guard let source else { return hostName }
        return "\(source.hostName) → \(hostName)"
    }

    /// "已上传到 lab", "已复制到 lab", or where on this device a download went:
    /// "已保存到 这台设备 › Downloads".
    @MainActor var doneText: String {
        if direction == .relay { return String(localizable: .workbenchCopyDone(hostName)) }
        guard direction == .download else { return String(localizable: .workbenchUploadDone(hostName)) }
        let root = RemoteLocalFiles.rootURL.path
        let folder = RemoteLocalFiles.canonical(localURL).deletingLastPathComponent().path
        let inside = folder.hasPrefix(root + "/") ? folder.dropFirst(root.count + 1).split(separator: "/").map(String.init) : []
        let place = ([String(localizable: .workbenchThisDevice)] + inside).joined(separator: " › ")
        return String(localizable: .workbenchDownloadSavedTo(place))
    }
}
/// The prototype's flat progress bar: a light track and a rounded fill.
struct WorkbenchProgressBar: View {
    let fraction: Double
    var color: Color = WB.accent
    var height: CGFloat = 8

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(WB.trackSoft)
                Capsule().fill(color)
                    .frame(width: max(height, proxy.size.width * min(1, max(0, fraction))))
            }
        }
        .frame(height: height)
    }
}
