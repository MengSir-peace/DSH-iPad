//
//  WorkbenchSidebar.swift
//  ExcalidrawZ
//
//  工作台左栏:文件 / 主机两个分段。文件树按云盘和远程主机分段,勾选的一起显示,
//  每段可以折叠;云盘在最上面。云盘和主机在「主机」里是同一种卡片,Agent 权限也在那里改。
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct WorkbenchSidebar: View {
    /// nil: as wide as there is room (a narrow window's browse pane).
    var width: CGFloat? = WB.sidebarWidth

    @EnvironmentObject private var workbench: RemoteWorkbenchState

    var body: some View {
        VStack(spacing: 0) {
            // Two bands as tall as the tab strip (44) and the file toolbar (52) beside them, so the rows line up.
            HStack(spacing: 8) {
                Text(localizable: .workbenchTitle)
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(WB.text)
                WBBadge(text: "DSH-iPad")
                Spacer(minLength: 0)
                // The button is 44pt wide for the touch target, its glyph about 16pt in the middle.
                // The glyph stops 4pt short of the segmented control's edge: a gear touches its
                // bounding box only with its teeth, so flush looks too far right.
                settingsButton
                    .padding(.trailing, -10)
            }
            .padding(.leading, 16)
            .padding(.trailing, 12)
            .frame(height: WB.headerBandHeight)

            WBSegmented(
                items: [
                    WBSegmented<RemoteWorkbenchState.Segment>.Item(value: .files, title: String(localizable: .workbenchSegmentFiles)),
                    WBSegmented<RemoteWorkbenchState.Segment>.Item(value: .hosts, title: String(localizable: .workbenchSegmentHosts))
                ],
                selection: $workbench.segment
            )
            .padding(.horizontal, 12)
            .frame(height: WB.toolbarBandHeight)

            switch workbench.segment {
                case .files: WorkbenchFilesPane()
                case .hosts: WorkbenchHostsPane()
            }
        }
        .frame(width: width)
        .frame(maxWidth: width == nil ? .infinity : nil, maxHeight: .infinity, alignment: .top)
        .background(WB.sidebar)
        .overlay(alignment: .trailing) {
            // Up through the status bar, like the background beside it.
            Rectangle().fill(WB.border).frame(width: 1).ignoresSafeArea(edges: .top)
        }
    }

    private var settingsButton: some View {
        Button {
            SettingsRouter.shared.requestOpen(.general)
        } label: {
            Image(systemName: "gearshape")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(WB.icon)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(localizable: .settingsName))
    }
}

// MARK: - Host helpers

/// Display info for a saved host, shared by the switcher and the list.
struct WorkbenchHostInfo: Identifiable {
    let selection: WorkbenchHostSelection
    let name: String
    let address: String
    /// One or two words for the card ("已连接", "连接失败").
    let statusShort: String
    /// Full status, including a failure reason.
    let status: String
    let dotColor: Color
    let isFailed: Bool

    var id: WorkbenchHostSelection { selection }

    @MainActor
    static func all() -> [WorkbenchHostInfo] {
        RemoteHostStore.shared.hosts.map(remote)
    }

    @MainActor
    static func info(for selection: WorkbenchHostSelection) -> WorkbenchHostInfo {
        switch selection {
            case .remote(let id):
                if let host = RemoteHostStore.shared.host(id: id) { return remote(host) }
                // Deleted while still on screen.
                return WorkbenchHostInfo(selection: selection, name: "?", address: "", statusShort: "", status: "", dotColor: WB.offline, isFailed: false)
        }
    }

    @MainActor
    static func remote(_ host: RemoteHost) -> WorkbenchHostInfo {
        let short: String
        let status: String
        let color: Color
        var failed = false
        switch RemoteConnectionManager.shared.status(for: host.id) {
            case .connected(let address):
                short = String(localizable: .workbenchStatusShortConnected)
                status = String(localizable: .workbenchStatusConnected(address))
                color = WB.online
            case .connecting:
                short = String(localizable: .workbenchStatusConnecting)
                status = short
                color = WB.warning
            case .failed(let message):
                short = String(localizable: .workbenchStatusShortFailed)
                status = message
                color = WB.danger
                failed = true
            case .disconnected:
                short = String(localizable: .workbenchStatusDisconnected)
                status = short
                color = WB.offline
        }
        return WorkbenchHostInfo(
            selection: .remote(host.id),
            name: host.name,
            address: host.displayAddress,
            statusShort: short,
            status: status,
            dotColor: color,
            isFailed: failed
        )
    }
}

struct WorkbenchHostIcon: View {
    var isCurrent = true
    var systemName = "server.rack"

    var body: some View {
        WBIconTile(
            systemName: systemName,
            foreground: isCurrent ? WB.accentText : WB.text2,
            background: isCurrent ? WB.accentSoft : WB.chip
        )
    }
}

// MARK: - Files

struct WorkbenchFilesPane: View {
    @EnvironmentObject private var workbench: RemoteWorkbenchState
    @ObservedObject private var hostStore = RemoteHostStore.shared
    @ObservedObject private var manager = RemoteConnectionManager.shared
    @ObservedObject private var hub = CloudHub.shared
    @ObservedObject private var cloudSettings = CloudSettings.shared
    @ObservedObject private var edits = CloudFolderEdits.shared
    @State private var showsHostMenu = false
    /// A synced folder the open picker uploads to, instead of `pickerFolder`.
    @State private var syncedImport: CloudFolderEdits.Target?
    /// A drive's chip was tapped: scroll to its section.
    @State private var driveJump: (id: String, count: Int) = ("", 0)
    /// Where the open file picker imports to (`importTarget` is cleared when it closes).
    @State private var pickerFolder: WorkbenchTreeLocation?
    @State private var newFolderName = ""
    @State private var rowSpots = WorkbenchRowSpotsBox()
    /// A chip was tapped: scroll to that machine's section.
    @State private var jump: (host: WorkbenchHostSelection?, count: Int) = (nil, 0)
    /// The machine whose section is at the top of the tree; the strip keeps its chip in view.
    @State private var topHost: WorkbenchHostSelection?
    /// Each chip's place in the strip's visible width, and that width: what's cut off.
    @State private var chipFrames: [WorkbenchHostSelection: CGRect] = [:]
    @State private var stripWidth: CGFloat = 0

    var body: some View {
        VStack(spacing: 0) {
            hostStrip
                .padding(.horizontal, 12)
                .padding(.top, 4)
                .padding(.bottom, 8)
            treeView
            let active = manager.transfers.filter(\.isActive)
            if !active.isEmpty {
                WorkbenchActiveTransfersView(transfers: active)
                    .padding(12)
                    .wbCard()
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
            }
            if let preparing = workbench.preparing {
                WorkbenchPreparingView(preparing: preparing)
                    .padding(12)
                    .wbCard()
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
            }
        }
        .modifier(WorkbenchCloudEditDialogs())
        // One picker for the whole pane: SwiftUI presents none from inside a view that already has one.
        .fileImporter(
            isPresented: Binding(
                get: { workbench.importTarget != nil || edits.importInto != nil },
                set: { if !$0 { workbench.importTarget = nil; edits.importInto = nil } }
            ),
            allowedContentTypes: [.item, .folder],
            allowsMultipleSelection: true
        ) { result in
            guard case .success(let urls) = result, !urls.isEmpty else { return }
            if let target = syncedImport {
                edits.upload(urls, into: target)
            } else if let folder = pickerFolder {
                workbench.importFiles(urls, into: folder)
            }
        }
        .onChange(of: workbench.importTarget) { _, folder in
            if let folder {
                pickerFolder = folder
                syncedImport = nil
            } else {
                workbench.endMenuHighlight()
            }
        }
        .onChange(of: edits.importInto) { _, target in
            if let target {
                syncedImport = target
                pickerFolder = nil
            }
        }
        .alert(
            String(localizable: .workbenchNewFolder),
            isPresented: Binding(
                get: { workbench.newFolderParent != nil },
                set: { if !$0 { workbench.newFolderParent = nil } }
            )
        ) {
            TextField(String(localizable: .workbenchFolderNamePlaceholder), text: $newFolderName)
            Button(String(localizable: .workbenchCreate)) {
                if let parent = workbench.newFolderParent {
                    workbench.makeFolder(named: newFolderName, in: parent)
                }
            }
            Button(String(localizable: .workbenchCancel), role: .cancel) {}
        }
        .onChange(of: workbench.newFolderParent) { _, parent in
            if parent != nil {
                newFolderName = String(localizable: .workbenchUntitledFolder)
            } else {
                workbench.endMenuHighlight()
            }
        }
        .alert(
            workbench.confirmation?.title ?? "",
            isPresented: Binding(
                get: { workbench.confirmation != nil },
                set: { if !$0 { workbench.confirmation = nil } }
            ),
            presenting: workbench.confirmation
        ) { confirmation in
            Button(confirmation.actionTitle) { confirmation.perform() }
            Button(String(localizable: .workbenchCancel), role: .cancel) {}
        } message: { confirmation in
            Text(confirmation.message)
        }
        .alert(
            workbench.alert?.title ?? "",
            isPresented: Binding(
                get: { workbench.alert != nil },
                set: { if !$0 { workbench.alert = nil } }
            ),
            presenting: workbench.alert
        ) { _ in
        } message: { alert in
            Text(alert.message)
        }
        // A machine joined, or a root changed: list what isn't listed yet.
        .task(id: workbench.shownHosts) {
            await workbench.ensureRootLoaded()
        }
        .task(id: workbench.remoteRoots) {
            await workbench.ensureRootLoaded()
        }
        // Connected from somewhere else (hosts page, heartbeat reconnect): load what the failed attempt couldn't.
        .task(id: connectedShownHosts) {
            await workbench.ensureRootLoaded()
        }
    }

    private var connectedShownHosts: Set<UUID> {
        Set(workbench.shownHosts.compactMap { host -> UUID? in
            guard case .remote(let id) = host, manager.status(for: id).isConnected else { return nil }
            return id
        })
    }

    // MARK: Host strip

    /// The shown machines as chips (tap one to jump to its section), and the picker. Chips
    /// that don't fit fade out at the edge, and "+N" says how many are past it.
    private var hostStrip: some View {
        let hosts = workbench.shownHosts
        let frames = hosts.compactMap { host in chipFrames[host].map { (host, $0) } }
        let hidden = Self.hiddenChips(frames, width: stripWidth)
        let cut = Self.cutChips(frames, width: stripWidth)
        return HStack(spacing: 6) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(cloudSettings.shownDrives) { drive in
                            driveChip(WorkbenchDriveInfo.make(drive))
                        }
                        ForEach(hosts, id: \.self) { host in
                            hostChip(WorkbenchHostInfo.info(for: host))
                                .id(host)
                                .onGeometryChange(for: CGRect.self) { $0.frame(in: .scrollView) } action: { chipFrames[host] = $0 }
                        }
                    }
                    .padding(.vertical, 6)
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { stripWidth = $0 }
                .mask {
                    HStack(spacing: 0) {
                        LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                            .frame(width: cut.before ? 18 : 0)
                        Rectangle()
                        LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: cut.after ? 24 : 0)
                    }
                }
                .onChange(of: topHost) { _, host in
                    guard let host else { return }
                    withAnimation { proxy.scrollTo(host) }
                }
            }
            if hidden.after > 0 {
                Button {
                    showsHostMenu = true
                } label: {
                    Text(verbatim: "+\(hidden.after)")
                        .font(.system(size: 13, weight: .semibold).monospacedDigit())
                        .foregroundStyle(WB.text2)
                        .padding(.horizontal, 8)
                        .frame(minHeight: 28)
                        .background(Capsule().fill(WB.chip))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(localizable: .workbenchMoreHosts(String(hidden.after))))
            }
            Button {
                showsHostMenu = true
            } label: {
                Image(systemName: "checklist")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(WB.icon)
                    .frame(width: 40, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(localizable: .workbenchChooseHosts))
            .popover(isPresented: $showsHostMenu, arrowEdge: .top) {
                hostMenu
                    .presentationCompactAdaptation(.popover)
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 2)
        .frame(minHeight: 48)
        .wbCard()
    }

    private func hostChip(_ info: WorkbenchHostInfo) -> some View {
        Button {
            workbench.setCollapsed(info.selection, false)
            jump = (info.selection, jump.count + 1)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "server.rack")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(WB.text2)
                Text(verbatim: Self.chipName(info.name))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(WB.text)
                    .lineLimit(1)
                WBStatusDot(color: info.dotColor)
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 32)
            .background(RoundedRectangle(cornerRadius: 8).fill(WB.chip))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(localizable: .workbenchJumpToHost(info.name)))
        .accessibilityHint(Text(info.status))
    }

    /// A drive's chip, like a host's: jumps to its section.
    private func driveChip(_ info: WorkbenchDriveInfo) -> some View {
        Button {
            hub.setCollapsed(CloudHub.sectionKey(info.id), false)
            driveJump = (info.id, driveJump.count + 1)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "externaldrive.badge.icloud")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(WB.remote)
                Text(verbatim: Self.chipName(info.name))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(WB.text)
                    .lineLimit(1)
                WBStatusDot(color: info.dotColor)
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 32)
            .background(RoundedRectangle(cornerRadius: 8).fill(WB.chip))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(localizable: .workbenchJumpToHost(info.name)))
        .accessibilityHint(Text(info.status))
    }

    nonisolated static func driveSectionID(_ driveID: String) -> String { "section|drive|" + driveID }

    /// A chip's name, cut short so one long name can't push the others out: about 14
    /// Latin letters' worth (a CJK character counts two).
    nonisolated static func chipName(_ name: String, limit: Int = 14) -> String {
        func weight(_ character: Character) -> Int { character.unicodeScalars.allSatisfy(\.isASCII) ? 1 : 2 }
        guard name.reduce(0, { $0 + weight($1) }) > limit else { return name }
        var kept = ""
        var used = 1
        for character in name {
            used += weight(character)
            if used > limit { break }
            kept.append(character)
        }
        return kept.trimmingCharacters(in: .whitespaces) + "…"
    }

    /// How many chips are mostly out of view before and after what's visible of the strip
    /// (`width` wide), from each chip's frame in it. One cut off at the edge but mostly in
    /// view still reads as there; the edge fades whenever any is cut off.
    nonisolated static func hiddenChips(_ frames: [(WorkbenchHostSelection, CGRect)], width: CGFloat) -> (before: Int, after: Int) {
        guard width > 0 else { return (0, 0) }
        let before = frames.filter { $0.1.midX < 0 }.count
        let after = frames.filter { $0.1.midX > width }.count
        return (before, after)
    }

    /// Whether any chip is cut off at the start or the end: that edge fades.
    nonisolated static func cutChips(_ frames: [(WorkbenchHostSelection, CGRect)], width: CGFloat) -> (before: Bool, after: Bool) {
        guard width > 0 else { return (false, false) }
        return (frames.contains { $0.1.minX < -1 }, frames.contains { $0.1.maxX > width + 1 })
    }

    /// Every drive and machine with its status; the shown ones are checked, tapping toggles. Then "管理主机…".
    private var hostMenu: some View {
        WBMenuPanel(title: String(localizable: .workbenchShownHostsTitle)) {
            ForEach(cloudSettings.drives) { drive in
                let info = WorkbenchDriveInfo.make(drive)
                let isShown = cloudSettings.isShown(drive.id)
                WBMenuRow(isSelected: isShown) {
                    cloudSettings.setShown(drive.id, !isShown)
                } content: {
                    HStack(spacing: 10) {
                        WBIconTile(
                            systemName: "externaldrive.badge.icloud",
                            size: 30,
                            radius: 8,
                            iconSize: 15,
                            foreground: WB.text2,
                            background: WB.chip
                        )
                        VStack(alignment: .leading, spacing: 0) {
                            Text(info.name)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(WB.text)
                                .lineLimit(1)
                            HStack(spacing: 5) {
                                WBStatusDot(color: info.dotColor)
                                Text(info.status).lineLimit(1)
                            }
                            .font(.system(size: 12.5))
                            .foregroundStyle(info.isFailed ? WB.danger : WB.text3)
                        }
                        Spacer(minLength: 0)
                    }
                }
                // The last one shown stays.
                .disabled(!RemoteWorkbenchState.canHide(isShown: isShown, hostsShown: workbench.shownHosts.count, drivesShown: cloudSettings.shownDrives.count))
                .accessibilityIdentifier("hosts.menu.drive.\(drive.name)")
            }
            ForEach(WorkbenchHostInfo.all()) { info in
                let isShown = workbench.isShown(info.selection)
                WBMenuRow(isSelected: isShown) {
                    workbench.setShown(info.selection, !isShown)
                } content: {
                    HStack(spacing: 10) {
                        WBIconTile(
                            systemName: "server.rack",
                            size: 30,
                            radius: 8,
                            iconSize: 15,
                            foreground: WB.text2,
                            background: WB.chip
                        )
                        VStack(alignment: .leading, spacing: 0) {
                            Text(info.name)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(WB.text)
                                .lineLimit(1)
                            HStack(spacing: 5) {
                                WBStatusDot(color: info.dotColor)
                                Text(info.status).lineLimit(1)
                            }
                            .font(.system(size: 12.5))
                            .foregroundStyle(info.isFailed ? WB.danger : WB.text3)
                        }
                        Spacer(minLength: 0)
                    }
                }
                // The last one shown stays.
                .disabled(!RemoteWorkbenchState.canHide(isShown: isShown, hostsShown: workbench.shownHosts.count, drivesShown: cloudSettings.shownDrives.count))
            }
            Text(localizable: .workbenchShownHostsFooter)
                .font(.system(size: 12.5))
                .foregroundStyle(WB.text3)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 10)
                .padding(.top, 6)
            WBMenuFooterButton(title: String(localizable: .workbenchManageHostsEllipsis)) {
                showsHostMenu = false
                workbench.segment = .hosts
            }
        }
    }

    // MARK: Tree

    /// One section per shown machine: its header (pinned while its rows scroll), then its rows.
    private var treeView: some View {
        let hosts = workbench.shownHosts
        return GeometryReader { geometry in
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                        // Each shown drive: one section, like a disk, its folders inside.
                        ForEach(cloudSettings.shownDrives) { drive in
                            Section {
                                WorkbenchDriveSectionBody(drive: drive)
                            } header: {
                                WorkbenchDriveSectionHeader(drive: drive)
                                    .id(Self.driveSectionID(drive.id))
                            }
                        }
                        ForEach(hosts, id: \.self) { host in
                            Section {
                                sectionBody(host)
                            } header: {
                                WorkbenchHostSectionHeader(host: host)
                                    .id(Self.sectionID(host))
                            }
                        }
                        if hosts.isEmpty, cloudSettings.shownDrives.isEmpty {
                            noHosts
                        }
                    }
                    // A drag over a folder (or anything shown inside it) lights up the folder
                    // with its contents, as one block: that's where the item goes. A machine's
                    // top is its header with everything under it. The fill goes under
                    // the rows, the border over them so no row hides part of it.
                    .backgroundPreferenceValue(WorkbenchRowFrames.self) { spots in
                        dropBlock(spots) { RoundedRectangle(cornerRadius: 8).fill(WB.accentSoft) }
                    }
                    .overlayPreferenceValue(WorkbenchRowFrames.self) { spots in
                        dropBlock(spots) { RoundedRectangle(cornerRadius: 8).strokeBorder(WB.accent, lineWidth: 1.5) }
                            .allowsHitTesting(false)
                    }
                    .onPreferenceChange(WorkbenchRowFrames.self) { spots in
                        rowSpots.spots = spots
                        if let host = Self.topHost(spots.values), host != topHost { topHost = host }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 16)
                    // Tapping empty space under the rows (rows take their own taps) selects the top again.
                    .frame(minHeight: geometry.size.height, alignment: .top)
                    .contentShape(Rectangle())
                    .onTapGesture { workbench.clearSelection() }
                }
                .refreshable {
                    await workbench.refresh()
                }
                .coordinateSpace(name: WorkbenchRowFrames.space)
                .onDrop(
                    of: [.workbenchItem, .item],
                    delegate: WorkbenchTreeDropDelegate(lastRoot: lastRoot(hosts), rows: rowSpots, workbench: workbench)
                )
                .onChange(of: jump.count) { _, _ in
                    guard let host = jump.host else { return }
                    withAnimation { proxy.scrollTo(Self.sectionID(host), anchor: .top) }
                }
                .onChange(of: driveJump.count) { _, _ in
                    withAnimation { proxy.scrollTo(Self.driveSectionID(driveJump.id), anchor: .top) }
                }
            }
        }
    }

    /// No machine added yet: what the tree is for, and the way to add one.
    private var noHosts: some View {
        VStack(alignment: .leading, spacing: 10) {
            WorkbenchTreeNote(text: String(localizable: .workbenchNoHostsHint))
            Button {
                workbench.isAddHostPresented = true
            } label: {
                Label(String(localizable: .workbenchAddHost), systemImage: "plus")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(WBOutlineButtonStyle(fontSize: 15))
            .padding(.horizontal, 12)
        }
        .padding(.top, 8)
    }

    /// The top of the last section, which the space under every row drops into; nil until
    /// it's listed (a remote host's top is only known once connected).
    private func lastRoot(_ hosts: [WorkbenchHostSelection]) -> WorkbenchTreeLocation? {
        guard let host = hosts.last else { return nil }
        let root = workbench.rootPath(for: host)
        guard workbench.children(of: root, in: host) != nil else { return nil }
        return WorkbenchTreeLocation(host: host, path: root)
    }

    /// The machine whose rows are just under the pinned header at the tree's top, from the
    /// rows' places; nil when no row is there (keep the last one).
    nonisolated static func topHost<S: Sequence>(_ spots: S, below y: CGFloat = 52) -> WorkbenchHostSelection? where S.Element == WorkbenchRowSpot {
        spots.first { $0.frame.minY <= y && y < $0.frame.maxY }?.host
    }

    static func sectionID(_ host: WorkbenchHostSelection) -> String {
        "section|" + RemoteWorkbenchState.key(host, "")
    }

    /// A machine's rows (none while its section is folded), with what's known about its root.
    @ViewBuilder
    private func sectionBody(_ host: WorkbenchHostSelection) -> some View {
        if !workbench.isCollapsed(host) {
            let root = workbench.rootPath(for: host)
            let children = workbench.children(of: root, in: host)
            if case .remote(let id) = host {
                connectRow(id)
            }
            if let error = workbench.error(for: root, in: host), children == nil {
                WorkbenchTreeNote(text: error, isError: true)
            } else if children == nil {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(20)
            } else if children?.isEmpty == true {
                WorkbenchTreeNote(text: String(localizable: .workbenchEmptyFolder))
            }
            ForEach(workbench.visibleRows(for: host)) { row in
                WorkbenchTreeRow(host: host, node: row.node, depth: row.depth)
                if row.node.isDirectory, workbench.isExpanded(row.node, in: host) {
                    if let error = workbench.error(for: row.node.path, in: host), workbench.children(of: row.node.path, in: host) == nil {
                        WorkbenchTreeNote(text: error, isError: true)
                            .padding(.leading, WorkbenchTreeRow.indent(row.depth + 1) + 22)
                    } else if workbench.isLoading(row.node.path, in: host), workbench.children(of: row.node.path, in: host) == nil {
                        ProgressView()
                            .padding(.leading, WorkbenchTreeRow.indent(row.depth + 1) + 22)
                            .padding(.vertical, 6)
                    }
                }
            }
            Color.clear.frame(height: 8)
        }
    }

    /// "连接" under a remote machine's header while it isn't connected (connecting shows
    /// the root's spinner; a failure its message).
    @ViewBuilder
    private func connectRow(_ id: UUID) -> some View {
        let status = manager.status(for: id)
        if !status.isConnected, status != .connecting {
            Button {
                Task { await workbench.refresh(.remote(id)) }
            } label: {
                Label(String(localizable: .workbenchConnect), systemImage: "bolt.horizontal")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(WBOutlineButtonStyle(fontSize: 15))
            .padding(.horizontal, 2)
            .padding(.vertical, 6)
        }
    }

    /// `shape` over the rows of the folder a drag would drop into, as one block (for a
    /// machine's top: its header and every row).
    private static func isAtOrUnder(_ path: String, _ folder: String) -> Bool {
        path == folder || path.hasPrefix(folder == "/" ? "/" : folder + "/")
    }

    private func dropBlock<Shape: View>(
        _ spots: [String: WorkbenchRowSpot],
        shape: @escaping () -> Shape
    ) -> some View {
        GeometryReader { proxy in
            // Rows are measured in the scroll view; this is drawn in its content.
            let origin = proxy.frame(in: .named(WorkbenchRowFrames.space)).origin
            if let target = workbench.dropTarget,
               let block = spots.values
                .filter({ $0.host == target.host && Self.isAtOrUnder($0.path, target.path) })
                .map({ $0.frame.offsetBy(dx: -origin.x, dy: -origin.y) })
                .reduce(nil as CGRect?, { $0?.union($1) ?? $1 }) {
                shape()
                    .frame(width: block.width, height: block.height)
                    .position(x: block.midX, y: block.midY)
            }
        }
    }
}

/// "UBUNTU-LAB · ~/" over a machine's rows: fold it up, select its top, "+" (import, new
/// folder), and the folder options (root, route, connection, hidden files, refresh).
private struct WorkbenchHostSectionHeader: View {
    let host: WorkbenchHostSelection

    @EnvironmentObject private var workbench: RemoteWorkbenchState
    @ObservedObject private var hostStore = RemoteHostStore.shared
    @ObservedObject private var manager = RemoteConnectionManager.shared

    var body: some View {
        let info = WorkbenchHostInfo.info(for: host)
        let collapsed = workbench.isCollapsed(host)
        let root = workbench.rootPath(for: host)
        HStack(spacing: 0) {
            Button {
                withAnimation(.snappy(duration: 0.2)) { workbench.setCollapsed(host, !collapsed) }
            } label: {
                Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(WB.icon)
                    .frame(width: 28, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(localizable: collapsed ? .workbenchExpandHost(info.name) : .workbenchCollapseHost(info.name)))
            // The top of the tree, selectable like a folder.
            Button {
                workbench.clearSelection()
            } label: {
                HStack(spacing: 6) {
                    WBStatusDot(color: info.dotColor)
                    Text(verbatim: headerText(info))
                        .font(.system(size: 12, weight: .semibold))
                        .kerning(0.5)
                        .foregroundStyle(WB.text3)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            plusMenu(root: root)
            optionsMenu
        }
        .padding(.leading, 2)
        .padding(.top, 4)
        .background(WB.sidebar)
        // Dropping on a header puts the item at that machine's top (once it's known).
        .background {
            if workbench.children(of: root, in: host) != nil {
                GeometryReader { proxy in
                    Color.clear.preference(key: WorkbenchRowFrames.self, value: [WorkbenchFilesPane.sectionID(host): WorkbenchRowSpot(
                        host: host,
                        path: root,
                        frame: proxy.frame(in: .named(WorkbenchRowFrames.space)),
                        dropFolder: root
                    )])
                }
            }
        }
    }

    private func headerText(_ info: WorkbenchHostInfo) -> String {
        guard case .remote(let id) = host else { return info.name.uppercased() }
        let root = workbench.remoteRoot(for: id) == .home ? "~/" : "/"
        return "\(info.name.uppercased()) · \(root)"
    }

    /// Into the selected folder (or the selected file's), named so it's clear where. A
    /// remote host is connected first: its top is only known then.
    private func plusMenu(root: String) -> some View {
        let target = workbench.targetFolder(for: host)
        let targetName = target == root ? nil : (target as NSString).lastPathComponent
        return Menu {
            Button {
                add { workbench.importTarget = $0 }
            } label: {
                Label(
                    targetName.map { String(localizable: .workbenchImportInto($0)) } ?? String(localizable: .workbenchImport),
                    systemImage: "square.and.arrow.down"
                )
            }
            Button {
                add { workbench.newFolderParent = $0 }
            } label: {
                Label(
                    targetName.map { String(localizable: .workbenchNewFolderIn($0)) } ?? String(localizable: .workbenchNewFolder),
                    systemImage: "folder.badge.plus"
                )
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(WB.icon)
                .frame(width: 44, height: 32)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(localizable: .workbenchAddLocalFiles))
    }

    private func add(_ open: @escaping (WorkbenchTreeLocation) -> Void) {
        Task {
            guard await workbench.prepareToAdd(to: host) else { return }
            open(WorkbenchTreeLocation(host: host, path: workbench.targetFolder(for: host)))
        }
    }

    private var optionsMenu: some View {
        Menu {
            if case .remote(let id) = host, let remote = hostStore.host(id: id) {
                Picker(String(localizable: .workbenchRemoteRoot), selection: Binding(
                    get: { workbench.remoteRoot(for: id) },
                    set: { workbench.setRemoteRoot($0, for: id) }
                )) {
                    Text(localizable: .workbenchRootHome).tag(RemoteWorkbenchState.RemoteRoot.home)
                    Text(localizable: .workbenchRootSystem).tag(RemoteWorkbenchState.RemoteRoot.root)
                }
                routeMenu(remote)
                connectionButton(remote)
            }
            Toggle(String(localizable: .workbenchShowHiddenFiles), isOn: $workbench.showsHiddenFiles)
            if case .remote(let id) = host {
                Toggle(String(localizable: .workbenchAutoRefresh), isOn: Binding(
                    get: { workbench.autoRefreshes(id) },
                    set: { workbench.setAutoRefresh($0, for: id) }
                ))
            }
            Button {
                Task { await workbench.refresh(host) }
            } label: {
                Label(String(localizable: .workbenchRefresh), systemImage: "arrow.clockwise")
            }
        } label: {
            Image(systemName: "line.3.horizontal.decrease")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(WB.icon)
                .frame(width: 44, height: 32)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(localizable: .workbenchFolderOptions))
    }

    /// "路线：…". A host saved with several addresses (LAN, Tailscale, a public name) is
    /// tried in order; picking one moves it first and reconnects.
    @ViewBuilder
    private func routeMenu(_ remote: RemoteHost) -> some View {
        let used: String = {
            if case .connected(let address) = manager.status(for: remote.id) { return address }
            return remote.primaryAddress
        }()
        if remote.addresses.count > 1 {
            Menu {
                ForEach(remote.addresses, id: \.self) { address in
                    Button {
                        useRoute(address, for: remote)
                    } label: {
                        if address == used {
                            Label(address, systemImage: "checkmark")
                        } else {
                            Text(verbatim: address)
                        }
                    }
                }
                Text(localizable: .workbenchRouteMenuFooter)
            } label: {
                Label(String(localizable: .workbenchRoute(used)), systemImage: "point.topleft.down.to.point.bottomright.curvepath")
            }
        } else {
            Text(localizable: .workbenchRoute(used))
        }
    }

    private func useRoute(_ address: String, for remote: RemoteHost) {
        guard remote.addresses.first != address else { return }
        var updated = remote
        updated.addresses = [address] + remote.addresses.filter { $0 != address }
        hostStore.save(updated)
        Task {
            await manager.disconnect(remote.id)
            await workbench.refresh(host)
        }
    }

    @ViewBuilder
    private func connectionButton(_ remote: RemoteHost) -> some View {
        if manager.status(for: remote.id).isConnected {
            Button {
                Task { await manager.disconnect(remote.id) }
            } label: {
                Label(String(localizable: .workbenchDisconnect), systemImage: "bolt.horizontal.circle")
            }
        } else {
            Button {
                Task { await workbench.refresh(host) }
            } label: {
                Label(String(localizable: .workbenchConnect), systemImage: "bolt.horizontal")
            }
        }
    }
}

/// A message in the tree area: empty folder, or why a folder couldn't be listed.
struct WorkbenchTreeNote: View {
    let text: String
    var isError = false

    var body: some View {
        Text(text)
            .font(.system(size: isError ? 13 : 14))
            .foregroundStyle(isError ? WB.danger : WB.text3)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .textSelection(.enabled)
    }
}

struct WorkbenchTreeRow: View {
    let host: WorkbenchHostSelection
    let node: WorkbenchNode
    let depth: Int

    @EnvironmentObject private var workbench: RemoteWorkbenchState
    @EnvironmentObject private var agent: WorkbenchAgentController
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    @State private var confirmsDelete = false

    static func indent(_ depth: Int) -> CGFloat { 10 + CGFloat(depth) * 18 }

    private var location: WorkbenchTreeLocation {
        WorkbenchTreeLocation(host: host, path: node.path)
    }

    var body: some View {
        let selected = workbench.selected == location
        // While a row's menu (or what it opened) is up, that row is lit instead of the selection.
        let lit = workbench.menuRow.map { $0 == location } ?? selected
        // Long press: the row lifts and lights up, its menu opens on the right; moving
        // then drags it instead.
        WorkbenchRowInteractions(
            content: label(selected: lit),
            accessibilityLabel: node.name,
            isSelected: selected,
            menu: menu,
            // Not while it's being deleted or moved.
            dragItem: workbench.rowActivity[location.key] == nil ? { dragItem() } : nil,
            onDragEnd: {
                workbench.dragging = nil
                workbench.setDropTarget(nil)
            },
            onMenu: { workbench.beginMenuHighlight(location) },
            onMenuClose: { followUp in
                if !followUp { workbench.endMenuHighlight(location) }
            },
            onTap: {
                if node.isDirectory {
                    workbench.toggle(node, in: host)
                } else {
                    workbench.open(tab)
                }
            }
        )
        // Where it is, for the tree's drop: a folder takes the drop itself, a file passes it to its folder.
        .background(GeometryReader { proxy in
            Color.clear.preference(key: WorkbenchRowFrames.self, value: [location.key: WorkbenchRowSpot(
                host: host,
                path: node.path,
                frame: proxy.frame(in: .named(WorkbenchRowFrames.space)),
                dropFolder: RemoteWorkbenchState.dropFolder(for: node)
            )])
        })
        .confirmationDialog(
            deleteQuestion,
            isPresented: $confirmsDelete,
            titleVisibility: .visible
        ) {
            Button(String(localizable: .workbenchDeleteLocal), role: .destructive) {
                workbench.deleteRemote(node, on: host)
            }
        }
        // Kept, or deleted (then the row is gone and `forget` unlit it): done either way.
        .onChange(of: confirmsDelete) { _, shown in
            if !shown { workbench.endMenuHighlight(location) }
        }
    }

    private var deleteQuestion: String {
        guard case .remote(let id) = host else { return "" }
        let hostName = RemoteHostStore.shared.host(id: id)?.name ?? ""
        return node.isDirectory
            ? String(localizable: .workbenchDeleteRemoteFolderConfirm(node.name, hostName))
            : String(localizable: .workbenchDeleteRemoteConfirm(node.name, hostName))
    }

    private func label(selected: Bool) -> some View {
        let activity = workbench.rowActivity[location.key]
        return HStack(spacing: 8) {
            SwiftUI.Group {
                if node.isDirectory {
                    Image(systemName: workbench.isExpanded(node, in: host) ? "chevron.down" : "chevron.right")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(WB.icon)
                } else {
                    Color.clear
                }
            }
            .frame(width: 14, height: 14)
            Image(systemName: WorkbenchFileIcon.symbol(for: node))
                .font(.system(size: 16))
                .foregroundStyle(WorkbenchFileIcon.color(for: node))
                .frame(width: 20, height: 20)
            Text(node.name)
                .font(.system(size: 15, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? WB.accentText : WB.text)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            if let activity {
                WorkbenchRowSpinner(fraction: activity.fraction)
            } else if workbench.isFresh(node, in: host) {
                WBBadge(text: String(localizable: .workbenchFresh), style: .accent)
            }
        }
        .opacity(activity == nil ? 1 : 0.55)
        .padding(.leading, Self.indent(depth))
        .padding(.trailing, 10)
        .frame(minHeight: 44)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(selected ? WB.accentSoft : Color.clear)
        )
    }

    private var menu: [[WorkbenchRowAction]] {
        var items = [
            WorkbenchRowAction(title: String(localizable: .workbenchSendToAgent), systemImage: "sparkles") { _ in
                agent.mention(WorkbenchMention(name: node.name, path: agentPath))
            },
            WorkbenchRowAction(title: String(localizable: .workbenchCopyPath), systemImage: "doc.on.doc") { _ in
                UIPasteboard.general.string = agentPath
            },
        ]
        items.append(WorkbenchRowAction(title: String(localizable: .workbenchDownloadToIPad), systemImage: "arrow.down.circle") { _ in
            workbench.downloadToIPad(node, on: host)
        })
        if node.isDirectory {
            items.append(WorkbenchRowAction(title: String(localizable: .workbenchImport), systemImage: "square.and.arrow.down", opensFollowUp: true) { _ in
                workbench.importTarget = location
            })
            items.append(WorkbenchRowAction(title: String(localizable: .workbenchNewFolder), systemImage: "folder.badge.plus", opensFollowUp: true) { _ in
                workbench.newFolderParent = location
            })
        }
        // Hand files to other apps (a remote one is fetched first), or free the space.
        if !node.isDirectory {
            let location = location
            items.append(WorkbenchRowAction(title: String(localizable: .workbenchShare), systemImage: "square.and.arrow.up", opensFollowUp: true) { view in
                workbench.withLocalCopy(of: location, name: node.name) { url in
                    WorkbenchRowAction.presentShare(url, from: view) { workbench.endMenuHighlight(location) }
                } otherwise: {
                    workbench.endMenuHighlight(location)
                }
            })
        }
        // Busy (being deleted or moved): nothing more to do with it until that's done.
        guard workbench.rowActivity[location.key] == nil else { return [items] }
        let delete = WorkbenchRowAction(title: String(localizable: .workbenchDeleteLocal), systemImage: "trash", isDestructive: true, opensFollowUp: true) { _ in
            confirmsDelete = true
        }
        return [items, [delete]]
    }

    /// The row (machine and path) for a drop within the tree, and the file itself for
    /// other apps (a remote one is fetched only once another app takes it); a small
    /// icon-and-name chip follows the finger.
    private func dragItem() -> UIDragItem {
        workbench.dragging = location
        let provider = NSItemProvider()
        let location = location
        let workbench = workbench
        let type = node.isDirectory
            ? UTType.folder
            : UTType(filenameExtension: (node.name as NSString).pathExtension) ?? .data
        provider.registerFileRepresentation(forTypeIdentifier: type.identifier, fileOptions: [], visibility: .all) { completion in
            let progress = Progress(totalUnitCount: 1000)
            Task { @MainActor in
                await workbench.handOver(location, progress: progress, completion: completion)
            }
            return progress
        }
        provider.suggestedName = node.name
        let key = location.key
        provider.registerDataRepresentation(forTypeIdentifier: UTType.workbenchItem.identifier, visibility: .ownProcess) { completion in
            completion(Data(key.utf8), nil)
            return nil
        }
        let item = UIDragItem(itemProvider: provider)
        let renderer = ImageRenderer(content: WorkbenchDragChip(node: node).environment(\.colorScheme, colorScheme))
        renderer.scale = displayScale
        if let image = renderer.uiImage {
            item.previewProvider = {
                let parameters = UIDragPreviewParameters()
                parameters.backgroundColor = .clear
                return UIDragPreview(view: UIImageView(image: image), parameters: parameters)
            }
        }
        return item
    }

    private var tab: WorkbenchTab {
        switch host {
            case .remote(let id): return .remoteFile(hostID: id, node: node)
        }
    }

    private var agentPath: String {
        WorkbenchAgentPath.path(for: host, filePath: node.path)
    }
}

extension UTType {
    /// A row dragged within the workbench tree; the data is its `WorkbenchTreeLocation.key`.
    static let workbenchItem = UTType(exportedAs: "com.meng.dshipad.workbenchItem")
}

/// A row's spinner while something runs on it, or a ring filling up when it's known how far.
private struct WorkbenchRowSpinner: View {
    let fraction: Double?

    var body: some View {
        SwiftUI.Group {
            if let fraction {
                ZStack {
                    Circle().stroke(WB.text3.opacity(0.3), lineWidth: 2.5)
                    Circle()
                        .trim(from: 0, to: max(0.03, min(1, fraction)))
                        .stroke(WB.accent, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .frame(width: 16, height: 16)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(width: 20, height: 20)
    }
}

/// What follows the finger while a row is dragged.
private struct WorkbenchDragChip: View {
    let node: WorkbenchNode

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: WorkbenchFileIcon.symbol(for: node))
                .font(.system(size: 16))
                .foregroundStyle(WorkbenchFileIcon.color(for: node))
            Text(node.name)
                .font(.system(size: 15))
                .foregroundStyle(WB.text)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8).fill(WB.sidebar))
    }
}

struct WorkbenchRowSpot: Equatable {
    var host: WorkbenchHostSelection
    var path: String
    /// In the tree's scroll view (`WorkbenchRowFrames.space`).
    var frame: CGRect
    /// Where a drop on this row goes.
    var dropFolder: String
}

/// Each shown tree row's place (and each section header's), by row id: the drop finds the
/// row under the finger, and the tree lights up a drop's folder as one block.
struct WorkbenchRowFrames: PreferenceKey {
    static let space = "workbenchTree"
    static let defaultValue: [String: WorkbenchRowSpot] = [:]

    static func reduce(value: inout [String: WorkbenchRowSpot], nextValue: () -> [String: WorkbenchRowSpot]) {
        value.merge(nextValue()) { $1 }
    }
}

/// The rows' places as last laid out, for the drop to read (not drawn from, so not state).
final class WorkbenchRowSpotsBox {
    var spots: [String: WorkbenchRowSpot] = [:]
}

/// Takes drops on the tree. The row under the finger says where (a folder row itself, a
/// file row its folder, a section header its machine's top), decided in one place for the
/// whole tree so a folder and its subfolder can't both claim the drag; what it came from
/// says what happens (`RemoteWorkbenchState.dropAction`): rows move within their host or
/// are copied to another host, other apps' items are uploaded.
private struct WorkbenchTreeDropDelegate: DropDelegate {
    let lastRoot: WorkbenchTreeLocation?
    let rows: WorkbenchRowSpotsBox
    let workbench: RemoteWorkbenchState

    private func isFromTree(_ info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [.workbenchItem])
    }

    /// The folder under the finger. Rows fill the tree's width, so only the height matters.
    private func target(_ info: DropInfo) -> WorkbenchTreeLocation? {
        RemoteWorkbenchState.dropTarget(atY: info.location.y, spots: Array(rows.spots.values), lastRoot: lastRoot)
    }

    /// What dropping here would do, judged by the row being dragged.
    private func action(_ info: DropInfo) -> WorkbenchDropAction? {
        guard let target = target(info) else { return nil }
        guard isFromTree(info) else { return RemoteWorkbenchState.dropAction(from: nil, into: target) }
        guard let source = workbench.dragging else { return nil }
        return RemoteWorkbenchState.dropAction(from: source, into: target)
    }

    // Whether it can go where it is is up to `dropUpdated`: the finger moves between folders.
    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [.workbenchItem, .item])
    }

    /// The tree highlights the folder under the drag if it could drop there.
    private func highlight(_ info: DropInfo) -> WorkbenchDropAction? {
        let action = action(info)
        workbench.setDropTarget(action == nil ? nil : target(info))
        return action
    }

    func dropEntered(info: DropInfo) {
        _ = highlight(info)
    }

    func dropExited(info: DropInfo) {
        workbench.setDropTarget(nil)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard let action = highlight(info) else { return DropProposal(operation: .forbidden) }
        if case .move = action { return DropProposal(operation: .move) }
        return DropProposal(operation: .copy)
    }

    func performDrop(info: DropInfo) -> Bool {
        workbench.setDropTarget(nil)
        guard let target = target(info) else { return false }
        guard isFromTree(info) else {
            return workbench.performDrop(.add(into: target), providers: info.itemProviders(for: [.item]))
        }
        guard let provider = info.itemProviders(for: [.workbenchItem]).first else { return false }
        let workbench = workbench
        _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.workbenchItem.identifier) { data, _ in
            guard let data, let key = String(data: data, encoding: .utf8),
                  let source = WorkbenchTreeLocation(key: key) else { return }
            Task { @MainActor in
                workbench.dragging = nil
                if let action = RemoteWorkbenchState.dropAction(from: source, into: target) {
                    workbench.performDrop(action)
                }
            }
        }
        return true
    }
}

/// How the workbench names a file in the tree for the Agent (/remote/<host>/…); a conversation
/// on that host gets the plain path when it's sent.
enum WorkbenchAgentPath {
    @MainActor
    static func path(for host: WorkbenchHostSelection, filePath: String) -> String {
        switch host {
            case .remote(let id):
                let mount = RemoteHostStore.shared.mountNames()[id] ?? RemoteHostStore.shared.host(id: id)?.mountName ?? "host"
                return "/remote/\(mount)\(filePath.hasPrefix("/") ? filePath : "/" + filePath)"
        }
    }
}

enum WorkbenchFileIcon {
    static func symbol(for node: WorkbenchNode) -> String {
        if node.isDirectory { return "folder" }
        switch WorkbenchFileKind.detect(name: node.name) {
            case .code: return "chevron.left.forwardslash.chevron.right"
            case .markdown: return "doc.plaintext"
            case .image: return "photo"
            case .pdf: return "doc.richtext"
            case .log: return "doc.text"
            case .office: return "doc"
            case .binary: return "archivebox"
            case .svg: return "photo"
            case .html: return "globe"
            case .table: return "tablecells"
            case .media(let isVideo): return isVideo ? "film" : "waveform"
            case .archive: return "doc.zipper"
        }
    }

    /// Per-type colors from the prototype (folders blue, code purple, images green, PDF red…).
    static func color(for node: WorkbenchNode) -> Color {
        if node.isDirectory { return WB.folder }
        switch WorkbenchFileKind.detect(name: node.name) {
            case .code: return WB.iconCode
            case .markdown, .office: return WB.text2
            case .image: return WB.iconImage
            case .pdf: return WB.iconPDF
            case .log: return WB.icon
            case .binary, .archive: return WB.iconArchive
            case .svg, .table, .media: return WB.iconImage
            case .html: return WB.iconCode
        }
    }
}

// MARK: - Hosts

struct WorkbenchHostsPane: View {
    @EnvironmentObject private var workbench: RemoteWorkbenchState
    @ObservedObject private var hostStore = RemoteHostStore.shared
    @ObservedObject private var manager = RemoteConnectionManager.shared
    @ObservedObject private var cloudSettings = CloudSettings.shared
    @ObservedObject private var hub = CloudHub.shared
    @State private var pendingRemoval: RemoteHost?
    @State private var pendingDriveRemoval: CloudDrive?

    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                ForEach(cloudSettings.drives) { drive in
                    driveCard(drive)
                }
                ForEach(WorkbenchHostInfo.all()) { info in
                    hostCard(info)
                }
                Button {
                    hub.prompt = .addDrive
                } label: {
                    Label(String(localizable: .workbenchAddDrive), systemImage: "externaldrive.badge.plus")
                }
                .buttonStyle(WBDashedButtonStyle())
                .accessibilityIdentifier("cloud.addDrive")
                Button {
                    workbench.isAddHostPresented = true
                } label: {
                    Label(String(localizable: .workbenchAddHost), systemImage: "plus")
                }
                .buttonStyle(WBDashedButtonStyle())
                Text(localizable: .workbenchHostsFootnote)
                    .font(.system(size: 13))
                    .foregroundStyle(WB.text3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
                    .padding(.top, 8)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
        }
        .confirmationDialog(
            String(localizable: .workbenchRemoveHostTitle),
            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
            titleVisibility: .visible
        ) {
            Button(String(localizable: .workbenchRemoveHost), role: .destructive) {
                guard let host = pendingRemoval else { return }
                Task {
                    await manager.forget(host.id)
                    hostStore.remove(id: host.id)
                    workbench.hostRemoved(host.id)
                }
                pendingRemoval = nil
            }
        } message: {
            Text(localizable: .workbenchRemoveHostMessage)
        }
        .confirmationDialog(
            String(localizable: .cloudDriveRemoveConfirm(pendingDriveRemoval?.name ?? "")),
            isPresented: Binding(get: { pendingDriveRemoval != nil }, set: { if !$0 { pendingDriveRemoval = nil } }),
            titleVisibility: .visible
        ) {
            Button(String(localizable: .cloudDriveRemove), role: .destructive) {
                guard let drive = pendingDriveRemoval else { return }
                Task { await cloudSettings.leave(drive.id) }
                pendingDriveRemoval = nil
            }
        } message: {
            Text(localizable: .cloudSettingsDisconnectHint)
        }
    }

    private var drivesShown: Int { cloudSettings.shownDrives.count }

    /// A drive, as a host is shown: tapping shows it in "文件" and goes there; its menu connects or
    /// disconnects it, copies where it is, opens its settings, or removes it.
    private func driveCard(_ drive: CloudDrive) -> some View {
        let info = WorkbenchDriveInfo.make(drive)
        let isShown = cloudSettings.isShown(drive.id)
        return WorkbenchMachineCard(
            symbol: "externaldrive.badge.icloud",
            name: info.name,
            address: info.address,
            status: info.status,
            dotColor: info.dotColor,
            isFailed: info.isFailed,
            isShown: isShown,
            canHide: RemoteWorkbenchState.canHide(isShown: isShown, hostsShown: workbench.shownHosts.count, drivesShown: drivesShown),
            identifier: "cloud.drive.\(drive.name)",
            open: {
                cloudSettings.connect(drive.id)
                cloudSettings.setShown(drive.id, true)
                hub.setCollapsed(CloudHub.sectionKey(drive.id), false)
                workbench.segment = .files
            },
            setShown: { cloudSettings.setShown(drive.id, $0) }
        ) {
            accessPicker(
                drive.access,
                detail: WorkbenchAgentAccessText.cloudDetail(drive.access),
                set: { cloudSettings.setAgentAccess($0, for: drive.id) }
            )
        } menu: {
            WorkbenchDriveConnectionButton(drive: drive)
            Button {
                UIPasteboard.general.string = drive.ossURL
            } label: {
                Label(String(localizable: .cloudDriveCopyAddress), systemImage: "doc.on.doc")
            }
            Button {
                hub.prompt = .settings(driveID: drive.id)
            } label: {
                Label(String(localizable: .cloudDriveSettingsEllipsis), systemImage: "gearshape")
            }
            .accessibilityIdentifier("cloud.settings")
            Button(role: .destructive) {
                pendingDriveRemoval = drive
            } label: {
                Label(String(localizable: .cloudDriveRemove), systemImage: "trash")
            }
        }
    }

    /// Name, address and status, with the switch that shows the machine in "文件", and the
    /// machine's Agent access.
    private func hostCard(_ info: WorkbenchHostInfo) -> some View {
        let isShown = workbench.isShown(info.selection)
        let host: RemoteHost? = {
            guard case .remote(let id) = info.selection else { return nil }
            return hostStore.host(id: id)
        }()
        return WorkbenchMachineCard(
            symbol: "server.rack",
            name: info.name,
            address: info.address,
            status: info.status,
            dotColor: info.dotColor,
            isFailed: info.isFailed,
            isShown: isShown,
            canHide: RemoteWorkbenchState.canHide(isShown: isShown, hostsShown: workbench.shownHosts.count, drivesShown: drivesShown),
            identifier: "hosts.card.\(info.name)",
            open: {
                workbench.show(info.selection)
                workbench.segment = .files
            },
            setShown: { workbench.setShown(info.selection, $0) }
        ) {
            if let host {
                accessPicker(
                    host.agentAccess,
                    detail: WorkbenchAgentAccessText.detail(host.agentAccess),
                    set: { hostStore.setAgentAccess($0, for: host.id) }
                )
            }
        } menu: {
            if let host {
                if manager.status(for: host.id).isConnected {
                    Button {
                        Task { await manager.disconnect(host.id) }
                    } label: {
                        Label(String(localizable: .workbenchDisconnect), systemImage: "bolt.horizontal.circle")
                    }
                } else {
                    Button {
                        manager.connect(host.id)
                    } label: {
                        Label(String(localizable: .workbenchConnect), systemImage: "bolt.horizontal")
                    }
                }
                Menu {
                    ForEach(host.sshCommands, id: \.self) { command in
                        Button(command) {
                            UIPasteboard.general.string = command
                        }
                    }
                } label: {
                    Label(String(localizable: .workbenchCopySSHCommand), systemImage: "terminal")
                }
                Button(role: .destructive) {
                    pendingRemoval = host
                } label: {
                    Label(String(localizable: .workbenchRemoveHost), systemImage: "trash")
                }
            }
        }
    }

    /// What the assistant may do on this machine or drive: the three levels and what the chosen one means.
    private func accessPicker(_ access: RemoteHost.AgentAccess, detail: String, set: @escaping (RemoteHost.AgentAccess) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            WBCaption(text: String(localizable: .workbenchAgentAccess), size: 12)
            WBSegmented(
                items: RemoteHost.AgentAccess.allCases.map { WBSegmented<RemoteHost.AgentAccess>.Item(value: $0, title: WorkbenchAgentAccessText.title($0)) },
                selection: Binding(get: { access }, set: set),
                fontSize: 12.5,
                track: WB.trackSoft,
                radius: 9
            )
            Text(detail)
                .font(.system(size: 12.5))
                .foregroundStyle(WB.text3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// One card in 「主机」, for a host or a drive alike: icon, name, address, the dot and its status,
/// the switch that shows it in "文件", what its Agent may do, and its menu on a long press.
/// Tapping the card shows it and goes to "文件".
struct WorkbenchMachineCard<Access: View, Actions: View>: View {
    let symbol: String
    let name: String
    let address: String
    let status: String
    let dotColor: Color
    let isFailed: Bool
    let isShown: Bool
    /// The last one shown stays.
    let canHide: Bool
    let identifier: String
    let open: () -> Void
    let setShown: (Bool) -> Void
    @ViewBuilder var access: () -> Access
    @ViewBuilder var menu: () -> Actions

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button(action: open) {
                    HStack(spacing: 10) {
                        WorkbenchHostIcon(isCurrent: isShown, systemName: symbol)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(name)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(WB.text)
                                .lineLimit(1)
                            Text(address)
                                .font(.system(size: 13))
                                .foregroundStyle(WB.text3)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                WBStatusDot(color: dotColor, size: 8)
                                Text(status).lineLimit(3)
                            }
                            .font(.system(size: 13))
                            .foregroundStyle(isFailed ? WB.danger : WB.text3)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier(identifier)
                Toggle(isOn: Binding(get: { isShown }, set: setShown)) {
                    Text(localizable: .workbenchShowInFiles)
                }
                .labelsHidden()
                .tint(WB.accent)
                .disabled(!canHide)
                .accessibilityLabel(Text(localizable: .workbenchShowInFiles))
                .accessibilityIdentifier(identifier + ".shown")
            }
            access()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .wbCard(stroke: isShown ? WB.accent : WB.border, lineWidth: isShown ? 1.5 : 1)
        .contextMenu { menu() }
    }
}

/// Names and explanations of the per-host assistant access levels.
enum WorkbenchAgentAccessText {
    static func title(_ access: RemoteHost.AgentAccess) -> String {
        switch access {
            case .full: return String(localizable: .remoteAccessFull)
            case .confirmCommands: return String(localizable: .remoteAccessConfirmCommands)
            case .readOnly: return String(localizable: .remoteAccessReadOnly)
        }
    }

    static func detail(_ access: RemoteHost.AgentAccess) -> String {
        switch access {
            case .full: return String(localizable: .remoteAccessFullDetail)
            case .confirmCommands: return String(localizable: .remoteAccessConfirmCommandsDetail)
            case .readOnly: return String(localizable: .remoteAccessReadOnlyDetail)
        }
    }

    /// The same levels for a drive's Agent, which works in the drive rather than a home folder.
    static func cloudDetail(_ access: RemoteHost.AgentAccess) -> String {
        switch access {
            case .full: return String(localizable: .cloudAccessFullDetail)
            case .confirmCommands: return String(localizable: .cloudAccessConfirmCommandsDetail)
            case .readOnly: return String(localizable: .cloudAccessReadOnlyDetail)
        }
    }
}
