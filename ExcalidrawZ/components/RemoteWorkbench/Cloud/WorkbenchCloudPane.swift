//
//  WorkbenchCloudPane.swift
//  ExcalidrawZ
//
//  The drive's tasks inside the Agent panel: the rows of the list, the capsule's menu, the wait
//  while the sandbox starts, and the Agent's questions.
//

#if os(iOS)
import SwiftUI
import UIKit

// MARK: - Task rows

/// A task in a list: what it is, which folder, where it works and when.
struct WorkbenchCloudTaskRow: View {
    let task: CloudTask
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        WBMenuRow(isSelected: isSelected, action: action) {
            WBIconTile(systemName: "cloud", size: 30, radius: 8, iconSize: 14, foreground: WB.remoteText, background: WB.remoteSoft)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(task.title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(WB.text)
                        .lineLimit(1)
                    if task.needsYou {
                        WBBadge(text: String(localizable: .cloudTaskNeedsYou), style: .accent)
                    }
                }
                Text(Self.detail(task))
                    .font(.system(size: 12.5))
                    .foregroundStyle(WB.text3)
                    .lineLimit(1)
            }
        }
        .accessibilityIdentifier("cloud.session.\(task.session.id)")
    }

    /// "云盘 · 云端运行中 · 10:31".
    @MainActor static func detail(_ task: CloudTask) -> String {
        let place = String(localizable: task.isRunning ? .cloudTaskRunningInCloud : (task.workspace.isResting ? .cloudTaskResting : .cloudTaskInCloud))
        return [CloudHub.shared.name(of: task.workspace), place, CloudTime.text(task.session.updatedAt)].joined(separator: " · ")
    }
}

// MARK: - Location menu

/// The capsule's menu, before a conversation has picked: where it can run, with what that
/// means. Once it runs somewhere it stays there, so there is no menu.
struct WorkbenchLocationMenu: View {
    @ObservedObject var flow: WorkbenchHandoffFlow

    @ObservedObject private var hub = CloudHub.shared
    @ObservedObject private var settings = CloudSettings.shared

    var body: some View {
        WBMenuPanel(title: String(localizable: .locationNewTitle)) {
            if !settings.drives.isEmpty {
                WorkbenchCloudPickRows(flow: flow)
            } else {
                row("externaldrive.badge.plus", String(localizable: .workbenchAddDrive), String(localizable: .locationAddDriveDetail)) {
                    flow.step = .none
                    hub.prompt = .addDrive
                }
                .accessibilityIdentifier("cloud.addDrive")
            }
            row("server.rack", String(localizable: .locationToHost), String(localizable: .locationToHostDetail)) { flow.startRemote() }
                .accessibilityIdentifier("location.toHost")
        }
    }

    private func row(_ symbol: String, _ title: String, _ detail: String, action: @escaping () -> Void) -> some View {
        WBMenuRow(isSelected: false, action: action) {
            WBIconTile(systemName: symbol, size: 30, radius: 8, iconSize: 14, foreground: WB.remoteText, background: WB.remoteSoft)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(WB.text)
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(WB.text3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// One row per synced folder: start a task there.
struct WorkbenchCloudPickRows: View {
    @ObservedObject var flow: WorkbenchHandoffFlow
    @ObservedObject private var hub = CloudHub.shared

    var body: some View {
        VStack(spacing: 0) {
            ForEach(hub.workspaces) { workspace in
                WBMenuRow(isSelected: false) {
                    flow.newCloudTask(workspaceID: workspace.id)
                } content: {
                    WBIconTile(systemName: "cloud", size: 30, radius: 8, iconSize: 14, foreground: WB.remote, background: WB.remoteSoft)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(localizable: .locationToCloud(hub.name(of: workspace)))
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(WB.text)
                            .lineLimit(1)
                        Text(localizable: .cloudPickDetailCloudOnly)
                            .font(.system(size: 12))
                            .foregroundStyle(WB.text3)
                            .lineLimit(2)
                    }
                }
                .accessibilityIdentifier("cloud.pick.\(workspace.name)")
            }
            // No computer needed: a folder that lives in the cloud only.
            WBMenuRow(isSelected: false) {
                flow.step = .none
                hub.prompt = .newFolder(driveID: nil)
            } content: {
                WBIconTile(systemName: "folder.badge.plus", size: 30, radius: 8, iconSize: 14, foreground: WB.remote, background: WB.remoteSoft)
                VStack(alignment: .leading, spacing: 1) {
                    Text(localizable: .locationNewCloudFolder)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(WB.text)
                        .lineLimit(1)
                    Text(localizable: .locationNewCloudFolderDetail)
                        .font(.system(size: 12))
                        .foregroundStyle(WB.text3)
                        .lineLimit(2)
                }
            }
            .accessibilityIdentifier("cloud.newFolder")
        }
    }
}

// MARK: - Carrying on

/// Above the composer while a task connects. Typing goes on meanwhile; it's sent once connected.
struct WorkbenchCloudWaitStrip: View {
    let record: HandoffRecord

    @ObservedObject private var hub = CloudHub.shared

    private static let slowAfter: TimeInterval = 5

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            HStack(spacing: 8) {
                ProgressView().controlSize(.mini)
                Text(text(at: context.date))
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(2)
                Spacer(minLength: 4)
            }
            .foregroundStyle(WB.remoteText)
            .padding(.horizontal, 10)
            .frame(minHeight: 36)
            .background(RoundedRectangle(cornerRadius: 10).fill(WB.remoteSoft))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(WB.remoteLine, lineWidth: 1))
            .accessibilityIdentifier("cloud.waitStrip")
        }
    }

    private var workspace: CloudWorkspace? { hub.workspace(record.cloud?.workspaceID) }

    private func text(at date: Date) -> String {
        let waited = date.timeIntervalSince(record.migratedAt)
        // A sandbox starting from nothing takes about 20 seconds; say so instead of "a few seconds".
        if startsCloud { return String(localizable: waited > Self.slowStartAfter ? .cloudWaitSlow : .cloudWaitStarting) }
        return String(localizable: waited > Self.slowAfter ? .cloudWaitSlow : .cloudWaitConnecting)
    }

    private static let slowStartAfter: TimeInterval = 45

    /// No sandbox is up yet: the cloud is resting, or starting one.
    private var startsCloud: Bool {
        guard let workspace else { return false }
        return workspace.isResting || workspace.sandbox?.status == "starting"
    }
}

/// In the transcript where a task moved: handing over, then connected.
struct WorkbenchCloudHandoverCard: View {
    let record: HandoffRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(WB.remote)
                Text(localizable: .cloudCardContinued)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(WB.text)
                Spacer(minLength: 0)
                Text(record.migratedAt.formatted(date: .omitted, time: .shortened))
                    .font(.system(size: 12))
                    .foregroundStyle(WB.text3)
            }
            HStack(spacing: 8) {
                if record.status == .migrating {
                    ProgressView().controlSize(.mini).frame(width: 16)
                    Text(localizable: .cloudCardConnecting)
                } else {
                    Image(systemName: "checkmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(WB.success)
                        .frame(width: 16)
                    Text(localizable: .cloudCardConnected)
                }
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(WB.text)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(WB.remoteSoft))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(WB.remoteLine, lineWidth: 1))
    }
}

// MARK: - Questions

/// The Agent asks: pick an option or write something. A single question with one choice goes
/// out on the tap.
struct WorkbenchQuestionCard: View {
    let question: RemoteQuestion
    let onAnswer: ([RemoteQuestion.Answer]) -> Void

    @State private var selected: [String: Set<String>] = [:]
    @State private var custom: [String: String] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .foregroundStyle(WB.accentText)
                Text(localizable: .cloudQuestionTitle)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(WB.text)
            }
            ForEach(question.items) { item in
                itemView(item)
            }
            if needsSubmit {
                Button {
                    onAnswer(answers)
                } label: {
                    Text(localizable: .cloudQuestionSend).frame(maxWidth: .infinity)
                }
                .buttonStyle(WBPrimaryButtonStyle(height: 44, fontSize: 15))
                .disabled(!isComplete)
                .accessibilityIdentifier("cloud.question.send")
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(WB.surface))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(WB.accent, lineWidth: 1.5))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("cloud.question")
    }

    @ViewBuilder
    private func itemView(_ item: RemoteQuestion.Item) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let header = item.header, !header.isEmpty {
                WBCaption(text: header, size: 12)
            }
            Text(item.question)
                .font(.system(size: 14))
                .foregroundStyle(WB.text)
                .fixedSize(horizontal: false, vertical: true)
            if let detail = item.detail, !detail.isEmpty {
                Text(detail)
                    .font(.system(size: 12.5))
                    .foregroundStyle(WB.text3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(item.options, id: \.label) { option in
                optionButton(option, item: item)
            }
            TextField(String(localizable: item.options.isEmpty ? .cloudQuestionAnswerPlaceholder : .cloudQuestionOtherPlaceholder), text: Binding(
                get: { custom[item.id] ?? "" },
                set: { custom[item.id] = $0 }
            ), axis: .vertical)
            .font(.system(size: 14))
            .lineLimit(1...4)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .wbCard(radius: 10, stroke: WB.fieldBorder)
        }
    }

    private func optionButton(_ option: RemoteQuestion.Option, item: RemoteQuestion.Item) -> some View {
        let isOn = selected[item.id]?.contains(option.label) == true
        return Button {
            if item.multiSelect {
                var current: Set<String> = selected[item.id] ?? []
                if !current.insert(option.label).inserted { current.remove(option.label) }
                selected[item.id] = current
            } else {
                selected[item.id] = [option.label]
                custom[item.id] = ""
                if question.items.count == 1 { onAnswer(answers) }
            }
        } label: {
            HStack(spacing: 8) {
                if item.multiSelect {
                    Image(systemName: isOn ? "checkmark.square.fill" : "square")
                        .foregroundStyle(isOn ? WB.accent : WB.text3)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(option.label)
                        .font(.system(size: 14))
                        .foregroundStyle(WB.text)
                    if let description = option.description, !description.isEmpty {
                        Text(description)
                            .font(.system(size: 12))
                            .foregroundStyle(WB.text3)
                    }
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .wbCard(radius: 10, fill: isOn ? WB.accentSoft : WB.surface, stroke: isOn ? WB.accent : WB.fieldBorder)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("cloud.question.option.\(option.label)")
    }

    private var hasTyped: Bool { custom.values.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } }
    private var needsSubmit: Bool { question.items.count > 1 || question.items.contains(where: \.multiSelect) || question.items.contains(where: \.options.isEmpty) || hasTyped }

    private var isComplete: Bool {
        answers.allSatisfy { !$0.selected.isEmpty || $0.custom != nil }
    }

    private var answers: [RemoteQuestion.Answer] {
        question.items.map { item in
            let typed = (custom[item.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return RemoteQuestion.Answer(id: item.id, selected: Array(selected[item.id] ?? []).sorted(), custom: typed.isEmpty ? nil : typed)
        }
    }
}
#endif
