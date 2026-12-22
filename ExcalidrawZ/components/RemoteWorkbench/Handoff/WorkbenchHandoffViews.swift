//
//  WorkbenchHandoffViews.swift
//  ExcalidrawZ
//
//  在远程主机上运行的界面:顶栏说明对话在哪运行的胶囊、选主机的菜单、检查 / 安装 / 登录
//  的固定弹窗、以前迁移过来的对话里的迁移卡片、远程审批卡片、输入框上方的蓝条、历史里的角标。
//  远程一律用蓝色(WB.remote),和 Auto 的琥珀分开。
//

#if os(iOS)
import SwiftUI

// MARK: - Header control

/// Where this conversation works, as a capsule in the Agent header; "选择运行位置" before a new
/// one has picked, and tapping it then opens the menu of choices, which also says what they mean.
/// A conversation stays where it started (somewhere else is a new conversation), so once it runs
/// the capsule only says where; so does a new one with a single drive to go to. The cloud and
/// remote hosts are blue.
struct WorkbenchRunLocationControl: View {
    let location: WorkbenchRunLocation
    /// A task of the cloud drive (as opposed to a conversation on a remote host), or the drive a
    /// new conversation goes to.
    let isCloud: Bool
    /// A handoff is being set up (checking, installing, connecting…).
    let isPending: Bool
    /// Opens the menu; nil when there is nothing to pick.
    let action: (() -> Void)?
    /// How much the capsule gives up when the Agent header is short on room.
    var fit: Fit = .regular

    enum Fit {
        case regular
        /// Narrower padding.
        case tight
        /// Narrower padding, and the host name truncates in the middle ("192.1…0.21").
        case truncating
        /// Truncating, with the narrowest padding (portrait, split view).
        case compact

        var itemPadding: CGFloat {
            switch self {
                case .regular: return 12
                case .tight, .truncating: return 8
                case .compact: return 6
            }
        }
    }

    /// The width a truncating host name asks for when the header measures itself;
    /// laid out, it takes whatever room is left, up to its full width.
    static let truncatedNameWidth: CGFloat = 40

    private static let height: CGFloat = 40
    private static let radius: CGFloat = 10

    private var isRemote: Bool { location.isRemote }
    private var isBlue: Bool { isRemote || isCloud }

    var body: some View {
        SwiftUI.Group {
            if let action {
                Button(action: action) { capsule }
                    .buttonStyle(.plain)
            } else {
                capsule
                    .accessibilityElement(children: .ignore)
            }
        }
        .accessibilityLabel(Text(localizable: .handoffSegmentLabel))
        .accessibilityValue(Text(title))
        .accessibilityIdentifier("location.capsule")
    }

    private var capsule: some View {
        HStack(spacing: 5) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.middle)
                .modifier(TruncatingWidth(idealWidth: truncates ? Self.truncatedNameWidth : nil))
            if isPending {
                ProgressView().controlSize(.mini).tint(WB.remoteText)
            } else if case .remote(let record) = location, isRemote {
                WBStatusDot(color: record.status == .failed ? WB.danger : (record.isTurnActive ? WB.remote : WB.online), size: 6)
                    .modifier(PulseWhen(active: record.isTurnActive))
            }
            if action != nil {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .opacity(0.6)
            }
        }
        .foregroundStyle(isBlue ? WB.remoteText : WB.text)
        .padding(.horizontal, fit.itemPadding)
        .frame(height: Self.height)
        .modifier(ItemWidth(flexible: truncates))
        .background(RoundedRectangle(cornerRadius: Self.radius).fill(isBlue ? WB.remoteSoft : WB.track))
        .contentShape(Rectangle())
    }

    private var symbol: String {
        if isCloud { return "cloud" }
        return location.isRemote ? "server.rack" : "mappin.and.ellipse"
    }

    private var title: String {
        if isCloud { return String(localizable: .cloudHostName) }
        if case .remote(let record) = location { return record.hostName }
        return String(localizable: .locationUnpicked)
    }

    /// Only a host name gives way.
    private var truncates: Bool {
        !isCloud && location.isRemote && (fit == .truncating || fit == .compact)
    }
}

/// Reports a small ideal width so the header can tell it fits once the name truncates.
private struct TruncatingWidth: ViewModifier {
    let idealWidth: CGFloat?

    func body(content: Content) -> some View {
        if let idealWidth {
            content.frame(idealWidth: idealWidth)
        } else {
            content
        }
    }
}

/// A fixed item keeps its natural width (capped at 160); a flexible one shrinks with
/// the room it is given, never narrower than 60.
private struct ItemWidth: ViewModifier {
    let flexible: Bool

    func body(content: Content) -> some View {
        if flexible {
            content.frame(minWidth: 60)
        } else {
            content
                .frame(minWidth: 60, maxWidth: 160)
                .fixedSize(horizontal: true, vertical: false)
        }
    }
}

/// Blinks a dot while something runs; still when not.
private struct PulseWhen: ViewModifier {
    let active: Bool

    func body(content: Content) -> some View {
        if active {
            TimelineView(.periodic(from: .now, by: 0.55)) { context in
                let on = Int(context.date.timeIntervalSinceReferenceDate / 0.55) % 2 == 0
                content.opacity(on ? 1 : 0.3)
            }
        } else {
            content
        }
    }
}

/// Small blue tag: the host's name on remote rows and history entries.
struct WorkbenchRemoteBadge: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(WB.remoteText)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 5).fill(WB.remoteSoft))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(WB.remoteLine, lineWidth: 1))
    }
}

// MARK: - Host picker

/// Popover under "远程": the saved machines; read-only and untrusted ones can't be picked.
struct WorkbenchHandoffPicker: View {
    @ObservedObject var flow: WorkbenchHandoffFlow
    @EnvironmentObject private var workbench: RemoteWorkbenchState
    @ObservedObject private var hostStore = RemoteHostStore.shared
    @ObservedObject private var connections = RemoteConnectionManager.shared

    var body: some View {
        let choices = flow.hostChoices()
        WBMenuPanel(title: String(localizable: .handoffPickTitle)) {
            if choices.isEmpty {
                Text(localizable: .handoffPickNoHosts)
                    .font(.system(size: 14))
                    .foregroundStyle(WB.text2)
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            }
            ForEach(choices) { choice in
                WBMenuRow(isSelected: false) {
                    flow.pick(choice.host.id)
                } content: {
                    WBIconTile(systemName: "server.rack", size: 30, radius: 8, iconSize: 14, foreground: WB.remoteText, background: WB.remoteSoft)
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            WBStatusDot(color: choice.info.dotColor)
                            Text(choice.host.name)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(WB.text)
                                .lineLimit(1)
                        }
                        Text(choice.disabledReason ?? detail(choice))
                            .font(.system(size: 12))
                            .foregroundStyle(WB.text3)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    if choice.disabledReason == nil {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(WB.text3)
                    }
                }
                .disabled(choice.disabledReason != nil)
                .opacity(choice.disabledReason == nil ? 1 : 0.5)
            }
            WBMenuFooterButton(title: String(localizable: .handoffPickAddHost)) {
                flow.cancel()
                workbench.isAddHostPresented = true
            }
            Text(localizable: .handoffPickNote)
                .font(.system(size: 11.5))
                .foregroundStyle(WB.text3)
                .padding(.horizontal, 10)
                .padding(.top, 4)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func detail(_ choice: WorkbenchHandoffFlow.HostChoice) -> String {
        WorkbenchAgentAccessText.title(choice.host.agentAccess) + " · " + choice.info.statusShort
    }
}

// MARK: - Sheet

/// The fixed card for every step after picking a host.
struct WorkbenchHandoffSheet: View {
    @ObservedObject var flow: WorkbenchHandoffFlow

    @Environment(\.fixedModalClose) private var fixedModalClose
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    content
                    if let error = flow.errorText {
                        Text(error)
                            .font(.system(size: 13))
                            .foregroundStyle(WB.danger)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 22)
                .padding(.top, 22)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollDismissesKeyboard(.never)
            Rectangle().fill(WB.hairline).frame(height: 1)
            buttons
                .padding(.horizontal, 22)
                .padding(.vertical, 14)
        }
        .background(WB.surface)
        .fixedModalOutsideTapDisabled(flow.isBusy)
    }

    private var hostName: String {
        flow.step.hostID.flatMap { RemoteHostStore.shared.host(id: $0)?.name } ?? ""
    }

    @ViewBuilder
    private var content: some View {
        switch flow.step {
            case .checking:
                title("server.rack", String(localizable: .handoffCheckingTitle(hostName)))
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(localizable: .handoffCheckingDetail)
                        .font(.system(size: 14))
                        .foregroundStyle(WB.text2)
                }
            case .needsInstall(_, let probe):
                title("exclamationmark.triangle", String(localizable: .handoffInstallTitle(hostName)), tint: WB.warning)
                paragraph(String(localizable: .handoffInstallBody(hostName)))
                commandBlock(ClaudeCodeRemote.installCommand)
                if !probe.hasCurl {
                    paragraph(String(localizable: .handoffInstallNoCurl(hostName)), tint: WB.danger)
                }
                if !probe.hasPython {
                    paragraph(String(localizable: .handoffInstallNoPython(hostName)), tint: WB.danger)
                }
                fine(String(localizable: .handoffInstallManual(hostName)))
            case .installing(_, let log):
                title("arrow.down.circle", String(localizable: .handoffInstallingTitle(hostName)))
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(localizable: .handoffInstallingDetail)
                        .font(.system(size: 14))
                        .foregroundStyle(WB.text2)
                }
                logBlock(log)
            case .installFailed(_, let log):
                title("xmark.circle", String(localizable: .handoffInstallFailedTitle), tint: WB.danger)
                paragraph(String(localizable: .handoffInstallFailedBody(hostName)))
                logBlock(log)
                commandBlock(ClaudeCodeRemote.installCommand)
            case .needsLogin:
                title("key", String(localizable: .handoffLoginTitle(hostName)), tint: WB.warning)
                paragraph(String(localizable: .handoffLoginBody))
                if flow.keyFromSettings {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "gearshape")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(WB.remoteText)
                            .padding(.top, 2)
                        Text(localizable: .handoffLoginFromSettings(Self.masked(flow.apiKey), hostName))
                            .font(.system(size: 13))
                            .foregroundStyle(WB.text2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 10).fill(WB.remoteSoft))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(WB.remoteLine, lineWidth: 1))
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(localizable: .handoffLoginKeyLabel(hostName))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(WB.text2)
                    SecureField(String(localizable: .handoffLoginKeyPlaceholder), text: $flow.apiKey)
                        .textContentType(.password)
                        .releasesSecureInput()
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .font(.system(size: 14, design: .monospaced))
                        .padding(.horizontal, 12)
                        .frame(height: 40)
                        .wbCard(radius: 10, stroke: WB.fieldBorder)
                    Text(localizable: .handoffLoginBaseURLLabel)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(WB.text2)
                    TextField(String(localizable: .handoffLoginBaseURLPlaceholder), text: $flow.baseURL)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .font(.system(size: 14, design: .monospaced))
                        .padding(.horizontal, 12)
                        .frame(height: 40)
                        .wbCard(radius: 10, stroke: WB.fieldBorder)
                }
                fine(String(localizable: .handoffLoginKeyNote(hostName)))
                fine(String(localizable: .handoffLoginTerminalNote(hostName)))
            case .needsDsh(_, let probe):
                title("exclamationmark.triangle", String(localizable: .dshInstallTitle(hostName)), tint: WB.warning)
                if probe.isInstalled {
                    paragraph(String(localizable: .dshNodeTooOld(hostName, probe.nodeVersion ?? "?", String(DshRemote.minimumNodeMajor))))
                } else {
                    paragraph(String(localizable: .dshInstallBody(hostName, String(DshRemote.minimumNodeMajor))))
                    commandBlock(DshRemote.installCommand)
                }
                fine(String(localizable: .dshInstallNote(hostName)))
            case .failed(let message):
                title("xmark.circle", String(localizable: .handoffFailedTitle), tint: WB.danger)
                paragraph(message)
            case .none, .pick, .location:
                EmptyView()
        }
    }

    @ViewBuilder
    private var buttons: some View {
        HStack(spacing: 8) {
            switch flow.step {
                case .checking, .installing:
                    outline(String(localizable: .workbenchCancel)) { close() }
                case .needsInstall(let id, let probe):
                    outline(String(localizable: .workbenchCancel)) { close() }
                    outline(String(localizable: .handoffRecheck)) { flow.check(id) }
                    primary(String(localizable: .handoffInstallButton), enabled: probe.hasCurl) { flow.install(id) }
                case .installFailed(let id, _):
                    outline(String(localizable: .handoffNotNow)) { close() }
                    outline(String(localizable: .handoffPickAnother)) { flow.step = .pick }
                    primary(String(localizable: .workbenchRetry)) { flow.install(id) }
                case .needsLogin(let id, _):
                    // Two buttons only (the ✕ cancels), so neither label wraps.
                    if flow.keyUnverified {
                        outline(String(localizable: .handoffLoginUseAnyway)) { flow.useKeyAnyway(id) }
                    } else {
                        outline(String(localizable: .handoffLoginRecheck)) { flow.check(id) }
                    }
                    primary(flow.isBusy ? String(localizable: .handoffLoginVerifying) : String(localizable: .handoffLoginSave), enabled: !flow.apiKey.trimmingCharacters(in: .whitespaces).isEmpty && !flow.isBusy) { flow.saveKey(id) }
                case .needsDsh(let id, _):
                    outline(String(localizable: .workbenchCancel)) { close() }
                    primary(String(localizable: .handoffRecheck)) { flow.check(id) }
                case .failed:
                    outline(String(localizable: .workbenchCancel)) { close() }
                    primary(String(localizable: .handoffPickAnother)) { flow.step = .pick }
                case .none, .pick, .location:
                    EmptyView()
            }
        }
    }

    /// "sk-ant-…c3d4": enough to recognise the key, never the key.
    static func masked(_ key: String) -> String {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 10 else { return String(repeating: "•", count: max(4, trimmed.count)) }
        return trimmed.prefix(6) + "…" + trimmed.suffix(4)
    }

    private func close() {
        flow.cancel()
        if let fixedModalClose { fixedModalClose() } else { dismiss() }
    }

    /// The primary button shows it is waiting on the remote machine (key check).
    private var showsSpinner: Bool {
        guard flow.isBusy else { return false }
        if case .needsLogin = flow.step { return true }
        return false
    }

    private func outline(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).frame(maxWidth: .infinity) }
            .buttonStyle(WBOutlineButtonStyle(fontSize: 15))
    }

    private func primary(_ title: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if showsSpinner {
                    ProgressView().controlSize(.small).tint(.white)
                }
                Text(title)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(WBPrimaryButtonStyle())
        .disabled(!enabled)
    }

    // MARK: Pieces

    private func title(_ symbol: String, _ text: String, tint: Color = WB.remote) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(tint)
            Text(text)
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(WB.text)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.trailing, 32)
    }

    private func paragraph(_ text: String, tint: Color = WB.text2) -> some View {
        Text(text)
            .font(.system(size: 13.5))
            .foregroundStyle(tint)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func fine(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(WB.text3)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func bullet(_ symbol: String, _ text: String, tint: Color = WB.success) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 18)
                .padding(.top, 2)
            Text(text)
                .font(.system(size: 14))
                .foregroundStyle(WB.text2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func commandBlock(_ command: String) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: command)
                .font(.system(size: 12.5, design: .monospaced))
                .foregroundStyle(WB.text)
                .textSelection(.enabled)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                UIPasteboard.general.string = command
            } label: {
                Text(localizable: .handoffCopy)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(WB.text2)
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .wbCard(radius: 6)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8).fill(WB.codeBlock))
    }

    private func logBlock(_ log: String) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(verbatim: log.isEmpty ? "…" : log)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(WB.text2)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                Color.clear.frame(height: 1).id("log-end")
            }
            .frame(height: 150)
            .background(RoundedRectangle(cornerRadius: 8).fill(WB.codeBlock))
            .onChange(of: log) { _, _ in proxy.scrollTo("log-end") }
        }
    }
}

// MARK: - Transcript card

/// In a conversation an older build moved from the iPad's own Agent: the steps it took,
/// then what ran where.
struct WorkbenchHandoffCard: View {
    let record: HandoffRecord
    let onGiveUp: () -> Void

    private enum Phase { case done, running, waiting }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "server.rack")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(WB.remote)
                // A session opened from the cloud list didn't move from this conversation.
                Text(localizable: record.status == .migrating ? .handoffCardMigrating(record.hostName) : .handoffCardMigrated(record.hostName))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(WB.text)
                Spacer(minLength: 0)
                Text(record.migratedAt.formatted(date: .omitted, time: .shortened))
                    .font(.system(size: 12))
                    .foregroundStyle(WB.text3)
            }
            if record.cloud == nil || record.cloud?.movedFromDevice == true {
                step(String(localizable: .handoffStepStop), detail: String(localizable: .handoffStepStopDetail), phase: .done)
            }
            if record.localFolder != nil {
                step(String(localizable: .handoffStepCopy(record.hostName)), detail: copyDetail, phase: copyPhase)
            }
            if record.cloud != nil {
                if record.cloud?.movedFromDevice == true {
                    step(String(localizable: .cloudStepHistory), detail: "", phase: notePhase)
                }
                step(String(localizable: .cloudStepStart), detail: startDetail, phase: startPhase)
            } else {
                step(String(localizable: .handoffStepNote), detail: "HANDOFF.md", phase: notePhase)
                step(String(localizable: .handoffStepStart), detail: startDetail, phase: startPhase)
            }
            if record.status == .failed, !record.sessionStarted, let error = record.lastError {
                Text(error)
                    .font(.system(size: 13))
                    .foregroundStyle(WB.danger)
                    .fixedSize(horizontal: false, vertical: true)
                Button(String(localizable: .handoffGiveUp), action: onGiveUp)
                    .buttonStyle(WBOutlineButtonStyle(height: 36, fontSize: 14))
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(WB.remoteSoft))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(WB.remoteLine, lineWidth: 1))
    }

    private var copyPhase: Phase {
        record.status == .migrating ? .running : .done
    }

    private var copyDetail: String {
        let bytes = record.manifest.values.reduce(Int64(0)) { $0 + $1.size }
        return String(localizable: .handoffScopeSize(String(record.manifest.count), ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)))
    }

    private var notePhase: Phase {
        record.status == .migrating ? (copyPhase == .done ? .running : .waiting) : .done
    }

    private var startPhase: Phase {
        switch record.status {
            case .migrating: return .waiting
            case .failed where !record.sessionStarted: return .waiting
            default: return .done
        }
    }

    private var startDetail: String {
        guard record.sessionStarted || record.status != .migrating else { return "" }
        var parts: [String] = []
        if let engine = record.engineLabel { parts.append(engine) }
        parts.append(String(localizable: .handoffSession(record.sessionShort)))
        return parts.joined(separator: " · ")
    }

    private func step(_ name: String, detail: String, phase: Phase) -> some View {
        HStack(spacing: 8) {
            switch phase {
                case .done:
                    Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)).foregroundStyle(WB.success).frame(width: 16)
                case .running:
                    ProgressView().controlSize(.mini).frame(width: 16)
                case .waiting:
                    Circle().strokeBorder(WB.dashed, lineWidth: 1).frame(width: 10, height: 10).frame(width: 16)
            }
            Text(name)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(phase == .waiting ? WB.text3 : WB.text)
            Text(detail)
                .font(.system(size: 12.5))
                .foregroundStyle(WB.text3)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
    }
}

/// "之后的步骤在 lab-01 上执行" between the card and the remote rows.
struct WorkbenchHandoffDivider: View {
    let text: String

    var body: some View {
        HStack(spacing: 10) {
            Rectangle().fill(WB.hairline).frame(height: 1)
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(WB.text3)
                .lineLimit(1)
                .fixedSize()
            Rectangle().fill(WB.hairline).frame(height: 1)
        }
    }
}

// MARK: - Remote approval

/// A question from the remote Agent: the tool and its input, allow or deny.
struct WorkbenchRemoteApprovalCard: View {
    let approval: RemoteApproval
    let hostName: String
    var isCloud = false
    /// A host's dsh: every device connected to the host gets the question, the first answer counts.
    var sharedWithDevices = false
    let onDecide: (Bool) -> Void
    /// Switches the conversation to Agent Auto, which also lets this question through.
    var onAuto: (() -> Void)? = nil

    private var input: [String: Any] {
        guard let data = approval.input.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return json
    }

    /// What to show in the block: a command, or a file path with the text going into it;
    /// anything else as pretty JSON. Nil when nothing is known about the call.
    private var shown: String? {
        let input = input
        if input.isEmpty { return nil }
        if let command = input["command"] as? String { return "$ " + command }
        if let path = (input["file_path"] as? String) ?? (input["path"] as? String) {
            var lines = [path]
            if let content = (input["content"] as? String) ?? (input["new_string"] as? String) {
                let preview = content.split(separator: "\n", omittingEmptySubsequences: false).prefix(6).joined(separator: "\n")
                lines.append("")
                lines.append(preview + (content.count > preview.count ? "\n…" : ""))
            }
            return lines.joined(separator: "\n")
        }
        return Self.pretty(approval.input)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "server.rack")
                    .foregroundStyle(WB.remote)
                Text(localizable: isCloud
                     ? .cloudApprovalTitle(ClaudeStream.displayName(for: approval.toolName))
                     : sharedWithDevices
                     ? .dshApprovalTitle(hostName, ClaudeStream.displayName(for: approval.toolName))
                     : .handoffApprovalTitle(hostName, ClaudeStream.displayName(for: approval.toolName)))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(WB.text)
            }
            if let shown {
                Text(verbatim: shown)
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(WB.text)
                    .textSelection(.enabled)
                    .lineLimit(10)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(WB.codeBlock))
            }
            if let reason = approval.reason {
                Text(localizable: .cloudApprovalReason(reason))
                    .font(.system(size: 13))
                    .foregroundStyle(WB.text2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(localizable: isCloud ? .cloudApprovalNote : sharedWithDevices ? .dshApprovalNote : .handoffApprovalNote)
                .font(.system(size: 12.5))
                .foregroundStyle(WB.text3)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button {
                    onDecide(true)
                } label: {
                    Text(localizable: .handoffApprovalAllow).frame(maxWidth: .infinity)
                }
                .buttonStyle(WBPrimaryButtonStyle())
                Button {
                    onDecide(false)
                } label: {
                    Text(localizable: .workbenchApprovalDeny).frame(maxWidth: .infinity)
                }
                .buttonStyle(WBOutlineButtonStyle(fontSize: 15))
            }
            if let onAuto {
                Button(action: onAuto) {
                    Label {
                        Text(localizable: .workbenchApprovalSwitchToAuto)
                    } icon: {
                        Image(systemName: "bolt.fill")
                    }
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(WB.warningText)
                    .frame(minHeight: 32)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(WB.surface))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(WB.remote, lineWidth: 1.5))
    }

    private static func pretty(_ raw: String) -> String {
        guard let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let pretty = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: pretty, encoding: .utf8) else { return raw }
        return text
    }
}

// MARK: - Strip

/// Above the composer while a conversation runs remotely: where, which session, and
/// whether the iPad can see it right now.
struct WorkbenchRemoteStrip: View {
    let record: HandoffRecord
    let link: HandoffStore.Link
    let model: String?

    var body: some View {
        HStack(spacing: 8) {
            WBStatusDot(color: dotColor)
            Text(text)
                .font(.system(size: 12.5, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
        }
        .frame(minHeight: 36)
        .foregroundStyle(WB.remoteText)
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .background(RoundedRectangle(cornerRadius: 10).fill(WB.remoteSoft))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(WB.remoteLine, lineWidth: 1))
    }

    private var dotColor: Color {
        switch link {
            case .reconnecting: return WB.warning
            case .live: return record.isTurnActive ? WB.remote : WB.online
            case .idle: return record.status == .failed ? WB.danger : WB.online
        }
    }

    private var text: String {
        if case .reconnecting(let since, _) = link {
            let minutes = max(1, Int(Date().timeIntervalSince(since) / 60))
            return String(localizable: .handoffStripReconnecting(record.hostName, String(minutes)))
        }
        if record.cloud != nil { return String(localizable: .cloudAccessHint) }
        var parts = [String(localizable: .handoffStripRunning(record.hostName))]
        if let engine = record.engineLabel { parts.append(engine) }
        parts.append(String(localizable: .handoffSession(record.sessionShort)))
        if record.costUSD > 0 { parts.append(String(format: "$%.2f", record.costUSD)) }
        return parts.joined(separator: " · ")
    }
}
#endif
