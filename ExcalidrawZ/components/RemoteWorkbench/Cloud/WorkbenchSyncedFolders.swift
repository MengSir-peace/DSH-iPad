//
//  WorkbenchSyncedFolders.swift
//  ExcalidrawZ
//
//  The drive in "文件": its header with where its Agent works, what needs attention, its folders
//  (a Mac's shared ones marked) and their files as of the latest revision. It all comes from the
//  control plane, so it doesn't need the cloud to be running; neither do a person's own uploads,
//  renames and deletes (CloudFolderEdits).
//

#if os(iOS)
import SwiftUI

/// A file of a synced folder, opened in a tab.
struct SyncedFileRef: Hashable, Sendable {
    var workspaceID: String
    var folderName: String
    var sha: String
    var node: WorkbenchNode
    var syncedAt: Double?
    var isLatestInCloud: Bool
}

extension CloudWorkspace {
    /// "云端 · 休息中，发消息时自动唤醒", "云端 · 工作中".
    var statusText: String { String(localizable: isResting ? .syncedStatusResting : .syncedStatusCloud) }

    var statusColor: Color { WB.remote }
}

/// One folder of the drive in "文件": a row like a directory's, and what can be done to it in its
/// menu. Its files show under it once it's opened.
struct WorkbenchDriveFolderRow: View {
    let folder: CloudFolder
    let drive: CloudWorkspace

    @ObservedObject private var hub = CloudHub.shared
    @ObservedObject private var flow = WorkbenchHandoffFlow.shared
    @ObservedObject private var edits = CloudFolderEdits.shared
    @State private var renamingFolder = false
    @State private var folderName = ""
    @State private var deletingFolder = false
    @State private var folderError: String?

    var body: some View {
        content
            .alert(String(localizable: .syncedRenameTitle(folder.name)), isPresented: $renamingFolder) {
                TextField(folder.name, text: $folderName)
                Button(String(localizable: .syncedRename)) { renameFolder() }
                Button(String(localizable: .workbenchCancel), role: .cancel) {}
            }
            .confirmationDialog(String(localizable: .driveDeleteFolderConfirm(folder.name)), isPresented: $deletingFolder, titleVisibility: .visible) {
                Button(String(localizable: .syncedDeleteFolder), role: .destructive) { deleteFolder() }
            } message: {
                Text(localizable: .driveDeleteFolderHint)
            }
            .alert(
                String(localizable: .syncedEditFailed),
                isPresented: Binding(get: { folderError != nil }, set: { if !$0 { folderError = nil } })
            ) {
            } message: {
                Text(folderError ?? "")
            }
    }

    private func run(_ work: @escaping (CloudControlClient) async throws -> Void) {
        guard let client = CloudSettings.shared.client(forWorkspace: drive.id) else { return }
        Task {
            do {
                try await work(client)
                await hub.refresh(workspaceID: drive.id)
            } catch {
                folderError = (error as? CloudError)?.message ?? error.localizedDescription
            }
        }
    }

    private func renameFolder() {
        let title = folderName.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        guard !title.isEmpty, title != folder.name else { return }
        run { try await $0.renameFolder(folder.name, to: title) }
    }

    private func deleteFolder() {
        run { try await $0.deleteFolder(folder.name) }
    }

    @ViewBuilder
    private var content: some View {
        let open = hub.isExpanded(drive.id, folder.name)
        HStack(spacing: 0) {
            Button {
                withAnimation(.snappy(duration: 0.2)) { hub.toggleExpanded(drive.id, folder.name) }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: open ? "chevron.down" : "chevron.right")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(WB.icon)
                        .frame(width: 14, height: 14)
                    Image(systemName: "folder.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(WB.folder)
                        .frame(width: 20, height: 20)
                    // The name comes first; the badge gives way and shortens in the middle.
                    Text(folder.name)
                        .font(.system(size: 15))
                        .foregroundStyle(WB.text)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .layoutPriority(1)
                    Spacer(minLength: 4)
                }
                .padding(.leading, WorkbenchTreeRow.indent(0))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: folder.name))
            Menu {
                Button {
                    flow.newCloudTask(workspaceID: drive.id, folder: folder.name)
                } label: {
                    Label(String(localizable: .syncedNewTask), systemImage: "square.and.pencil")
                }
                Button {
                    edits.importInto = .init(workspaceID: drive.id, relative: folder.name, name: folder.name, isDirectory: true)
                } label: {
                    Label(String(localizable: .syncedUploadFiles), systemImage: "square.and.arrow.up")
                }
                .disabled(edits.working[drive.id] != nil)
                Button {
                    folderName = folder.name
                    renamingFolder = true
                } label: {
                    Label(String(localizable: .syncedRenameFolder), systemImage: "pencil")
                }
                .disabled(drive.hasRunningTurn)
                Divider()
                // An Agent may be writing anywhere in the drive while a turn runs.
                Button(role: .destructive) {
                    deletingFolder = true
                } label: {
                    Label(String(localizable: .syncedDeleteFolder), systemImage: "trash")
                }
                .disabled(drive.hasRunningTurn)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(WB.icon)
                    .frame(width: 40, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(Text(localizable: .workbenchFolderOptions))
            .accessibilityIdentifier("cloud.new.\(folder.name)")
        }
        .padding(.trailing, 2)
    }
}

/// A drive's own header in "文件", like a host's: fold, its status and name, "+" (upload, new folder)
/// and its options (connection, refresh); under it how much it keeps and where its Agent works.
/// The drive works like one disk.
struct WorkbenchDriveSectionHeader: View {
    let drive: CloudDrive

    @ObservedObject private var hub = CloudHub.shared
    @ObservedObject private var settings = CloudSettings.shared
    @ObservedObject private var edits = CloudFolderEdits.shared

    var body: some View {
        let key = CloudHub.sectionKey(drive.id)
        let collapsed = hub.isCollapsed(key)
        let info = WorkbenchDriveInfo.make(drive)
        let workspace = hub.workspace(ofDrive: drive.id)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Button {
                    withAnimation(.snappy(duration: 0.2)) { hub.setCollapsed(key, !collapsed) }
                } label: {
                    HStack(spacing: 0) {
                        Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(WB.icon)
                            .frame(width: 28, height: 32)
                        HStack(spacing: 6) {
                            WBStatusDot(color: info.dotColor)
                            Image(systemName: "externaldrive.badge.icloud")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(WB.remote)
                            Text(verbatim: drive.name)
                                .font(.system(size: 12, weight: .semibold))
                                .kerning(0.5)
                                .foregroundStyle(WB.text3)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(localizable: collapsed ? .workbenchExpandHost(drive.name) : .workbenchCollapseHost(drive.name)))
                .accessibilityHint(Text(info.status))
                .accessibilityIdentifier("cloud.drive.section.\(drive.name)")
                plusMenu(workspace)
                optionsMenu
            }
            // What the drive keeps, on a line of its own so it's always read in full. Object storage
            // has no limit, so there is no "left".
            if !collapsed, settings.isConnected(drive.id), let usage = hub.usage(ofDrive: drive.id) {
                Text(usage.text)
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(WB.text3)
                    .lineLimit(1)
                    // Starts where the drive's dot starts.
                    .padding(.leading, 25.5)
                    .padding(.bottom, 2)
                    .accessibilityIdentifier("cloud.drive.usage")
            }
            // Where the drive's Agent works, said once for the whole drive.
            if !collapsed, settings.isConnected(drive.id), let workspace {
                HStack(spacing: 6) {
                    if edits.working[workspace.id] != nil {
                        ProgressView().controlSize(.mini)
                    } else {
                        Circle().fill(workspace.statusColor).frame(width: 6, height: 6)
                    }
                    Text(edits.working[workspace.id] ?? String(localizable: .driveAgentPlace(hub.statusText(for: workspace))))
                        .font(.system(size: 12))
                        .foregroundStyle(WB.remoteText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                // Starts where the fold chevron starts.
                .padding(.leading, 9.5)
                .padding(.trailing, 10)
                .padding(.bottom, 6)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("cloud.drive.place")
            }
        }
        .padding(.leading, 2)
        .padding(.top, 4)
        .background(WB.sidebar)
    }

    /// Upload to the drive's top, or a new folder in it. A disconnected drive connects first, as a host does.
    private func plusMenu(_ workspace: CloudWorkspace?) -> some View {
        Menu {
            Button {
                settings.connect(drive.id)
                guard let id = workspace?.id ?? drive.workspaceID else { return }
                edits.importInto = .init(workspaceID: id, relative: "", name: drive.name, isDirectory: true)
            } label: {
                Label(String(localizable: .driveUploadToTop), systemImage: "square.and.arrow.down")
            }
            .disabled(workspace.map { edits.working[$0.id] != nil } ?? false)
            Button {
                settings.connect(drive.id)
                hub.prompt = .newFolder(driveID: drive.id)
            } label: {
                Label(String(localizable: .workbenchNewFolder), systemImage: "folder.badge.plus")
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(WB.icon)
                .frame(width: 44, height: 32)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(localizable: .workbenchAddLocalFiles))
        .accessibilityIdentifier("cloud.drive.plus.\(drive.name)")
    }

    private var optionsMenu: some View {
        Menu {
            WorkbenchDriveConnectionButton(drive: drive)
            Button {
                Task { await hub.refresh(drive.id) }
            } label: {
                Label(String(localizable: .workbenchRefresh), systemImage: "arrow.clockwise")
            }
            .disabled(!settings.isConnected(drive.id))
        } label: {
            Image(systemName: "line.3.horizontal.decrease")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(WB.icon)
                .frame(width: 44, height: 32)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(localizable: .workbenchFolderOptions))
        .accessibilityIdentifier("cloud.drive.options.\(drive.name)")
    }
}

/// "连接" or "断开" for a drive, as for a host.
struct WorkbenchDriveConnectionButton: View {
    let drive: CloudDrive

    @ObservedObject private var settings = CloudSettings.shared

    var body: some View {
        if settings.isConnected(drive.id) {
            Button {
                settings.disconnect(drive.id)
            } label: {
                Label(String(localizable: .workbenchDisconnect), systemImage: "bolt.horizontal.circle")
            }
        } else {
            Button {
                settings.connect(drive.id)
            } label: {
                Label(String(localizable: .workbenchConnect), systemImage: "bolt.horizontal")
            }
        }
    }
}

/// Under a drive's header: "连接" while it's disconnected, why it failed, or what needs attention,
/// its folders (each with its files once opened), then anything at its top level.
struct WorkbenchDriveSectionBody: View {
    let drive: CloudDrive

    @ObservedObject private var hub = CloudHub.shared
    @ObservedObject private var settings = CloudSettings.shared

    var body: some View {
        if !hub.isCollapsed(CloudHub.sectionKey(drive.id)) {
            if !settings.isConnected(drive.id) {
                Button {
                    settings.connect(drive.id)
                } label: {
                    Label(String(localizable: .workbenchConnect), systemImage: "bolt.horizontal")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(WBOutlineButtonStyle(fontSize: 15))
                .padding(.horizontal, 2)
                .padding(.vertical, 6)
                .accessibilityIdentifier("cloud.drive.connect.\(drive.name)")
            } else if let workspace = hub.workspace(ofDrive: drive.id) {
                if case .failed(let message) = hub.connection(drive) {
                    WorkbenchTreeNote(text: message, isError: true)
                }
                if !workspace.openNotices.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(workspace.openNotices) { notice in
                            WorkbenchCloudNoticeRow(notice: notice, workspace: workspace)
                        }
                    }
                    .padding(.leading, WorkbenchTreeRow.indent(1))
                    .padding(.trailing, 2)
                    .padding(.bottom, 4)
                }
                let folders = hub.folders(in: workspace)
                let loose = hub.looseFiles(in: workspace)
                if folders.isEmpty, loose.isEmpty {
                    WorkbenchTreeNote(text: String(localizable: .driveEmpty))
                }
                ForEach(folders) { folder in
                    WorkbenchDriveFolderRow(folder: folder, drive: workspace)
                        .id("drive|" + workspace.id + "|" + folder.name)
                    if hub.isExpanded(workspace.id, folder.name) {
                        folderContents(folder, workspace)
                    }
                }
                if let tree = hub.trees[workspace.id] {
                    ForEach(loose) { node in
                        WorkbenchSyncedRow(workspace: workspace, tree: tree, node: node, relative: node.name, depth: 0)
                    }
                }
            } else if case .failed(let message) = hub.connection(drive) {
                WorkbenchTreeNote(text: message, isError: true)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(12)
            }
            Color.clear.frame(height: 8)
        }
    }

    @ViewBuilder
    private func folderContents(_ folder: CloudFolder, _ drive: CloudWorkspace) -> some View {
        if let tree = hub.trees[drive.id] {
            if tree.children[folder.name]?.isEmpty != false {
                WorkbenchTreeNote(text: String(localizable: .workbenchEmptyFolder))
                    .padding(.leading, WorkbenchTreeRow.indent(1))
            }
            rows(tree, drive, parent: folder.name, depth: 1)
        } else if drive.rev == 0 {
            WorkbenchTreeNote(text: String(localizable: .workbenchEmptyFolder))
                .padding(.leading, WorkbenchTreeRow.indent(1))
        } else {
            ProgressView()
                .frame(maxWidth: .infinity)
                .padding(12)
        }
    }

    private func rows(_ tree: CloudTree, _ drive: CloudWorkspace, parent: String, depth: Int) -> AnyView {
        AnyView(ForEach(tree.children[parent] ?? []) { node in
            let relative = String(node.path.dropFirst(drive.path.count + 1))
            WorkbenchSyncedRow(workspace: drive, tree: tree, node: node, relative: relative, depth: depth)
            if node.isDirectory, hub.isExpanded(drive.id, relative) {
                rows(tree, drive, parent: relative, depth: depth + 1)
            }
        })
    }
}

/// Renaming, deleting and failures of files inside any drive's folders: once for the whole of
/// "文件", so several drive sections don't each present them.
struct WorkbenchCloudEditDialogs: ViewModifier {
    @ObservedObject private var edits = CloudFolderEdits.shared
    @State private var newName = ""

    func body(content: Content) -> some View {
        content
            .alert(
                String(localizable: .syncedRenameTitle(edits.renaming?.name ?? "")),
                isPresented: Binding(get: { edits.renaming != nil }, set: { if !$0 { edits.renaming = nil } }),
                presenting: edits.renaming
            ) { target in
                TextField(target.name, text: $newName)
                Button(String(localizable: .syncedRename)) { edits.rename(target, to: newName) }
                Button(String(localizable: .workbenchCancel), role: .cancel) {}
            }
            .onChange(of: edits.renaming) { _, target in
                if let target { newName = target.name }
            }
            .alert(
                String(localizable: .syncedDeleteTitle(edits.deleting?.name ?? "")),
                isPresented: Binding(get: { edits.deleting != nil }, set: { if !$0 { edits.deleting = nil } }),
                presenting: edits.deleting
            ) { target in
                Button(String(localizable: .syncedDelete), role: .destructive) { edits.delete(target) }
                Button(String(localizable: .workbenchCancel), role: .cancel) {}
            } message: { target in
                Text(target.isDirectory
                     ? String(localizable: .syncedDeleteFolderMessage(String(edits.fileCount(target))))
                     : String(localizable: .syncedDeleteMessage))
            }
            .alert(
                String(localizable: .syncedEditFailed),
                isPresented: Binding(get: { edits.failure != nil }, set: { if !$0 { edits.failure = nil } })
            ) {
            } message: {
                Text(edits.failure?.message ?? "")
            }
    }
}

struct WorkbenchSyncedRow: View {
    let workspace: CloudWorkspace
    let tree: CloudTree
    let node: WorkbenchNode
    let relative: String
    let depth: Int

    @EnvironmentObject private var workbench: RemoteWorkbenchState
    @ObservedObject private var hub = CloudHub.shared
    @ObservedObject private var edits = CloudFolderEdits.shared

    var body: some View {
        let tab = tab
        let selected = tab != nil && tab?.id == workbench.activeTabID
        Button {
            if node.isDirectory {
                hub.toggleExpanded(workspace.id, relative)
            } else if let tab {
                workbench.open(tab)
            }
        } label: {
            HStack(spacing: 8) {
                SwiftUI.Group {
                    if node.isDirectory {
                        Image(systemName: hub.isExpanded(workspace.id, relative) ? "chevron.down" : "chevron.right")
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
                if WorkbenchCloudNoticeRow.isConflictCopy(node.name) {
                    WBBadge(text: String(localizable: .syncedCopyBadge), style: .accent)
                }
            }
            .padding(.leading, WorkbenchTreeRow.indent(depth))
            .padding(.trailing, 10)
            .frame(minHeight: 44)
            .background(RoundedRectangle(cornerRadius: 8).fill(selected ? WB.accentSoft : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if edits.working[workspace.id] == nil {
                let target = CloudFolderEdits.Target(workspaceID: workspace.id, relative: relative, name: node.name, isDirectory: node.isDirectory)
                if node.isDirectory {
                    Button {
                        edits.importInto = target
                    } label: {
                        Label(String(localizable: .syncedUploadHere), systemImage: "square.and.arrow.up")
                    }
                }
                Button {
                    edits.renaming = target
                } label: {
                    Label(String(localizable: .syncedRename), systemImage: "pencil")
                }
                Button(role: .destructive) {
                    edits.deleting = target
                } label: {
                    Label(String(localizable: .syncedDelete), systemImage: "trash")
                }
            }
        }
        .accessibilityIdentifier("synced.row.\(relative)")
    }

    private var tab: WorkbenchTab? {
        guard !node.isDirectory, let sha = tree.shas[relative] else { return nil }
        return .syncedFile(SyncedFileRef(
            workspaceID: workspace.id, folderName: workspace.name, sha: sha, node: node,
            syncedAt: tree.syncedAt, isLatestInCloud: workspace.isInCloud
        ))
    }
}

/// What needs hearing about in a folder: two versions kept, a paused delete, a failed sync.
struct WorkbenchCloudNoticeRow: View {
    let notice: CloudNotice
    let workspace: CloudWorkspace

    @EnvironmentObject private var workbench: RemoteWorkbenchState
    @ObservedObject private var hub = CloudHub.shared

    static func isConflictCopy(_ name: String) -> Bool {
        name.contains("的冲突副本 ")
    }

    private var name: String { ((notice.path ?? "") as NSString).lastPathComponent }

    private var text: String {
        switch notice.kind {
            case "both-changed": return String(localizable: .syncedNoticeBothChanged(name))
            case "kept-modified": return String(localizable: .syncedNoticeKeptModified(name))
            case "case-collision": return String(localizable: .syncedNoticeCaseCollision(name))
            case "session-diverged": return String(localizable: .syncedNoticeDiverged)
            case "mass-delete": return String(localizable: .syncedNoticeMassDelete(String(notice.count ?? 0), String(notice.total ?? 0)))
            case "no-space": return String(localizable: .syncedNoticeNoSpace)
            case "oversized": return String(localizable: .syncedNoticeOversized(name))
            case "restart-desktop": return String(localizable: .syncedNoticeRestartDesktop)
            default: return String(localizable: .syncedNoticeFailed(notice.message ?? ""))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: notice.isMassDelete ? "pause.fill" : (notice.kind == "both-changed" ? "doc.on.doc" : "exclamationmark.triangle"))
                    .font(.system(size: 11, weight: .semibold))
                    .padding(.top, 2)
                Text(text)
                    .font(.system(size: 12.5))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 2)
            }
            HStack(spacing: 8) {
                if notice.isMassDelete {
                    action(String(localizable: .syncedNoticeRestore)) { hub.resolve(notice, in: workspace.id, action: "restore") }
                    action(String(localizable: .syncedNoticeContinue)) { hub.resolve(notice, in: workspace.id, action: "continue") }
                } else {
                    if copyTab != nil {
                        action(String(localizable: .syncedNoticeView)) { if let copyTab { workbench.open(copyTab) } }
                    }
                    // The branch a diverged task left: the notice's `copy` names that task.
                    if notice.kind == "session-diverged", let branch = hub.tasks.first(where: { $0.id == notice.copy }) {
                        action(String(localizable: .syncedNoticeView)) { WorkbenchHandoffFlow.shared.openTask(branch) }
                    }
                    action(String(localizable: .syncedNoticeDismiss)) { hub.resolve(notice, in: workspace.id, action: "dismiss") }
                }
            }
        }
        .foregroundStyle(WB.warningText)
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(WB.warningSoft))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(WB.warningLine, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("cloud.notice.\(notice.kind)")
    }

    /// The other version, when it's among the folder's files by now.
    private var copyTab: WorkbenchTab? {
        guard let copy = notice.copy, let tree = hub.trees[workspace.id], let sha = tree.shas[copy] else { return nil }
        let node = WorkbenchNode(name: (copy as NSString).lastPathComponent, path: workspace.path + "/" + copy, isDirectory: false, size: 0, modified: nil)
        let parent = (copy as NSString).deletingLastPathComponent
        let listed = tree.children[parent]?.first { $0.path == node.path } ?? node
        return .syncedFile(SyncedFileRef(workspaceID: workspace.id, folderName: workspace.name, sha: sha, node: listed, syncedAt: tree.syncedAt, isLatestInCloud: workspace.isInCloud))
    }

    private func action(_ title: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
                .padding(.horizontal, 10)
                .frame(minHeight: 36)
                .background(RoundedRectangle(cornerRadius: 7).fill(WB.surface))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(WB.warningLine, lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
#endif
