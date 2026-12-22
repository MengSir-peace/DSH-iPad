//
//  WorkbenchCloudSettings.swift
//  ExcalidrawZ
//
//  The cloud drive's cards: adding one (the person's own OSS and FC), a new folder, the model its
//  Agent uses, and its settings.
//

#if os(iOS)
import SwiftUI
import UIKit

/// Shows whichever card `CloudHub.prompt` asks for.
struct WorkbenchCloudPromptCard: View {
    let prompt: CloudPrompt

    var body: some View {
        switch prompt {
            case .settings(let driveID): WorkbenchCloudSettingsCard(driveID: driveID)
            case .newFolder(let driveID): WorkbenchNewCloudFolderCard(chosen: driveID)
            case .model(let then): WorkbenchCloudModelCard(then: then)
            case .addDrive: WorkbenchAddDriveCard()
        }
    }
}

/// The frame every one of these cards shares: a title, its content, buttons along the bottom.
struct CloudCardFrame<Content: View, Buttons: View>: View {
    let symbol: String
    let title: String
    @ViewBuilder var content: () -> Content
    @ViewBuilder var buttons: () -> Buttons

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 8) {
                        Image(systemName: symbol)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(WB.remote)
                        Text(title)
                            .font(.system(size: 17, weight: .bold))
                            .foregroundStyle(WB.text)
                    }
                    .padding(.trailing, 32)
                    content()
                }
                .padding(.horizontal, 22)
                .padding(.top, 22)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Rectangle().fill(WB.hairline).frame(height: 1)
            HStack(spacing: 8) { buttons() }
                .padding(.horizontal, 22)
                .padding(.vertical, 14)
        }
        .background(WB.surface)
    }
}

@MainActor
private func closeCard() {
    CloudHub.shared.prompt = nil
}

private func describe(_ error: Error) -> String {
    (error as? CloudError)?.message ?? RemoteSSHSession.describe(error)
}

/// A new folder in a drive. It starts empty; uploads, tasks and the Agent's work all happen in
/// the cloud. With several drives and none chosen yet, it asks which.
struct WorkbenchNewCloudFolderCard: View {
    let chosen: String?

    @ObservedObject private var settings = CloudSettings.shared
    @State private var driveID: String?
    @State private var name = ""
    @State private var isBusy = false
    @State private var errorText: String?
    @FocusState private var isFocused: Bool

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canCreate: Bool { !trimmed.isEmpty && !trimmed.contains("/") && !isBusy && target != nil }
    private var target: String? { driveID ?? chosen ?? settings.connectedDrives.first?.id }

    var body: some View {
        CloudCardFrame(symbol: "folder.badge.plus", title: String(localizable: .newFolderTitle)) {
            Text(localizable: .newFolderHint)
                .font(.system(size: 13))
                .foregroundStyle(WB.text2)
                .fixedSize(horizontal: false, vertical: true)
            if chosen == nil, settings.connectedDrives.count > 1 {
                VStack(alignment: .leading, spacing: 6) {
                    Text(localizable: .newFolderDrive)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(WB.text2)
                    WBSegmented(
                        items: settings.connectedDrives.map { WBSegmented<String>.Item(value: $0.id, title: $0.name) },
                        selection: Binding(get: { target ?? "" }, set: { driveID = $0 }),
                        fontSize: 13,
                        track: WB.trackSoft,
                        radius: 9
                    )
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(localizable: .newFolderName)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(WB.text2)
                TextField(String(localizable: .newFolderNamePlaceholder), text: $name)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .onSubmit { create() }
                    .focused($isFocused)
                    .font(.system(size: 16))
                    .padding(.horizontal, 12)
                    .frame(height: 44)
                    .wbCard(radius: 10, stroke: WB.fieldBorder)
                    .accessibilityIdentifier("cloud.newFolder.name")
            }
            if let errorText {
                Text(errorText)
                    .font(.system(size: 13))
                    .foregroundStyle(WB.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } buttons: {
            Button {
                closeCard()
            } label: {
                Text(localizable: .workbenchCancel).frame(maxWidth: .infinity)
            }
            .buttonStyle(WBOutlineButtonStyle(fontSize: 15))
            Button {
                create()
            } label: {
                Text(localizable: isBusy ? .newFolderCreating : .newFolderCreate).frame(maxWidth: .infinity)
            }
            .buttonStyle(WBPrimaryButtonStyle())
            .disabled(!canCreate)
            .accessibilityIdentifier("cloud.newFolder.create")
        }
        .fixedModalOutsideTapDisabled(isBusy)
        .onAppear { isFocused = true }
    }

    private func create() {
        guard canCreate, let target, let client = settings.client(for: target) else { return }
        isBusy = true
        errorText = nil
        Task {
            defer { isBusy = false }
            do {
                let workspace = try await client.createFolder(trimmed)
                await CloudHub.shared.refresh(target)
                // Made here: it shows, open, in its drive's section.
                settings.setShown(target, true)
                CloudHub.shared.setCollapsed(CloudHub.sectionKey(target), false)
                if !CloudHub.shared.isExpanded(workspace.id, trimmed) { CloudHub.shared.toggleExpanded(workspace.id, trimmed) }
                closeCard()
            } catch {
                errorText = describe(error)
            }
        }
    }
}

// MARK: - Model

/// The model the drive's Agent runs on, checked before it's kept.
struct WorkbenchCloudModelCard: View {
    let then: CloudResume?

    @State private var baseURL = ""
    @State private var modelID = ""
    @State private var key = ""
    @State private var keySet = false
    @State private var check: CloudModelCheck?
    @State private var isBusy = false
    @State private var errorText: String?

    /// Any connected drive: the model is the same for all of them (Settings › Model).
    private var client: CloudControlClient? { CloudSettings.shared.connectedDrives.lazy.compactMap { CloudSettings.shared.client(for: $0.id) }.first }
    private var passed: Bool { check.map { $0.model.ok && $0.cloud.ok && $0.version.ok } ?? false }
    private var canSave: Bool { !baseURL.isEmpty && !modelID.isEmpty && (!key.isEmpty || keySet) && !isBusy }

    var body: some View {
        CloudCardFrame(symbol: "key", title: String(localizable: .modelTitle)) {
            Text(localizable: .modelHint)
                .font(.system(size: 13))
                .foregroundStyle(WB.text2)
                .fixedSize(horizontal: false, vertical: true)
            field(String(localizable: .cloudModelBaseURL)) {
                TextField("https://…", text: $baseURL)
                    .keyboardType(.URL)
                    .accessibilityIdentifier("cloud.model.baseURL")
            }
            field(String(localizable: .cloudModelID)) {
                TextField(ModelSettings.defaultModel, text: $modelID)
                    .accessibilityIdentifier("cloud.model.id")
            }
            field(String(localizable: .cloudModelKey)) {
                SecureField(String(localizable: keySet ? .modelKeyKept : .modelKeyPlaceholder), text: $key)
                    .textContentType(.password)
                    .accessibilityIdentifier("cloud.model.key")
                    .releasesSecureInput()
            }
            if let check {
                VStack(alignment: .leading, spacing: 6) {
                    checkRow(String(localizable: .modelCheckModel), check.model)
                    checkRow(String(localizable: .modelCheckCloud), check.cloud)
                    checkRow(String(localizable: .modelCheckVersion), check.version)
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10).fill(WB.sunken))
                .accessibilityIdentifier("cloud.model.checks")
            }
            if let errorText {
                Text(errorText)
                    .font(.system(size: 13))
                    .foregroundStyle(WB.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } buttons: {
            Button {
                closeCard()
            } label: {
                Text(localizable: .workbenchCancel).frame(maxWidth: .infinity)
            }
            .buttonStyle(WBOutlineButtonStyle(fontSize: 15))
            Button {
                if passed { closeCard() } else { save() }
            } label: {
                Text(localizable: passed ? .cloudSettingsDone : (isBusy ? .modelVerifying : .modelSave)).frame(maxWidth: .infinity)
            }
            .buttonStyle(WBPrimaryButtonStyle())
            .disabled(!canSave && !passed)
            .accessibilityIdentifier("cloud.model.save")
        }
        .fixedModalOutsideTapDisabled(isBusy)
        .task {
            // Settings › Model is the one place these live; the cloud's copy fills what it doesn't have.
            let shared = ModelSettings.shared
            if baseURL.isEmpty { baseURL = shared.trimmedBaseURL }
            if modelID.isEmpty, !shared.trimmedModel.isEmpty { modelID = shared.trimmedModel }
            keySet = shared.hasAPIKey
            guard let settings = try? await client?.modelSettings() else { return }
            keySet = keySet || settings.keySet
            if baseURL.isEmpty { baseURL = settings.baseURL ?? "" }
            if modelID.isEmpty { modelID = settings.model ?? "" }
        }
    }

    private func field<Input: View>(_ label: String, @ViewBuilder input: () -> Input) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(WB.text2)
            input()
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .font(.system(size: 14, design: .monospaced))
                .padding(.horizontal, 12)
                .frame(height: 40)
                .wbCard(radius: 10, stroke: WB.fieldBorder)
        }
    }

    private func checkRow(_ title: String, _ item: CloudModelCheck.Item) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: item.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(item.ok ? WB.success : WB.danger)
            Text(item.reason.map { "\(title): \($0)" } ?? title)
                .font(.system(size: 13))
                .foregroundStyle(WB.text)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func save() {
        guard client != nil else { return }
        isBusy = true
        errorText = nil
        check = nil
        Task {
            defer { isBusy = false }
            do {
                // Saved in Settings › Model too, so Claude Code on a remote machine is offered the same.
                let result = try await ModelSettings.shared.save(baseURL: baseURL, model: modelID, key: key)
                key = ""
                keySet = true
                check = result
                // What was waiting for the model carries on by itself, once the ticks have shown.
                if passed, let then {
                    try await Task.sleep(nanoseconds: 800_000_000)
                    closeCard()
                    WorkbenchHandoffFlow.shared.resume(then)
                }
            } catch {
                errorText = describe(error)
            }
        }
    }
}

struct WorkbenchAddDriveCard: View {
    @ObservedObject private var settings = CloudSettings.shared
    @State private var name = ""
    @State private var region = "cn-beijing"
    @State private var bucket = ""
    @State private var prefix = "excalidrawz"
    @State private var accessKeyID = ""
    @State private var accessKeySecret = ""
    @State private var sandboxKey = ""
    @State private var roleArn = ""
    @State private var isBusy = false
    @State private var errorText: String?

    private var canConnect: Bool {
        !isBusy && [region, bucket, prefix, accessKeyID, accessKeySecret, sandboxKey].allSatisfy { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    var body: some View {
        CloudCardFrame(symbol: "externaldrive.badge.plus", title: String(localizable: .addDriveTitle)) {
            Text(localizable: .addDriveSoloHint)
                .font(.system(size: 13))
                .foregroundStyle(WB.text2)
                .fixedSize(horizontal: false, vertical: true)
            field(String(localizable: .addDriveName)) {
                TextField(String(localizable: .cloudDriveDefaultName), text: $name)
                    .accessibilityIdentifier("cloud.drive.name")
            }
            HStack(spacing: 10) {
                field(String(localizable: .soloRegion)) { plain("cn-beijing", $region, id: "cloud.solo.region") }
                field(String(localizable: .soloBucket)) { plain("my-bucket", $bucket, id: "cloud.solo.bucket") }
            }
            field(String(localizable: .soloPrefix)) { plain("excalidrawz", $prefix, id: "cloud.solo.prefix") }
            field(String(localizable: .soloAccessKeyID)) { plain("LTAI…", $accessKeyID, id: "cloud.solo.akid") }
            field(String(localizable: .soloAccessKeySecret)) {
                SecureField("", text: $accessKeySecret).accessibilityIdentifier("cloud.solo.aksecret").releasesSecureInput()
            }
            field(String(localizable: .soloSandboxKey)) {
                SecureField("", text: $sandboxKey).accessibilityIdentifier("cloud.solo.sandboxkey").releasesSecureInput()
            }
            field(String(localizable: .soloRoleArn)) { plain("acs:ram::…:role/…", $roleArn, id: "cloud.solo.role") }
            Text(localizable: .soloRoleHint)
                .font(.system(size: 12))
                .foregroundStyle(WB.text3)
                .fixedSize(horizontal: false, vertical: true)
            if let errorText {
                Text(errorText)
                    .font(.system(size: 13))
                    .foregroundStyle(WB.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } buttons: {
            Button {
                closeCard()
            } label: {
                Text(localizable: .workbenchCancel).frame(maxWidth: .infinity)
            }
            .buttonStyle(WBOutlineButtonStyle(fontSize: 15))
            Button {
                connect()
            } label: {
                Text(localizable: isBusy ? .addDriveConnecting : .addDriveConnect).frame(maxWidth: .infinity)
            }
            .buttonStyle(WBPrimaryButtonStyle())
            .disabled(!canConnect)
            .accessibilityIdentifier("cloud.drive.connect")
        }
        .fixedModalOutsideTapDisabled(isBusy)
    }

    private func plain(_ placeholder: String, _ text: Binding<String>, id: String) -> some View {
        TextField(placeholder, text: text)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .accessibilityIdentifier(id)
    }

    private func field<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(WB.text2)
            content()
                .font(.system(size: 14, design: .monospaced))
                .padding(.horizontal, 12)
                .frame(height: 40)
                .wbCard(radius: 10, stroke: WB.fieldBorder)
        }
    }

    private func connect() {
        isBusy = true
        errorText = nil
        Task {
            defer { isBusy = false }
            do {
                let key = try? RemoteSSHIdentity.openSSHPublicKey()
                let trim = { (text: String) in text.trimmingCharacters(in: .whitespacesAndNewlines) }
                let config = SoloDriveConfig(region: trim(region), bucket: trim(bucket), prefix: trim(prefix), roleArn: trim(roleArn).isEmpty ? nil : trim(roleArn))
                let secrets = SoloSecrets(accessKeyId: trim(accessKeyID), accessKeySecret: trim(accessKeySecret), sandboxKey: trim(sandboxKey))
                let drive = try await settings.addSoloDrive(name: name, config: config, secrets: secrets, deviceName: CloudSettings.deviceName, publicKey: key)
                await CloudHub.shared.refresh(drive.id)
                closeCard()
            } catch {
                errorText = describe(error)
            }
        }
    }
}

// MARK: - Settings

/// One drive's devices, folders and model. Disconnecting and removing it are on its card in 「主机」, as a host's are.
struct WorkbenchCloudSettingsCard: View {
    let driveID: String

    @ObservedObject private var hub = CloudHub.shared
    @ObservedObject private var settings = CloudSettings.shared
    @State private var devices: [CloudDevice] = []
    @State private var model: CloudModelSettings?
    @State private var errorText: String?
    @State private var removal: CloudDevice?
    @State private var dataRemoval: CloudFolder?

    private var client: CloudControlClient? { settings.client(for: driveID) }
    private var drive: CloudDrive? { settings.drive(id: driveID) }
    private var workspace: CloudWorkspace? { hub.workspace(ofDrive: driveID) }

    var body: some View {
        CloudCardFrame(symbol: "externaldrive.badge.icloud", title: drive?.name ?? String(localizable: .cloudSettingsTitle)) {
            section(String(localizable: .cloudSettingsDevices)) {
                ForEach(devices) { device in
                    settingRow(device.name, detail: deviceDetail(device)) {
                        if device.id != drive?.deviceID {
                            link(String(localizable: .cloudSettingsRemove)) { removal = device }
                                .accessibilityIdentifier("cloud.device.remove.\(device.name)")
                        }
                    }
                }
            }
            section(String(localizable: .cloudSettingsFolders)) {
                ForEach(workspace.map { hub.folders(in: $0) } ?? []) { folder in
                    settingRow(folder.name, detail: folderDetail(folder)) {
                        // Nothing may be writing: an Agent's turn can touch any folder of the drive.
                        link(String(localizable: .cloudSettingsDeleteFolder), color: WB.danger) { dataRemoval = folder }
                            .disabled(workspace?.hasRunningTurn == true)
                            .accessibilityIdentifier("cloud.folder.delete.\(folder.name)")
                    }
                }
                addRow(String(localizable: .cloudSettingsNewFolder), symbol: "folder.badge.plus") { hub.prompt = .newFolder(driveID: driveID) }
                    .accessibilityIdentifier("cloud.folder.new")
            }
            section(String(localizable: .cloudSettingsModel)) {
                settingRow(model?.model ?? "—", detail: String(localizable: model?.keySet == true ? .cloudSettingsKeySet : .cloudSettingsKeyMissing)) {
                    link(String(localizable: .cloudSettingsChange)) { hub.prompt = .model(then: nil) }
                }
            }
            if let errorText {
                Text(errorText)
                    .font(.system(size: 13))
                    .foregroundStyle(WB.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } buttons: {
            Button {
                closeCard()
            } label: {
                Text(localizable: .cloudSettingsDone).frame(maxWidth: .infinity)
            }
            .buttonStyle(WBPrimaryButtonStyle())
        }
        .task { await load() }
        .confirmationDialog(String(localizable: .cloudSettingsRemoveConfirm(removal?.name ?? "")), isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }), titleVisibility: .visible) {
            Button(String(localizable: .cloudSettingsRemove), role: .destructive) {
                if let removal { remove(removal) }
            }
        }
        .confirmationDialog(
            String(localizable: .driveDeleteFolderConfirm(dataRemoval?.name ?? "")),
            isPresented: Binding(get: { dataRemoval != nil }, set: { if !$0 { dataRemoval = nil } }),
            titleVisibility: .visible
        ) {
            Button(String(localizable: .cloudSettingsDeleteFolder), role: .destructive) {
                if let dataRemoval { deleteData(dataRemoval) }
            }
        } message: {
            Text(localizable: .driveDeleteFolderHint)
        }
    }

    private func deviceDetail(_ device: CloudDevice) -> String {
        if device.id == drive?.deviceID { return String(localizable: .cloudSettingsThisDevice) }
        return String(localizable: .cloudSettingsLastUsed(CloudTime.text(device.lastSeenAt)))
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            WBCaption(text: title, size: 12)
            VStack(spacing: 0) { content() }
                .wbCard(radius: 12, stroke: WB.hairline)
        }
    }

    private func settingRow<Trailing: View>(_ title: String, detail: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 14))
                    .foregroundStyle(WB.text)
                    .lineLimit(1)
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(WB.text3)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 4)
            trailing()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(minHeight: 52)
    }

    private func link(_ title: String, color: Color = WB.accentText, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(color)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// The last row of a section: what can be added to it.
    private func addRow(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .semibold))
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                Spacer(minLength: 0)
            }
            .foregroundStyle(WB.accentText)
            .padding(.horizontal, 12)
            .frame(minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func load() async {
        guard let client else { return }
        do {
            devices = try await client.devices()
            model = try await client.modelSettings()
        } catch {
            errorText = describe(error)
        }
    }

    private func remove(_ device: CloudDevice) {
        Task {
            do {
                try await client?.removeDevice(id: device.id)
            } catch {
                errorText = describe(error)
            }
            await load()
        }
    }

    /// "云盘": every folder lives in the drive.
    private func folderDetail(_ folder: CloudFolder) -> String {
        String(localizable: .driveFolderInDrive)
    }

    private func deleteData(_ folder: CloudFolder) {
        Task {
            do {
                try await client?.deleteFolder(folder.name)
            } catch {
                errorText = describe(error)
            }
            await hub.refresh(driveID)
        }
    }
}

extension CloudSettings {
    /// This device leaves a drive; what's in the bucket stays.
    func leave(_ driveID: String) async {
        if let deviceID = drive(id: driveID)?.deviceID { try? await client(for: driveID)?.removeDevice(id: deviceID) }
        remove(driveID)
    }
}
#endif
