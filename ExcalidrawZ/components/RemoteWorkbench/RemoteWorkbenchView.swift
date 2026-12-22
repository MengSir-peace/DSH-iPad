//
//  RemoteWorkbenchView.swift
//  ExcalidrawZ
//
//  iPad 的远程工作台:左侧主机 / 文件,中间标签页,右侧 Agent。
//  没有打开任何标签时,Agent 对话铺满侧栏以外的区域;打开文件后收到右侧。
//  竖屏、分屏一半时左栏变成抽屉;三分之一分屏和侧拉时三块用顶部分段一次显示一块。
//

import SwiftUI

struct RemoteWorkbenchView: View {
    static let dockedAgentWidth: CGFloat = 380

    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var llmState: LLMStateObject
    @StateObject private var workbench = RemoteWorkbenchState()
    @StateObject private var agent = WorkbenchAgentController()
    @ObservedObject private var hub = CloudHub.shared

    /// 380pt in landscape; narrower windows (portrait, split view) keep more room for the file.
    static func dockedAgentWidth(forWindowWidth width: CGFloat) -> CGFloat {
        min(dockedAgentWidth, max(300, (width * 0.32).rounded()))
    }

    var body: some View {
        VStack(spacing: 0) {
            if workbench.layout == .narrow {
                WorkbenchPaneSwitcher()
            }
            GeometryReader { proxy in
                let layout = RemoteWorkbenchState.layout(forWidth: proxy.size.width)
                // The tabs and the sidebar keep their place in the tree across layouts, so
                // resizing a split doesn't reload the open file.
                ZStack(alignment: .topLeading) {
                    HStack(spacing: 0) {
                        if workbench.hasTabs {
                            WorkbenchCenter()
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .narrowWindowPane(.editor, of: workbench, in: layout)
                                // It fades itself in and out, around the resize.
                                .transition(.identity)
                            if layout != .narrow {
                                Rectangle().fill(WB.border).frame(width: 1).ignoresSafeArea(edges: .top)
                            }
                        }
                        if layout != .narrow {
                            let agentWidth = Self.dockedAgentWidth(forWindowWidth: proxy.size.width)
                            WorkbenchAgentPanel(isFullWidth: !workbench.hasTabs)
                                .frame(width: workbench.hasTabs ? agentWidth : nil)
                                .frame(maxWidth: workbench.hasTabs ? agentWidth : .infinity, maxHeight: .infinity)
                                // Anything too wide is cut here instead of spilling over the file.
                                .clipped()
                                // The clip cuts the panel's own background off at the status bar;
                                // this one reaches under it, so no black strip shows above the panel.
                                .background(workbench.hasTabs ? WB.dockedAgent : WB.surface)
                        }
                    }
                    // What shows through while the file fades.
                    .background(WB.surface)
                    // The first file opening or the last closing resizes the conversation at once:
                    // animated, every reply's text view would lay itself out again on every frame.
                    .transaction(value: workbench.hasTabs) { $0.animation = nil }
                    .padding(.leading, layout == .wide ? WB.sidebarWidth : 0)

                    if layout == .narrow {
                        // As wide as the window, laid out like the docked agent.
                        WorkbenchAgentPanel(isFullWidth: false)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .narrowWindowPane(.agent, of: workbench, in: layout)
                    }
                    if layout == .medium, workbench.isSidebarDrawerOpen {
                        Color.black.opacity(0.18)
                            .ignoresSafeArea()
                            .onTapGesture { workbench.isSidebarDrawerOpen = false }
                            .transition(.opacity)
                            .accessibilityHidden(true)
                    }
                    sidebar(in: layout)
                }
                // Approvals from conversations other devices started on a host this one is connected to.
                .overlay(alignment: .bottomTrailing) {
                    HostApprovalInboxView()
                }
                .onChange(of: layout, initial: true) { _, layout in
                    workbench.layout = layout
                }
            }
            .animation(.snappy(duration: 0.32), value: workbench.hasTabs)
            .animation(.snappy(duration: 0.28), value: workbench.isSidebarDrawerOpen)
            WorkbenchStatusBar()
        }
        // The status bar sits in the home-indicator strip instead of above it; its text hugs
        // the two sides, the indicator is in the middle.
        .ignoresSafeArea(.container, edges: .bottom)
        .environmentObject(workbench)
        .environmentObject(agent)
        .fixedModal(isPresented: $workbench.isAddHostPresented, size: CGSize(width: 580, height: 640)) {
            AddRemoteHostSheet()
                .environmentObject(workbench)
        }
        .fixedModal(
            isPresented: Binding(get: { hub.prompt != nil }, set: { if !$0 { hub.prompt = nil } }),
            size: hub.prompt?.size ?? CGSize(width: 480, height: 400)
        ) {
            if let prompt = hub.prompt {
                WorkbenchCloudPromptCard(prompt: prompt)
            }
        }
        .onReceive(hub.$trees) { trees in
            for (id, tree) in trees {
                if let workspace = hub.workspace(id) { workbench.syncedFolderChanged(workspace, tree: tree) }
            }
        }
        // A folder that moves without a new revision still changes what an open file says it is.
        .onReceive(hub.$states) { states in
            for workspace in states.values.compactMap(\.workspace) {
                if let tree = hub.trees[workspace.id] { workbench.syncedFolderChanged(workspace, tree: tree) }
            }
        }
        .onAppear {
            #if DEBUG
            CloudSettings.applyUITestEnvironment()
            #endif
            agent.attach(llmState: llmState, workbench: workbench)
            hub.start()
            HostApprovalInbox.shared.start()
        }
        .onDisappear {
            hub.stop()
            HostApprovalInbox.shared.stop()
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
                case .background:
                    RemoteConnectionManager.shared.suspendAll()
                    HostApprovalInbox.shared.stop()
                case .active:
                    RemoteConnectionManager.shared.resumeAll()
                    HostApprovalInbox.shared.start()
                    workbench.endStaleDrop()
                default: break
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .remoteFilesDidUpload)) { notification in
            if let id = notification.object as? UUID, let path = notification.userInfo?["path"] as? String {
                workbench.markRemoteFileAdded(path, on: id)
            }
        }

    }

    /// Beside the tabs when wide, a drawer when medium, the browse pane when narrow.
    private func sidebar(in layout: RemoteWorkbenchState.Layout) -> some View {
        let isDrawer = layout == .medium
        let isPutAway = isDrawer && !workbench.isSidebarDrawerOpen
        return WorkbenchSidebar(width: layout == .narrow ? nil : WB.sidebarWidth)
            .shadow(color: .black.opacity(isDrawer && !isPutAway ? 0.18 : 0), radius: 16, x: 4)
            .offset(x: isPutAway ? -(WB.sidebarWidth + 24) : 0)
            .allowsHitTesting(!isPutAway)
            .accessibilityHidden(isPutAway)
            .narrowWindowPane(.browse, of: workbench, in: layout)
    }
}

// MARK: - Narrow windows

/// Above a narrow window: which of sidebar, tabs and agent it shows.
struct WorkbenchPaneSwitcher: View {
    @EnvironmentObject private var workbench: RemoteWorkbenchState

    var body: some View {
        var items = [WBSegmented<RemoteWorkbenchState.Pane>.Item(value: .browse, title: String(localizable: .workbenchPaneBrowse))]
        if workbench.hasTabs {
            items.append(.init(value: .editor, title: String(localizable: .workbenchPaneEditor)))
        }
        items.append(.init(value: .agent, title: "Agent"))
        return WBSegmented(items: items, selection: $workbench.narrowPane, height: 32, fontSize: 13)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(WB.sidebar)
            .overlay(alignment: .bottom) {
                Rectangle().fill(WB.border).frame(height: 1)
            }
            .animation(.snappy(duration: 0.25), value: workbench.hasTabs)
    }
}

/// Opens the sidebar drawer; only a medium window has one.
struct WorkbenchSidebarButton: View {
    @EnvironmentObject private var workbench: RemoteWorkbenchState

    var body: some View {
        if workbench.layout == .medium {
            Button {
                workbench.isSidebarDrawerOpen.toggle()
            } label: {
                Image(systemName: "sidebar.left")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(WB.icon)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(localizable: .workbenchToggleSidebar))
        }
    }
}

private extension View {
    /// In a narrow window, shown only while `pane` is picked; kept alive meanwhile, so the
    /// open file and the conversation are where they were when picked again.
    func narrowWindowPane(
        _ pane: RemoteWorkbenchState.Pane,
        of workbench: RemoteWorkbenchState,
        in layout: RemoteWorkbenchState.Layout
    ) -> some View {
        let isShown = layout != .narrow || workbench.narrowPane == pane
        return self
            .opacity(isShown ? 1 : 0)
            .allowsHitTesting(isShown)
            .accessibilityHidden(!isShown)
    }
}

// MARK: - Status bar

struct WorkbenchStatusBar: View {
    @EnvironmentObject private var workbench: RemoteWorkbenchState
    @EnvironmentObject private var agent: WorkbenchAgentController
    /// Observed for the connection states and the running transfer.
    @ObservedObject private var manager = RemoteConnectionManager.shared
    @ObservedObject private var hostStore = RemoteHostStore.shared
    @ObservedObject private var hub = CloudHub.shared
    @ObservedObject private var handoff = HandoffStore.shared

    /// A synced task says where its folder works; everything else, what's shown in the tree.
    private var connection: WorkbenchHostSummary.Connection {
        if let cloud = handoff.record(for: agent.conversationID)?.cloud, handoff.isRemote(agent.conversationID),
           let workspace = hub.workspace(cloud.workspaceID) {
            return WorkbenchHostSummary.Connection(text: hub.name(of: workspace) + " · " + hub.statusText(for: workspace), color: workspace.statusColor, route: nil)
        }
        return WorkbenchHostSummary.connection(hosts: workbench.shownHosts)
    }

    var body: some View {
        let connection = connection
        HStack(spacing: 16) {
            HStack(spacing: 6) {
                WBStatusDot(color: connection.color, size: 8)
                Text(connection.text).lineLimit(1)
            }
            // A narrow window keeps the connection and what's transferring.
            if let route = connection.route, !isNarrow {
                Text(route).lineLimit(1)
            }
            Spacer(minLength: 0)
            if let transfer = manager.transfers.first(where: { $0.state == .running }) {
                let percent = String(Int(transfer.fraction * 100))
                switch transfer.direction {
                    case .upload: Text(localizable: .workbenchStatusUploading(transfer.name, percent)).lineLimit(1)
                    case .download: Text(localizable: .workbenchStatusDownloading(transfer.name, percent)).lineLimit(1)
                    case .relay: Text(localizable: .workbenchStatusCopying(transfer.name, percent)).lineLimit(1)
                }
            }
            // The model the open conversation's turns run on, once known.
            if !isNarrow, let model = handoff.modelName(for: agent.conversationID), !model.isEmpty {
                Text(model).lineLimit(1)
            }
        }
        .font(.system(size: 13))
        .foregroundStyle(WB.text2)
        .padding(.horizontal, 16)
        .frame(height: 30)
        .background(WB.sidebar)
        .overlay(alignment: .top) {
            Rectangle().fill(WB.border).frame(height: 1)
        }
    }

    private var isNarrow: Bool { workbench.layout == .narrow }

}
