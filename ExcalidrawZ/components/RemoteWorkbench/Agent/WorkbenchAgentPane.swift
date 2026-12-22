//
//  WorkbenchAgentPane.swift
//  ExcalidrawZ
//
//  工作台右侧(或铺满)的 Agent,整套是工作台自己的界面:顶栏(Agent、模型、历史对话、
//  新对话、在哪运行)、对话、输入框(左下角是 Agent / Agent Auto / Ask 模式菜单)、输入框下的
//  权限说明。新对话的开始页先选在哪里运行(远程主机或云端文件夹)。
//  发送走 WorkbenchAgentController,回来的步骤由 HandoffStore 追加进对话。
//

import SwiftUI
import LLMCore

struct WorkbenchAgentPanel: View {
    let isFullWidth: Bool

    @EnvironmentObject private var agent: WorkbenchAgentController
    @EnvironmentObject private var workbench: RemoteWorkbenchState
    @EnvironmentObject private var llmState: LLMStateObject
    @ObservedObject private var flow = WorkbenchHandoffFlow.shared
    @ObservedObject private var handoff = HandoffStore.shared
    @ObservedObject private var hub = CloudHub.shared
    /// Observed so the capsule's menu comes back as soon as a host is added.
    @ObservedObject private var hostStore = RemoteHostStore.shared
    @State private var showsHistory = false
    @State private var pendingDeletion: Conversation?
    /// The history row slid open to show its delete button.
    @State private var swipedHistoryID: String?
    /// The header row's width, and each fit's natural width in it.
    @State private var headerRoom: CGFloat = 0
    @State private var headerWidths: [HeaderFit: CGFloat] = [:]

    var body: some View {
        VStack(spacing: 0) {
            header
            WorkbenchTranscriptView(isFullWidth: isFullWidth)
            if handoff.isReadOnly(handoff.record(for: agent.conversationID)) {
                WorkbenchReadOnlyHistoryBar(isFullWidth: isFullWidth, isFromGoneDrive: true)
            } else if agent.isReadOnlyHistory {
                WorkbenchReadOnlyHistoryBar(isFullWidth: isFullWidth)
            } else {
                WorkbenchComposer(isFullWidth: isFullWidth)
            }
        }
        .background(isFullWidth ? WB.surface : WB.dockedAgent)
    }

    private var header: some View {
        headerRow(fit: headerFit, interactive: true)
            .frame(minWidth: 0, maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { headerRoom = $0 }
            // Each fit's natural width, measured off screen; the row shows the first that fits.
            .background {
                ZStack {
                    ForEach(HeaderFit.allCases, id: \.self) { fit in
                        headerRow(fit: fit, interactive: false)
                            .fixedSize()
                            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { headerWidths[fit] = $0 }
                    }
                }
                .hidden()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            // Room for the drawer button (medium windows), which brings its own margin.
            .padding(.leading, isFullWidth && workbench.layout == .medium ? 4 : 16)
            .padding(.trailing, 6)
            .frame(height: WB.headerBandHeight)
    }

    /// The first fit whose natural width fits the header; the full one until measured.
    private var headerFit: HeaderFit {
        guard headerRoom > 0, headerWidths.count == HeaderFit.allCases.count else { return .full }
        return HeaderFit.allCases.first { headerWidths[$0, default: .infinity] <= headerRoom + 0.5 }
            ?? HeaderFit.allCases.last!
    }

    /// `interactive: false` builds a copy for measuring, without the popovers and sheets.
    private func headerRow(fit: HeaderFit, interactive: Bool) -> some View {
        HStack(spacing: fit.spacing) {
            // With a file open the drawer button sits on the tab strip instead.
            if isFullWidth {
                WorkbenchSidebarButton()
            }
            Image(systemName: "sparkles")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(WB.accentText)
                .accessibilityLabel(Text(verbatim: "Agent"))
                .accessibilityHidden(fit != .iconTitle)
            if fit != .iconTitle {
                Text(verbatim: "Agent")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(WB.text)
                    .fixedSize()
            }
            // Docked, the status bar already names the model.
            if isFullWidth, let model = handoff.modelName(for: agent.conversationID), !model.isEmpty {
                WBBadge(text: model, style: .plain)
                    .frame(maxWidth: 150, alignment: .leading)
            }
            Spacer(minLength: fit == .full ? 8 : 4)
            HStack(spacing: 0) {
                historyButton(interactive: interactive)
                headerIconButton("square.and.pencil", label: String(localizable: .workbenchNewConversation)) {
                    agent.newConversation()
                }
                .disabled(agent.conversationID == nil)
            }
            if fit == .full {
                Rectangle()
                    .fill(WB.hairline)
                    .frame(width: 1, height: 24)
                    .padding(.horizontal, 2)
            }
            runLocationControl(fit: fit.runLocation, interactive: interactive)
                // A truncating host name takes the room before the spacer does.
                .layoutPriority(fit.runLocation == .truncating || fit.runLocation == .compact ? 1 : 0)
        }
    }

    /// The capsule saying where this conversation works. Only a conversation that hasn't picked
    /// has a menu, saying where it can go; a new one with a single drive to go to names the drive.
    @ViewBuilder
    private func runLocationControl(fit: WorkbenchRunLocationControl.Fit, interactive: Bool) -> some View {
        let id = agent.conversationID
        let record = handoff.record(for: id)
        let location = handoff.location(for: id)
        let onlyPlace = id == nil ? flow.onlyPlace : nil
        let picks = !location.isRemote && onlyPlace == nil
        // Only once a machine was picked: picking itself is just the menu.
        let isMoving = record?.status == .migrating || flow.isBusy || (flow.step != .none && flow.step != .location && flow.step != .pick)
        let control = WorkbenchRunLocationControl(
            location: location,
            isCloud: (location.isRemote && record?.cloud != nil) || onlyPlace != nil,
            isPending: isMoving,
            action: picks ? { flow.showLocationMenu() } : nil,
            fit: fit
        )
        if interactive {
            control
                .popover(isPresented: Binding(get: { flow.showsPicker }, set: { flow.showsPicker = $0 }), arrowEdge: .top) {
                    SwiftUI.Group {
                        if flow.step == .location {
                            WorkbenchLocationMenu(flow: flow)
                        } else {
                            WorkbenchHandoffPicker(flow: flow)
                        }
                    }
                    .presentationCompactAdaptation(.popover)
                }
                .fixedModal(isPresented: Binding(get: { flow.showsSheet }, set: { flow.showsSheet = $0 }), size: CGSize(width: 520, height: 620)) {
                    WorkbenchHandoffSheet(flow: flow)
                }
        } else {
            control
        }
    }

    @ViewBuilder
    private func historyButton(interactive: Bool) -> some View {
        let button = headerIconButton("clock.arrow.circlepath", label: String(localizable: .workbenchConversationHistory)) {
            showsHistory.toggle()
        }
        .overlay(alignment: .topTrailing) {
            // Tasks waiting on a person.
            if hub.needsYouCount > 0 {
                Text(verbatim: String(hub.needsYouCount))
                    .font(.system(size: 10, weight: .bold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .frame(minWidth: 16, minHeight: 16)
                    .background(Capsule().fill(WB.danger))
                    .offset(x: -4, y: 4)
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("cloud.needsYouCount")
            }
        }
        .accessibilityIdentifier("agent.history")
        if interactive {
            button.popover(isPresented: $showsHistory, arrowEdge: .top) {
                historyMenu
                    .presentationCompactAdaptation(.popover)
            }
        } else {
            button
        }
    }

    private func headerIconButton(
        _ symbol: String,
        label: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .medium))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(WBHeaderIconButtonStyle())
        .accessibilityLabel(Text(label))
    }

    private var historyMenu: some View {
        // A synced task is listed once, by what its folder says about it.
        let conversations = agent.history(in: llmState).filter { handoff.record(for: $0.id)?.cloud == nil }
        let tasks = hub.tasks
        return WBMenuPanel(title: String(localizable: .workbenchConversationHistory)) {
            if conversations.isEmpty, tasks.isEmpty {
                Text(localizable: .workbenchNoConversationHistory)
                    .font(.system(size: 14))
                    .foregroundStyle(WB.text2)
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            } else {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(tasks) { task in
                            WorkbenchCloudTaskRow(task: task, isSelected: handoff.record(for: agent.conversationID)?.cloud?.sessionID == task.session.id) {
                                showsHistory = false
                                flow.openTask(task)
                            }
                        }
                        ForEach(conversations) { conversation in
                            HistorySwipeRow(
                                id: conversation.id,
                                canDelete: agent.canDelete(conversation.id),
                                openID: $swipedHistoryID
                            ) {
                                pendingDeletion = conversation
                            } content: { tapAllowed in
                                historyRow(conversation, tapAllowed: tapAllowed)
                            }
                        }
                    }
                }
                .frame(maxHeight: 420)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .task { await agent.loadHistory() }
        .onDisappear { swipedHistoryID = nil }
        .alert(
            String(localizable: .workbenchDeleteConversationTitle),
            isPresented: Binding(
                get: { pendingDeletion != nil },
                set: { if !$0 { pendingDeletion = nil } }
            ),
            presenting: pendingDeletion
        ) { conversation in
            Button(String(localizable: .workbenchCancel), role: .cancel) {}
            Button(String(localizable: .workbenchDeleteConversation), role: .destructive) {
                agent.deleteConversation(conversation.id)
            }
        } message: { conversation in
            Text(localizable: .workbenchDeleteConversationMessage(Self.title(of: conversation, limit: 30)))
        }
    }

    private func historyRow(_ conversation: Conversation, tapAllowed: @escaping () -> Bool) -> some View {
        WBMenuRow(isSelected: conversation.id == agent.conversationID) {
            guard tapAllowed() else { return }
            agent.openConversation(conversation.id)
            showsHistory = false
        } content: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(Self.title(of: conversation))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(WB.text)
                        .lineLimit(1)
                    if let record = handoff.record(for: conversation.id), record.status != .pulledBack, record.cloud == nil {
                        WorkbenchRemoteBadge(text: record.hostName)
                    }
                }
                Text(conversation.lastChatAt.formatted(.relative(presentation: .named)))
                    .font(.system(size: 12.5))
                    .foregroundStyle(WB.text3)
            }
        }
    }

    /// Conversations are never retitled, so the first question names them.
    static func title(of conversation: Conversation, limit: Int? = nil) -> String {
        let firstQuestion = conversation.messages.lazy.compactMap { message -> String? in
            guard case .content(let content) = message, content.role == .user else { return nil }
            let text = WorkbenchAgentController.splitMentions(content.content ?? "").text
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }.first
        guard let title = firstQuestion?.replacingOccurrences(of: "\n", with: " ") else {
            return String(localizable: .workbenchUntitledConversation)
        }
        if let limit, title.count > limit {
            return String(title.prefix(limit)) + "…"
        }
        return title
    }
}

/// A history row that slides left to uncover a rounded delete button. Built by hand
/// because the system swipe actions can't be rounded to match the menu rows.
private struct HistorySwipeRow<Content: View>: View {
    let id: String
    let canDelete: Bool
    /// Only one row is open at a time.
    @Binding var openID: String?
    let onDelete: () -> Void
    /// Gets a check for the row's own tap: lifting the finger after a sideways
    /// drag must not also open the conversation.
    @ViewBuilder var content: (_ tapAllowed: @escaping () -> Bool) -> Content

    private struct Swipe: Equatable {
        var dx: CGFloat = 0
        /// Decided by the first movement, so vertical drags keep scrolling the list.
        var isHorizontal: Bool?
    }

    // Resets by itself when the system cancels the drag, so a row never stays half open.
    @GestureState(resetTransaction: Transaction(animation: .spring(response: 0.3, dampingFraction: 0.86)))
    private var swipe = Swipe()
    @State private var swipeEndedAt = Date.distantPast

    private static var buttonWidth: CGFloat { 64 }
    private static var reveal: CGFloat { buttonWidth + 6 }
    private static var spring: Animation { .spring(response: 0.3, dampingFraction: 0.86) }

    private var isOpen: Bool { openID == id }

    private var offset: CGFloat {
        let raw = (isOpen ? -Self.reveal : 0) + swipe.dx
        // Past the button the row follows the finger at a third of the speed.
        return raw < -Self.reveal ? -Self.reveal + (raw + Self.reveal) / 3 : min(0, raw)
    }

    var body: some View {
        ZStack(alignment: .trailing) {
            if canDelete {
                deleteButton
            }
            content(tapAllowed)
                .disabled(isOpen)
                .background(RoundedRectangle(cornerRadius: 10).fill(WB.surface))
                .overlay {
                    // Tapping an open row just closes it.
                    if isOpen {
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture { close() }
                    }
                }
                .offset(x: offset)
        }
        .clipped()
        .simultaneousGesture(swipeGesture, including: canDelete ? .all : .subviews)
        .accessibilityAction(named: Text(localizable: .workbenchDeleteConversation)) {
            if canDelete { onDelete() }
        }
        .onChange(of: swipe.isHorizontal) { _, horizontal in
            if horizontal == true, !isOpen, openID != nil { close() }
        }
        .onChange(of: canDelete) { _, allowed in
            if !allowed, isOpen { close() }
        }
    }

    private func tapAllowed() -> Bool {
        swipe.isHorizontal != true && Date().timeIntervalSince(swipeEndedAt) > 0.3
    }

    private var deleteButton: some View {
        Button {
            close()
            onDelete()
        } label: {
            VStack(spacing: 3) {
                Image(systemName: "trash")
                    .font(.system(size: 15, weight: .semibold))
                Text(localizable: .workbenchDeleteConversation)
                    .font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(.white)
            .frame(width: Self.buttonWidth)
            .frame(maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color(uiColor: .systemRed)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(min(1, -offset / Self.reveal * 1.5))
        .accessibilityHidden(!isOpen)
    }

    private var swipeGesture: some Gesture {
        DragGesture(minimumDistance: 12)
            .updating($swipe) { value, state, _ in
                if state.isHorizontal == nil {
                    state.isHorizontal = abs(value.translation.width) > abs(value.translation.height)
                }
                if state.isHorizontal == true {
                    state.dx = value.translation.width
                }
            }
            .onEnded { value in
                guard abs(value.translation.width) > abs(value.translation.height) else { return }
                swipeEndedAt = Date()
                let projected = (isOpen ? -Self.reveal : 0) + value.predictedEndTranslation.width
                withAnimation(Self.spring) {
                    openID = projected < -Self.reveal / 2 ? id : (isOpen ? nil : openID)
                }
            }
    }

    private func close() {
        withAnimation(Self.spring) { openID = nil }
    }
}

/// What the Agent header gives up, in order, when the docked panel is too narrow for
/// it (a remote host's name, portrait, split view): everything always stays on screen.
private enum HeaderFit: CaseIterable {
    /// As designed.
    case full
    /// Tighter switch items and gaps, no divider before the switch.
    case tight
    /// The host name truncates in the middle.
    case truncating
    /// The "Agent" title folds to its ✦ icon, gaps and switch items at their narrowest.
    case iconTitle

    var spacing: CGFloat {
        switch self {
            case .full: return 8
            case .tight, .truncating: return 6
            case .iconTitle: return 4
        }
    }

    var runLocation: WorkbenchRunLocationControl.Fit {
        switch self {
            case .full: return .regular
            case .tight: return .tight
            case .truncating: return .truncating
            case .iconTitle: return .compact
        }
    }
}

/// A 44pt icon button in the Agent header: dims when disabled, tints while pressed.
private struct WBHeaderIconButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(WB.text2)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(configuration.isPressed ? WB.trackSoft : Color.clear)
            )
            .opacity(isEnabled ? 1 : 0.35)
    }
}

// MARK: - Transcript

struct WorkbenchTranscriptView: View {
    let isFullWidth: Bool

    @EnvironmentObject private var agent: WorkbenchAgentController
    @EnvironmentObject private var workbench: RemoteWorkbenchState
    @EnvironmentObject private var llmState: LLMStateObject
    @ObservedObject private var handoff = HandoffStore.shared
    @ObservedObject private var flow = WorkbenchHandoffFlow.shared
    @ObservedObject private var hub = CloudHub.shared

    var body: some View {
        let conversationID = agent.conversationID
        let messages = conversationID.flatMap { llmState.getConversation(by: $0)?.messages } ?? []
        let record = handoff.record(for: conversationID)
        let isBusy = record?.isTurnActive ?? false
        let items = WorkbenchTranscript.items(from: messages, isRunning: isBusy, autoApproved: { _ in false }, remoteHost: record?.hostName)
        let remoteApprovals = handoff.approvals(for: conversationID)
        let remoteQuestions = handoff.questions(for: conversationID)
        // Every finished turn gets its copy bar; the last one only once nothing is pending.
        let turns = WorkbenchTranscript.turns(items)
        let lastTurnSettled = !isBusy && remoteApprovals.isEmpty && remoteQuestions.isEmpty
        let inlineTurns = Array(turns.dropLast()) + (lastTurnSettled ? turns.suffix(1) : [])
        let cloudTask = record?.cloud
        let rows = WorkbenchTranscript.decorate(
            WorkbenchTranscript.rows(
                items,
                record: record,
                dividerText: cloudTask != nil ? String(localizable: .cloudDividerBelow) : record.map { String(localizable: .handoffDivider($0.hostName)) } ?? "",
                aboveText: cloudTask == nil ? nil : String(localizable: cloudTask?.movedFromDevice == true ? .cloudDividerAboveIPad : .cloudDividerAbove)
            ),
            actionsFor: inlineTurns
        )

        if items.isEmpty, cloudTask == nil, !isBusy, record?.status != .failed {
            WorkbenchAgentEmptyState(isFullWidth: isFullWidth)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    // A plain stack: a lazy one keeps re-measuring the variable-height
                    // rows (output cards, approval) and can spin the main thread.
                    VStack(alignment: .leading, spacing: 12) {
                        if let cloudTask, let workspace = hub.workspace(cloudTask.workspaceID) {
                            taskHeader(workspace, sessionID: cloudTask.sessionID)
                        }
                        ForEach(rows) { row in
                            switch row {
                                case .item(let item):
                                    WorkbenchChatRow(item: item)
                                case .handoffCard(let record):
                                    if record.cloud != nil, record.cloud?.movedFromDevice != true {
                                        WorkbenchCloudHandoverCard(record: record)
                                    } else {
                                        WorkbenchHandoffCard(record: record) {
                                            flow.giveUp(conversationID: record.conversationID)
                                        }
                                    }
                                case .handoffDivider(let text), .handoffAbove(let text):
                                    WorkbenchHandoffDivider(text: text)
                                case .turnActions(let turn):
                                    if !turn.replyText.isEmpty {
                                        WorkbenchTurnActionBar(copyText: turn.replyText)
                                    }
                            }
                        }
                        ForEach(remoteApprovals) { remoteApproval in
                            WorkbenchRemoteApprovalCard(
                                approval: remoteApproval,
                                hostName: record?.hostName ?? "",
                                isCloud: record?.cloud != nil,
                                sharedWithDevices: record?.dsh != nil,
                                onDecide: { allow in handoff.answer(remoteApproval, allow: allow) },
                                // A host set to confirm first keeps asking under Agent Auto.
                                onAuto: handoff.autoLetsThrough(record) ? {
                                    agent.choose(.auto)
                                    handoff.answer(remoteApproval, allow: true)
                                } : nil
                            )
                            .id(remoteApproval.id)
                        }
                        ForEach(remoteQuestions) { question in
                            WorkbenchQuestionCard(question: question) { answers in
                                handoff.answer(question, answers: answers)
                            }
                            .id(question.id)
                        }
                        if let record, record.status == .failed, record.sessionStarted, let text = record.lastError {
                            WorkbenchErrorRow(text: text) { handoff.retry(record.conversationID) }
                        }
                        if isBusy, remoteApprovals.isEmpty, remoteQuestions.isEmpty, record?.status != .migrating {
                            WorkbenchBusyRow()
                        }
                        Color.clear.frame(height: 1).id(Self.bottomID)
                    }
                    .frame(maxWidth: 720, alignment: .leading)
                    .padding(.horizontal, isFullWidth ? 24 : 16)
                    .padding(.vertical, 16)
                    .frame(maxWidth: .infinity)
                }
                .defaultScrollAnchor(.bottom)
                .scrollDismissesKeyboard(.interactively)
                // A file the Agent linked ("output/a.pptx") opens from the folder in a tab;
                // web links go to the browser.
                .environment(\.openURL, OpenURLAction { url in
                    guard let workspaceID = cloudTask?.workspaceID, url.scheme == nil || url.scheme == "file" else { return .systemAction }
                    let link = url.absoluteString
                    Task { @MainActor in
                        if let tab = await hub.fileTab(workspaceID: workspaceID, link: link) { workbench.open(tab) }
                    }
                    return .handled
                })
                // A tap anywhere in the transcript clears a text selection, as in iOS.
                .simultaneousGesture(TapGesture().onEnded { WBTextView.clearSelection() })
                .onChange(of: followKey(items, isBusy: isBusy) + "-\(remoteApprovals.count)-\(remoteQuestions.count)-\(record?.status.rawValue ?? "")") { _, _ in
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo(Self.bottomID, anchor: .bottom)
                    }
                }
            }
        }
    }

    private static let bottomID = "workbench-transcript-bottom"

    /// "整理 Q3 渠道复盘，写成报告 · 渠道复盘" over a synced task.
    private func taskHeader(_ workspace: CloudWorkspace, sessionID: String) -> some View {
        HStack(spacing: 6) {
            Text(workspace.sessions[sessionID]?.title ?? "")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(WB.text)
                .lineLimit(1)
            Text(verbatim: "·").foregroundStyle(WB.text3)
            Text(hub.name(of: workspace))
                .font(.system(size: 13))
                .foregroundStyle(WB.text3)
                .lineLimit(1)
        }
    }

    /// Grows with every new row and every streamed character.
    private func followKey(_ items: [WorkbenchChatItem], isBusy: Bool) -> String {
        "\(items.count)-\(items.last?.growthKey ?? 0)-\(isBusy)"
    }
}

// MARK: - Composer

struct WorkbenchComposer: View {
    let isFullWidth: Bool

    @EnvironmentObject private var agent: WorkbenchAgentController
    /// Both observed so a picked mode shows at once: Agent Auto is kept per conversation in
    /// `llmState`, Ask in the preferences.
    @EnvironmentObject private var llmState: LLMStateObject
    @ObservedObject private var prefs = AIChatPreferences.shared
    @ObservedObject private var hostStore = RemoteHostStore.shared
    /// Observed so a drive's changed access level shows in the hint right away.
    @ObservedObject private var cloudSettings = CloudSettings.shared
    /// Observed so a new conversation's only drive shows in the hint once it's read.
    @ObservedObject private var hub = CloudHub.shared
    @FocusState private var isFocused: Bool
    @State private var showsModeMenu = false

    /// Observed so the send button turns into stop while a turn runs.
    @ObservedObject private var handoff = HandoffStore.shared
    /// A new task is being set up somewhere else: what is typed now belongs to it, not to the
    /// conversation still on screen, so it waits until that one is shown.
    @ObservedObject private var flow = WorkbenchHandoffFlow.shared

    /// The same three everywhere: the cloud sets each turn's permission as a host does.
    private var mode: WorkbenchAgentMode { agent.mode }
    private var modes: [WorkbenchAgentMode] { WorkbenchAgentMode.allCases }
    /// The conversation runs on a remote machine (Claude Code); the strip says where.
    private var remoteRecord: HandoffRecord? {
        guard case .remote(let record) = handoff.location(for: agent.conversationID) else { return nil }
        return record
    }
    private var isRemote: Bool { remoteRecord != nil }
    /// The drive a new conversation goes to when it's the only place to run.
    private var onlyDriveID: String? {
        agent.conversationID == nil ? WorkbenchHandoffFlow.shared.onlyPlace?.id : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let record = remoteRecord, record.cloud != nil {
                if record.status == .migrating, record.cloud?.movedFromDevice != true {
                    WorkbenchCloudWaitStrip(record: record)
                } else if case .reconnecting = handoff.link(for: record.conversationID) {
                    WorkbenchRemoteStrip(record: record, link: handoff.link(for: record.conversationID), model: nil)
                }
            } else if let record = remoteRecord {
                WorkbenchRemoteStrip(
                    record: record,
                    link: handoff.link(for: record.conversationID),
                    model: handoff.models[record.conversationID]
                )
            } else if mode == .auto {
                autoStrip
            }
            if !agent.mentions.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(agent.mentions) { mention in
                            mentionChip(mention)
                        }
                    }
                }
            }
            if let count = remoteRecord?.queued.count, count > 0 {
                // While connecting, nothing is replying yet: they go once it's up.
                Text(localizable: remoteRecord?.status == .migrating ? .workbenchQueuedUntilConnected(String(count)) : .workbenchQueuedCount(String(count)))
                    .font(.system(size: 12.5))
                    .foregroundStyle(WB.text3)
            }
            box
            Text(accessHint)
                .font(.system(size: 12))
                .foregroundStyle(mode == .auto ? WB.warningText : (isRemote ? WB.remoteText : WB.text3))
                .lineLimit(2)
        }
        .frame(maxWidth: 720, alignment: .leading)
        .padding(.horizontal, isFullWidth ? 24 : 16)
        .padding(.top, 12)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity)
        .background(isFullWidth ? WB.surface : WB.dockedAgent)
        .overlay(alignment: .top) {
            if !isFullWidth {
                Rectangle().fill(WB.hairline).frame(height: 1)
            }
        }
        .onChange(of: agent.focusRequest) { _, _ in
            isFocused = true
        }
    }

    private var box: some View {
        VStack(spacing: 0) {
            TextField(placeholder, text: $agent.draft, axis: .vertical)
                .font(.system(size: 15))
                .foregroundStyle(WB.text)
                .lineLimit(2...6)
                .focused($isFocused)
                .accessibilityIdentifier("agent.composer")
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 2)
                // Hardware keyboard: Return sends, Shift-Return adds a line.
                .onKeyPress(keys: [.return]) { press in
                    if press.modifiers.contains(.shift) { return .ignored }
                    if !flow.isBusy { agent.send() }
                    return .handled
                }
                // Shift-Tab steps through Agent, Agent Auto and Ask.
                .onKeyPress(keys: [.tab]) { press in
                    guard press.modifiers.contains(.shift) else { return .ignored }
                    agent.choose(modes.contains(mode.next) ? mode.next : mode.next.next)
                    return .handled
                }
            HStack(spacing: 8) {
                // The mode decides the remote turns' approvals too.
                modeButton
                // Docked there is no room next to the mode button.
                if isFullWidth {
                    Text(localizable: .workbenchComposerHint)
                        .font(.system(size: 12))
                        .foregroundStyle(WB.icon)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                sendButton
            }
            .padding(.leading, 6)
            .padding(.trailing, 4)
            .padding(.bottom, 4)
        }
        .background(RoundedRectangle(cornerRadius: 16).fill(WB.surface))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(boxBorder, lineWidth: 1)
        )
        .background(
            RoundedRectangle(cornerRadius: 19)
                .fill(isFocused ? (isRemote ? WB.remoteSoft : (mode == .auto ? WB.warningSoft : WB.accentSoft)) : Color.clear)
                .padding(-3)
        )
        .animation(.easeOut(duration: 0.15), value: isFocused)
        .contentShape(Rectangle())
        .onTapGesture { isFocused = true }
    }

    private var placeholder: String {
        guard let record = remoteRecord else {
            return String(localizable: onlyDriveID == nil ? .workbenchAgentInputPlaceholder : .cloudComposerPlaceholder)
        }
        guard record.cloud != nil else { return String(localizable: .handoffComposerPlaceholder(record.hostName)) }
        return String(localizable: .cloudComposerPlaceholder)
    }

    private var sendButton: some View {
        let stops = agent.isRunning && !agent.canSend
        let enabled = stops || (agent.canSend && !flow.isBusy)
        return Button {
            if stops {
                agent.stop()
            } else {
                agent.send()
                // Tapping send puts the keyboard away; Return on a hardware keyboard keeps focus.
                isFocused = false
            }
        } label: {
            Image(systemName: stops ? "stop.fill" : "arrow.up")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
                .background(Circle().fill(enabled ? (isRemote ? WB.remote : (mode == .auto ? WB.warning : WB.accent)) : WB.dashed))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(Text(localizable: stops ? .workbenchStop : .workbenchSend))
        .accessibilityIdentifier("agent.send")
    }

    private func mentionChip(_ mention: WorkbenchMention) -> some View {
        HStack(spacing: 2) {
            Text(verbatim: "@" + mention.name)
                .font(.system(size: 13))
                .foregroundStyle(WB.text)
                .lineLimit(1)
                .padding(.leading, 8)
            Button {
                agent.removeMention(mention)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(WB.text2)
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(localizable: .workbenchRemoveMention(mention.name)))
        }
        .background(RoundedRectangle(cornerRadius: 8).fill(WB.trackSoft))
    }

    private var boxBorder: Color {
        if isRemote { return isFocused ? WB.remote : WB.remoteLine }
        switch (mode == .auto, isFocused) {
            case (true, true): return WB.warning
            case (true, false): return WB.warningLine
            case (false, true): return WB.accent
            case (false, false): return WB.fieldBorder
        }
    }

    // MARK: Mode

    private var modeButton: some View {
        Button {
            showsModeMenu.toggle()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: mode.symbol)
                    .font(.system(size: 12, weight: .semibold))
                Text(verbatim: mode.title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize()
                Image(systemName: "chevron.up")
                    .font(.system(size: 9, weight: .bold))
                    .opacity(0.6)
            }
            .foregroundStyle(mode.foreground)
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 9).fill(mode.fill))
            .overlay(
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(mode == .auto ? WB.warningLine : Color.clear, lineWidth: 1)
            )
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showsModeMenu, arrowEdge: .bottom) {
            modeMenu
                .presentationCompactAdaptation(.popover)
        }
        .accessibilityLabel(Text(localizable: .workbenchModeButton(mode.title)))
    }

    private var modeMenu: some View {
        WBMenuPanel(title: String(localizable: .workbenchModeMenuTitle)) {
            ForEach(modes, id: \.self) { item in
                WBMenuRow(
                    isSelected: item == mode,
                    selectedFill: item == .auto ? WB.warningSoft : WB.accentSoft,
                    checkColor: item == .auto ? WB.warningText : WB.accentText
                ) {
                    pick(item)
                } content: {
                    WBIconTile(
                        systemName: item.symbol,
                        size: 28,
                        radius: 8,
                        iconSize: 13,
                        foreground: item.foreground,
                        background: item.fill
                    )
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: item.title)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(WB.text)
                        Text(item.detail)
                            .font(.system(size: 12))
                            .foregroundStyle(WB.text3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Text(localizable: .workbenchModeShortcut)
                .font(.system(size: 11.5))
                .foregroundStyle(WB.text3)
                .padding(.horizontal, 10)
                .padding(.top, 4)
        }
    }

    private func pick(_ item: WorkbenchAgentMode) {
        showsModeMenu = false
        agent.choose(item)
    }

    /// Above the input while Auto is on, so it is never forgotten; "退出" goes back to Agent.
    private var autoStrip: some View {
        HStack(spacing: 8) {
            Image(systemName: "bolt.fill")
                .font(.system(size: 12))
            Text(localizable: .workbenchAutoStrip)
                .font(.system(size: 12.5, weight: .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            Spacer(minLength: 4)
            Button {
                agent.choose(.agent)
            } label: {
                Text(localizable: .workbenchAutoExit)
                    .font(.system(size: 12.5, weight: .semibold))
                    .padding(.horizontal, 12)
                    .frame(height: 28)
                    .background(RoundedRectangle(cornerRadius: 7).fill(WB.surface))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(WB.warningLine, lineWidth: 1))
                    .frame(minWidth: 44, minHeight: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .foregroundStyle(WB.warningText)
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .background(RoundedRectangle(cornerRadius: 10).fill(WB.warningSoft))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(WB.warningLine, lineWidth: 1))
    }

    /// What the assistant may do on the shown machines (`hostStore` is observed so a changed
    /// access level shows right away).
    private var accessHint: String {
        _ = hostStore.hosts
        if let record = remoteRecord {
            if let cloud = record.cloud {
                return cloudHint(workspaceID: cloud.workspaceID)
            }
            if record.dsh != nil, let host = hostStore.host(id: record.hostID) {
                let permission: HandoffRecord.Permission = mode == .ask ? .ask : mode == .auto ? .bypass : .forward
                switch HandoffStore.dshPreset(access: host.agentAccess, permission: permission) {
                    case .locked: return String(localizable: .dshHintLocked(record.hostName))
                    case .readOnly: return String(localizable: .dshHintConfirm(record.hostName))
                    case .workspaceWrite: return String(localizable: .dshHintWorkspace(record.hostName))
                    case .fullAccess: return String(localizable: .dshHintFull(record.hostName))
                }
            }
            switch mode {
                case .agent: return String(localizable: .handoffAccessHint(record.hostName))
                case .auto: return String(localizable: .handoffAccessHintAuto(record.hostName))
                case .ask: return String(localizable: .handoffAccessHintAsk(record.hostName))
            }
        }
        if let workspaceID = onlyDriveID {
            return cloudHint(workspaceID: workspaceID)
        }
        return String(localizable: .agentHintPickLocation)
    }

    /// What a drive's task may do: the drive's access level, capped by the mode.
    private func cloudHint(workspaceID: String) -> String {
        guard let drive = CloudSettings.shared.drive(forWorkspace: workspaceID) else { return String(localizable: .cloudAccessHint) }
        let permission: HandoffRecord.Permission = mode == .ask ? .ask : mode == .auto ? .bypass : .forward
        switch HandoffStore.dshPreset(access: drive.access, permission: permission) {
            case .locked: return String(localizable: .cloudHintLocked(drive.name))
            case .readOnly: return String(localizable: .cloudHintConfirm(drive.name))
            case .workspaceWrite: return String(localizable: .cloudHintWorkspace(drive.name))
            case .fullAccess: return String(localizable: .cloudHintFull(drive.name))
        }
    }
}

private extension WorkbenchAgentMode {
    var title: String {
        switch self {
            case .agent: return "Agent"
            case .auto: return "Agent Auto"
            case .ask: return "Ask"
        }
    }

    var detail: String {
        switch self {
            case .agent: return String(localizable: .workbenchModeAgentDetail)
            case .auto: return String(localizable: .workbenchModeAutoDetail)
            case .ask: return String(localizable: .workbenchModeAskDetail)
        }
    }

    var symbol: String {
        switch self {
            case .agent: return "terminal"
            case .auto: return "bolt.fill"
            case .ask: return "bubble.left"
        }
    }

    var foreground: Color {
        switch self {
            case .agent: return WB.text
            case .auto: return WB.warningText
            case .ask: return WB.accentText
        }
    }

    var fill: Color {
        switch self {
            case .agent: return WB.chip
            case .auto: return WB.warningSoft
            case .ask: return WB.accentSoft
        }
    }
}

// MARK: - Read-only history

/// Instead of the composer under a conversation the iPad's own Agent had (older builds), one
/// whose remote session was given up, or one of a cloud drive this device no longer has: it can
/// be read, and a new one started.
struct WorkbenchReadOnlyHistoryBar: View {
    let isFullWidth: Bool
    var isFromGoneDrive = false

    @EnvironmentObject private var agent: WorkbenchAgentController

    var body: some View {
        HStack(spacing: 12) {
            Text(localizable: isFromGoneDrive ? .agentReadOnlyGoneDrive : .agentReadOnlyHistory)
                .font(.system(size: 13.5))
                .foregroundStyle(WB.text2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button(String(localizable: .workbenchNewConversation)) {
                agent.newConversation()
            }
            .buttonStyle(WBPrimaryButtonStyle(height: 40, fontSize: 14))
            .fixedSize()
        }
        .padding(12)
        .wbCard(radius: 14)
        .frame(maxWidth: 720, alignment: .leading)
        .padding(.horizontal, isFullWidth ? 24 : 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
        .background(isFullWidth ? WB.surface : WB.dockedAgent)
    }
}

// MARK: - Start screen

/// Shown while the conversation is empty. Before a new conversation has a place to run: where
/// it can (synced folders, remote machines), and, with a computer paired, what can be carried
/// on. Once it runs on a machine: that it's ready, and a suggestion.
struct WorkbenchAgentEmptyState: View {
    let isFullWidth: Bool

    @EnvironmentObject private var workbench: RemoteWorkbenchState
    @EnvironmentObject private var agent: WorkbenchAgentController
    @EnvironmentObject private var llmState: LLMStateObject
    @ObservedObject private var hostStore = RemoteHostStore.shared
    @ObservedObject private var hub = CloudHub.shared
    @ObservedObject private var settings = CloudSettings.shared
    @ObservedObject private var handoff = HandoffStore.shared
    @ObservedObject private var flow = WorkbenchHandoffFlow.shared

    var body: some View {
        ScrollView {
            SwiftUI.Group {
                if let record = handoff.record(for: agent.conversationID), record.cloud == nil {
                    ready(record)
                } else {
                    choose
                }
            }
            .frame(maxWidth: 720, alignment: .leading)
            .padding(.horizontal, isFullWidth ? 24 : 16)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    /// A new conversation: where it can run, then what can be carried on and the recent files.
    private var choose: some View {
        VStack(alignment: .leading, spacing: isFullWidth ? 24 : 14) {
            VStack(spacing: 10) {
                WBIconTile(systemName: "sparkles", size: isFullWidth ? 56 : 44, radius: isFullWidth ? 16 : 12, iconSize: isFullWidth ? 26 : 20)
                Text(localizable: .agentStartTitle)
                    .font(.system(size: isFullWidth ? 26 : 19, weight: .bold))
                    .foregroundStyle(WB.text)
                    .multilineTextAlignment(.center)
                Text(localizable: .agentStartSubtitle)
                    .font(.system(size: isFullWidth ? 15 : 13.5))
                    .foregroundStyle(WB.text2)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 520)
            }
            .frame(maxWidth: .infinity)

            VStack(alignment: .leading, spacing: 8) {
                WBCaption(text: String(localizable: .locationNewTitle))
                ForEach(hub.workspaces) { workspace in
                    choiceRow("cloud", String(localizable: .locationToCloud(hub.name(of: workspace))), String(localizable: .cloudPickDetail)) {
                        flow.newCloudTask(workspaceID: workspace.id)
                    }
                    .accessibilityIdentifier("start.cloud.\(workspace.name)")
                }
                ForEach(flow.hostChoices()) { choice in
                    choiceRow("server.rack", choice.host.name, choice.disabledReason ?? String(localizable: .locationToHostDetail)) {
                        flow.pick(choice.host.id)
                    }
                    .disabled(choice.disabledReason != nil || flow.isBusy)
                    .accessibilityIdentifier("start.host.\(choice.host.name)")
                }
                choiceRow("plus", String(localizable: .workbenchAddHost), String(localizable: .agentStartAddHostDetail)) {
                    workbench.isAddHostPresented = true
                }
                if settings.drives.isEmpty {
                    choiceRow("externaldrive.badge.plus", String(localizable: .workbenchAddDrive), String(localizable: .locationAddDriveDetail)) {
                        hub.prompt = .addDrive
                    }
                    .accessibilityIdentifier("cloud.addDrive")
                }
            }

            if !hub.tasks.isEmpty || !earlier.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    WBCaption(text: String(localizable: .cloudResumeList))
                    ForEach(hub.tasks) { task in
                        WorkbenchCloudTaskRow(task: task, isSelected: false) { flow.openTask(task) }
                            .wbCard(radius: 12)
                    }
                    ForEach(earlier) { conversation in
                        WBMenuRow(isSelected: false) {
                            agent.openConversation(conversation.id)
                        } content: {
                            WBIconTile(systemName: "server.rack", size: 30, radius: 8, iconSize: 14, foreground: WB.remoteText, background: WB.remoteSoft)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(WorkbenchAgentPanel.title(of: conversation))
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(WB.text)
                                    .lineLimit(1)
                                Text(verbatim: (handoff.record(for: conversation.id)?.hostName ?? "") + " · " + conversation.lastChatAt.formatted(.relative(presentation: .named)))
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(WB.text3)
                                    .lineLimit(1)
                            }
                        }
                        .wbCard(radius: 12)
                    }
                }
            }

            if isFullWidth, !workbench.recentFiles.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    WBCaption(text: String(localizable: .workbenchRecentFiles))
                    LazyVGrid(
                        columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)],
                        spacing: 8
                    ) {
                        ForEach(workbench.recentFiles) { tab in
                            recentCard(tab)
                        }
                    }
                }
            }
        }
        .padding(.top, isFullWidth ? 48 : 20)
        .padding(.bottom, 24)
    }

    /// The latest three conversations still running on a remote machine.
    private var earlier: [Conversation] {
        Array(agent.history(in: llmState).filter { conversation in
            guard let record = handoff.record(for: conversation.id) else { return false }
            return record.cloud == nil && record.status != .pulledBack
        }.prefix(3))
    }

    private func choiceRow(_ symbol: String, _ title: String, _ detail: String, action: @escaping () -> Void) -> some View {
        WBMenuRow(isSelected: false, action: action) {
            WBIconTile(systemName: symbol, size: 30, radius: 8, iconSize: 14, foreground: WB.remoteText, background: WB.remoteSoft)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(WB.text)
                    .lineLimit(1)
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(WB.text3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .wbCard(radius: 12)
    }

    /// Claude Code is ready on the machine; nothing was said yet.
    private func ready(_ record: HandoffRecord) -> some View {
        let readOnly = hostStore.host(id: record.hostID)?.agentAccess == .readOnly
        return VStack(alignment: .leading, spacing: isFullWidth ? 28 : 14) {
            VStack(spacing: 12) {
                WBIconTile(systemName: "server.rack", size: isFullWidth ? 56 : 44, radius: isFullWidth ? 16 : 12, iconSize: isFullWidth ? 26 : 20, foreground: WB.remoteText, background: WB.remoteSoft)
                Text(localizable: .workbenchAgentHeroTitle(record.hostName))
                    .font(.system(size: isFullWidth ? 26 : 19, weight: .bold))
                    .foregroundStyle(WB.text)
                    .multilineTextAlignment(.center)
                Text(localizable: .agentReadyOnHost(record.hostName))
                    .font(.system(size: isFullWidth ? 15 : 13.5))
                    .foregroundStyle(WB.text2)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 520)
            }
            .frame(maxWidth: .infinity)
            VStack(alignment: .leading, spacing: 10) {
                WBCaption(text: String(localizable: .workbenchAgentTry))
                Button {
                    agent.focusComposer(with: String(localizable: .workbenchSuggestRemote))
                } label: {
                    HStack(spacing: 12) {
                        WBIconTile(systemName: "square.on.circle", size: 40, radius: 11, iconSize: 18)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(localizable: .workbenchSuggestRemote)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(WB.text)
                                .multilineTextAlignment(.leading)
                            Text(localizable: readOnly ? .workbenchSuggestRemoteStepsReadOnly : .workbenchSuggestRemoteSteps)
                                .font(.system(size: 13))
                                .foregroundStyle(WB.text3)
                                .multilineTextAlignment(.leading)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(WB.icon)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, minHeight: 68, alignment: .leading)
                    .wbCard(radius: 14)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, isFullWidth ? 48 : 20)
        .padding(.bottom, 24)
    }

    private func recentCard(_ tab: WorkbenchTab) -> some View {
        Button {
            workbench.open(tab)
        } label: {
            HStack(spacing: 10) {
                if let node = tab.node {
                    Image(systemName: WorkbenchFileIcon.symbol(for: node))
                        .font(.system(size: 15))
                        .foregroundStyle(WorkbenchFileIcon.color(for: node))
                        .frame(width: 20, height: 20)
                }
                VStack(alignment: .leading, spacing: 0) {
                    Text(tab.title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(WB.text)
                        .lineLimit(1)
                    Text(location(of: tab))
                        .font(.system(size: 12.5))
                        .foregroundStyle(WB.text3)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
            .wbCard()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// "ubuntu-lab · ~/projects/shop-api", "这台设备 · /Downloads".
    private func location(of tab: WorkbenchTab) -> String {
        switch tab {
            case .remoteFile(let hostID, let node):
                let name = hostStore.host(id: hostID)?.name ?? ""
                var folder = (node.path as NSString).deletingLastPathComponent
                if let home = workbench.remoteHomes[hostID], folder == home || folder.hasPrefix(home + "/") {
                    folder = "~" + folder.dropFirst(home.count)
                }
                return "\(name) · \(folder)"
            case .localFile(let node):
                let root = RemoteLocalFiles.rootURL.path
                let folder = (node.path as NSString).deletingLastPathComponent
                let relative = folder.hasPrefix(root) ? String(folder.dropFirst(root.count)) : folder
                return "\(String(localizable: .workbenchThisDevice)) · \(relative.isEmpty ? "/" : relative)"
            case .syncedFile(let ref):
                return ref.folderName
        }
    }
}
