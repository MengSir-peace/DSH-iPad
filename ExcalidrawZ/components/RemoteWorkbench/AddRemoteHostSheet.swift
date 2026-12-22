//
//  AddRemoteHostSheet.swift
//  ExcalidrawZ
//
//  样式按原型的「添加主机」对话框:两列输入框、认证方式卡片、Agent 权限菜单,
//  第二步核对指纹并给出公钥和终端命令。
//  添加主机:填地址和账户 → 先只读取主机公钥(不发送任何凭据)→ 用户核对指纹 →
//  信任后保存并连接。可选:先用一次密码登录,把 iPad 的公钥装进 authorized_keys。
//

import SwiftUI
import UIKit

struct AddRemoteHostSheet: View {
    private enum Step {
        case form
        case probing
        case verify(address: String, key: String)
        case saving

        var isBusy: Bool {
            switch self {
                case .probing, .saving: return true
                case .form, .verify: return false
            }
        }
    }

    /// The inputs in the order they sit on screen: Return walks through them and "Next"
    /// checks them. The name is optional.
    private enum Field: Hashable, CaseIterable {
        case name, addresses, port, username, password
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.fixedModalClose) private var fixedModalClose
    @EnvironmentObject private var workbench: RemoteWorkbenchState

    @State private var step: Step = .form
    @State private var name = ""
    @State private var addresses = ""
    @State private var port = "22"
    @State private var username = ""
    @State private var authMethod: RemoteHost.AuthMethod = .key
    @State private var agentAccess: RemoteHost.AgentAccess = .full
    @State private var password = ""
    /// The password moves here while the fingerprint is checked. A secure field that
    /// leaves the screen with text in it makes iOS offer "Save Password?", which has no
    /// site to file an SSH password under; the app keeps it in its own keychain item.
    @State private var pendingPassword = ""
    /// On by default: one password login installs the key, so most users never touch authorized_keys.
    @State private var installsKeyWithPassword = true
    @State private var publicKey = ""
    @State private var copied = false
    @State private var errorText: String?
    /// Set once the host was saved, so "Trust" after a failed connect updates it instead of adding a copy.
    @State private var savedHostID: UUID?
    @FocusState private var focusedField: Field?
    /// Turned on by the first "Next" that found something missing; from then on every
    /// field that's still wrong shows red with a hint, and clears as it's filled.
    @State private var showsValidation = false
    /// The form has scrolled under the title, so the title gets a divider.
    @State private var isScrolledDown = false
    /// Pending scroll to the focused field; restarted on every size change so it runs
    /// once the keyboard (and its password bar) has settled.
    @State private var scrollTask: Task<Void, Never>?
    @State private var scrollAreaHeight: CGFloat = 0

    var body: some View {
        ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 0) {
                header
                // The 24pt side margin lives inside the scroll view, so its scroll bar runs
                // down the card's edge instead of across the fields.
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        switch step {
                            case .form, .probing:
                                formSections(proxy)
                            case .verify(let address, let key):
                                verifySections(address: address, key: key)
                            case .saving:
                                HStack(spacing: 12) {
                                    ProgressView()
                                    Text(localizable: .workbenchAddHostConnecting)
                                        .foregroundStyle(WB.text2)
                                }
                                .frame(maxWidth: .infinity, minHeight: 120)
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.top, 4)
                    .padding(.bottom, 20)
                    .onGeometryChange(for: Bool.self) { $0.frame(in: .scrollView).minY < -1 } action: { isScrolledDown = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                // Scrolling to look at the rest of the form keeps the keyboard and the cursor
                // where they are; the keyboard's own hide key, Return and "Next" put it away.
                .scrollDismissesKeyboard(.never)
                // Drawn over the scroll view rather than inserted above it: a divider that changes
                // the scroll view's height would trigger the keyboard scroll below and fight the
                // user's own scrolling.
                .overlay(alignment: .top) {
                    Divider().opacity(isScrolledDown ? 1 : 0)
                }
                // The keyboard shrinks the scroll area in several steps (keyboard, then the
                // password bar above it), so scroll once the height has stopped changing. Only
                // on shrinking: a keyboard going away needs no help.
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    let shrank = height < scrollAreaHeight - 0.5
                    scrollAreaHeight = height
                    if shrank { scheduleScrollToFocusedField(proxy) }
                }
                .onChange(of: focusedField) { _, _ in
                    scheduleScrollToFocusedField(proxy)
                }
                Divider()
                footer(proxy)
            }
        }
        .background(WB.surface)
        .presentationDetents([.large])
        .interactiveDismissDisabled(step.isBusy)
        .fixedModalOutsideTapDisabled(step.isBusy)
        .onAppear {
            do {
                publicKey = try RemoteSSHIdentity.openSSHPublicKey()
            } catch {
                errorText = error.localizedDescription
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(localizable: isVerifying ? .workbenchAddHostVerifyTitle : .workbenchAddHostTitle)
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(WB.text)
                // Room for the card's ✕ in the top-right corner.
                .padding(.trailing, 40)
            // Above the scroll view, so a failed probe or connect is visible without scrolling.
            if let errorText {
                Label {
                    Text(errorText)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .font(.system(size: 14))
                .foregroundStyle(WB.danger)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(WB.danger.opacity(0.08)))
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 24)
        .padding(.bottom, 12)
    }

    private func footer(_ proxy: ScrollViewProxy) -> some View {
        HStack(spacing: 8) {
            if isVerifying {
                Button(action: goBack) {
                    Label(String(localizable: .workbenchAddHostBack), systemImage: "chevron.left")
                }
                .buttonStyle(WBOutlineButtonStyle(fontSize: 15))
            }
            Spacer()
            Button(String(localizable: .workbenchCancel), action: close)
                .buttonStyle(WBOutlineButtonStyle(fontSize: 15))
            primaryButton(proxy)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .background(WB.surface)
    }

    private func scheduleScrollToFocusedField(_ proxy: ScrollViewProxy) {
        scrollTask?.cancel()
        scrollTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let focusedField else { return }
            withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(focusedField, anchor: .center) }
        }
    }

    private func close() {
        if let fixedModalClose { fixedModalClose() } else { dismiss() }
    }

    private var isVerifying: Bool {
        if case .verify = step { return true }
        return false
    }

    // MARK: - Form

    @ViewBuilder
    private func formSections(_ proxy: ScrollViewProxy) -> some View {
        // Not a lazy grid: a lazy one drops the focused field once it scrolls out of sight,
        // which takes the keyboard down with it. Top-aligned, so a hint under one field
        // doesn't push its neighbour down.
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                WBField(title: String(localizable: .workbenchAddHostName)) {
                    TextField(text: $name, prompt: Text(verbatim: "build-server")) { EmptyView() }
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focusedField, equals: .name)
                        .submitLabel(submitLabel(for: .name))
                        .onSubmit { submit(.name, proxy) }
                }
                .id(Field.name)
                .frame(maxWidth: .infinity, alignment: .leading)
                WBField(title: String(localizable: .workbenchAddHostAddresses), error: validationMessage(for: .addresses)) {
                    TextField(text: $addresses, prompt: Text(verbatim: "192.0.2.20, server.example.com")) { EmptyView() }
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .focused($focusedField, equals: .addresses)
                        .submitLabel(submitLabel(for: .addresses))
                        .onSubmit { submit(.addresses, proxy) }
                }
                .id(Field.addresses)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(alignment: .top, spacing: 12) {
                WBField(title: String(localizable: .workbenchAddHostPort), error: validationMessage(for: .port)) {
                    TextField(text: $port, prompt: Text(verbatim: "22")) { EmptyView() }
                        .keyboardType(.numberPad)
                        .focused($focusedField, equals: .port)
                        .submitLabel(submitLabel(for: .port))
                        .onSubmit { submit(.port, proxy) }
                }
                .id(Field.port)
                .frame(maxWidth: .infinity, alignment: .leading)
                WBField(title: String(localizable: .workbenchAddHostUsername), error: validationMessage(for: .username)) {
                    // No username/password content types: the app keeps SSH passwords in its own
                    // keychain item, and the system "Save Password?" prompt has no site to file them under.
                    TextField(text: $username, prompt: Text(localizable: .workbenchAddHostUsernamePrompt)) { EmptyView() }
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.asciiCapable)
                        .focused($focusedField, equals: .username)
                        .submitLabel(submitLabel(for: .username))
                        .onSubmit { submit(.username, proxy) }
                }
                .id(Field.username)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        Text(localizable: .workbenchAddHostAddressesFooter)
            .font(.system(size: 12.5))
            .foregroundStyle(WB.text3)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, -6)

        VStack(alignment: .leading, spacing: 8) {
            Text(localizable: .workbenchAddHostAuth)
                .font(.system(size: 13))
                .foregroundStyle(WB.text2)
            authOption(.key, title: String(localizable: .workbenchAddHostAuthKeyLong), detail: String(localizable: .workbenchAddHostKeyFooter))
            if authMethod == .key {
                Toggle(String(localizable: .workbenchAddHostInstallKey), isOn: $installsKeyWithPassword)
                    .font(.system(size: 14))
                    .foregroundStyle(WB.text)
                    .tint(WB.accent)
                    .padding(.horizontal, 4)
            }
            authOption(.password, title: String(localizable: .workbenchAddHostAuthPassword), detail: String(localizable: .workbenchAddHostPasswordFooter))
            if needsPassword {
                WBField(title: String(localizable: .workbenchAddHostPassword), error: validationMessage(for: .password)) {
                    SecureField(text: $password) { EmptyView() }
                        .focused($focusedField, equals: .password)
                        .releasesSecureInput()
                        .submitLabel(submitLabel(for: .password))
                        .onSubmit { submit(.password, proxy) }
                }
                .id(Field.password)
            }
        }

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                Text(localizable: .workbenchAgentAccess)
                    .font(.system(size: 13))
                    .foregroundStyle(WB.text2)
                Menu {
                    Picker(String(localizable: .workbenchAgentAccess), selection: $agentAccess) {
                        ForEach(RemoteHost.AgentAccess.allCases, id: \.self) { access in
                            Text(WorkbenchAgentAccessText.title(access)).tag(access)
                        }
                    }
                } label: {
                    HStack {
                        Text(WorkbenchAgentAccessText.title(agentAccess))
                            .foregroundStyle(WB.text)
                        Spacer()
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(WB.icon)
                    }
                    .font(.system(size: 15))
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
                    .wbCard(radius: 10, stroke: WB.fieldBorder)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Text(WorkbenchAgentAccessText.detail(agentAccess))
                .font(.system(size: 12.5))
                .foregroundStyle(WB.text3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// One of the two auth choices, drawn as a bordered radio card.
    private func authOption(_ method: RemoteHost.AuthMethod, title: String, detail: String) -> some View {
        let on = authMethod == method
        return Button {
            authMethod = method
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: on ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 18))
                    .foregroundStyle(on ? WB.accent : WB.dashed)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(WB.text)
                    Text(detail)
                        .font(.system(size: 13))
                        .foregroundStyle(WB.text3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .wbCard(radius: 10, stroke: on ? WB.accent : WB.border, lineWidth: 1.5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    // MARK: - Fingerprint

    @ViewBuilder
    private func verifySections(address: String, key: String) -> some View {
        Text(localizable: .workbenchAddHostVerifyIntro(displayName, address))
            .font(.system(size: 14))
            .foregroundStyle(WB.body)
            .fixedSize(horizontal: false, vertical: true)
        WBCodeBlock(text: verificationCommand(for: key))
        WBCodeBlock(
            text: "\(RemoteSSHIdentity.fingerprint(ofOpenSSHKey: key) ?? "?") (\(RemoteSSHIdentity.keyTypeLabel(ofOpenSSHKey: key)))",
            weight: .semibold
        )
        if authMethod == .key, !installsKeyWithPassword {
            Text(localizable: .workbenchAddHostPublicKeyHint)
                .font(.system(size: 14))
                .foregroundStyle(WB.body)
            HStack(spacing: 8) {
                WBCodeBlock(text: publicKey, size: 12.5, lineLimit: 1)
                Button {
                    UIPasteboard.general.string = publicKey
                    copied = true
                } label: {
                    Label(
                        copied ? String(localizable: .workbenchCopied) : String(localizable: .workbenchCopyPublicKey),
                        systemImage: copied ? "checkmark" : "doc.on.doc"
                    )
                    .lineLimit(1)
                }
                .buttonStyle(WBOutlineButtonStyle())
                .fixedSize()
                .disabled(publicKey.isEmpty)
            }
        }
        Text(localizable: .workbenchSSHCommandHint)
            .font(.system(size: 14))
            .foregroundStyle(WB.body)
        ForEach(previewHost.sshCommands, id: \.self) { command in
            WBCodeBlock(text: command)
        }
        Text(localizable: .workbenchAddHostVerifyFooter)
            .font(.system(size: 12.5))
            .foregroundStyle(WB.text3)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func verificationCommand(for key: String) -> String {
        let type = RemoteSSHIdentity.keyTypeLabel(ofOpenSSHKey: key).lowercased()
        return "ssh-keygen -lf /etc/ssh/ssh_host_\(type)_key.pub"
    }

    // MARK: - Actions

    @ViewBuilder
    private func primaryButton(_ proxy: ScrollViewProxy) -> some View {
        switch step {
            case .form:
                // Always tappable: with something missing it jumps to that field instead.
                Button(String(localizable: .workbenchNext)) { next(proxy) }
                .buttonStyle(WBPrimaryButtonStyle())
            case .probing, .saving:
                Button {} label: { ProgressView().tint(.white) }
                    .buttonStyle(WBPrimaryButtonStyle())
                    .disabled(true)
            case .verify(_, let key):
                Button(String(localizable: .workbenchAddHostTrust)) {
                    Task { await trustAndConnect(hostKey: key) }
                }
                .buttonStyle(WBPrimaryButtonStyle())
        }
    }

    /// The host as it will be saved, for showing its terminal commands.
    private var previewHost: RemoteHost {
        RemoteHost(
            name: displayName,
            username: effectiveUsername,
            port: portNumber ?? 22,
            addresses: RemoteHost.parseAddresses(addresses),
            authMethod: authMethod
        )
    }

    private var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? (RemoteHost.parseAddresses(addresses).first ?? "") : trimmed
    }

    /// The typed user name, or the one in a pasted "root@host" / "ssh -l root host".
    private var effectiveUsername: String {
        let typed = username.trimmingCharacters(in: .whitespaces)
        return typed.isEmpty ? (RemoteHost.parseUsername(addresses) ?? "") : typed
    }

    private var portNumber: Int? {
        guard let value = Int(port.trimmingCharacters(in: .whitespaces)), (1...65_535).contains(value) else { return nil }
        return value
    }

    private var needsPassword: Bool {
        authMethod == .password || installsKeyWithPassword
    }

    /// The fields on screen right now, in Return order: the password only when it's asked for.
    private var visibleFields: [Field] {
        Field.allCases.filter { $0 != .password || needsPassword }
    }

    private func submitLabel(for field: Field) -> SubmitLabel {
        field == visibleFields.last ? .go : .next
    }

    /// Return moves to the next field; on the last one it does what "Next" does.
    private func submit(_ field: Field, _ proxy: ScrollViewProxy) {
        let fields = visibleFields
        if let index = fields.firstIndex(of: field), index + 1 < fields.count {
            focusedField = fields[index + 1]
        } else {
            next(proxy)
        }
    }

    /// With something missing, jumps to the topmost such field instead of going on.
    private func next(_ proxy: ScrollViewProxy) {
        if let field = Field.allCases.first(where: { !isValid($0) }) {
            showsValidation = true
            focusedField = field
            scheduleScrollToFocusedField(proxy)
        } else {
            Task { await probe() }
        }
    }

    private func isValid(_ field: Field) -> Bool {
        switch field {
            case .name: return true
            case .addresses: return !RemoteHost.parseAddresses(addresses).isEmpty
            case .port: return portNumber != nil
            case .username: return !effectiveUsername.isEmpty
            case .password: return !needsPassword || !password.isEmpty
        }
    }

    private func validationMessage(for field: Field) -> String? {
        guard showsValidation, !isValid(field) else { return nil }
        switch field {
            case .name: return nil
            case .addresses: return String(localizable: .workbenchAddHostMissingAddress)
            case .port: return String(localizable: .workbenchAddHostInvalidPort)
            case .username: return String(localizable: .workbenchAddHostMissingUsername)
            case .password: return String(localizable: .workbenchAddHostMissingPassword)
        }
    }

    /// Back to the form with everything as it was typed, the password included.
    private func goBack() {
        errorText = nil
        copied = false
        password = pendingPassword
        pendingPassword = ""
        step = .form
    }

    @MainActor
    private func probe() async {
        focusedField = nil
        errorText = nil
        step = .probing
        do {
            let result = try await RemoteSSHSession.probeHostKey(
                addresses: RemoteHost.parseAddresses(addresses),
                port: portNumber ?? 22,
                username: effectiveUsername
            )
            pendingPassword = password
            password = ""
            step = .verify(address: result.address, key: result.key)
        } catch {
            errorText = RemoteSSHSession.describe(error)
            step = .form
        }
    }

    @MainActor
    private func trustAndConnect(hostKey: String) async {
        errorText = nil
        step = .saving
        let manager = RemoteConnectionManager.shared
        var host = RemoteHost(
            id: savedHostID ?? UUID(),
            name: displayName,
            username: effectiveUsername,
            port: portNumber ?? 22,
            addresses: RemoteHost.parseAddresses(addresses),
            authMethod: authMethod,
            pinnedHostKey: hostKey,
            agentAccess: agentAccess
        )

        if authMethod == .key, installsKeyWithPassword {
            // Log in once with the password, add the iPad's key, then forget the password.
            var temporary = host
            temporary.authMethod = .password
            RemoteHostStore.setPassword(pendingPassword, for: host.id)
            RemoteHostStore.shared.save(temporary)
            do {
                let session = try await manager.connectedSession(for: host.id)
                try await session.installAuthorizedKey(publicKey)
            } catch {
                await manager.disconnect(host.id)
                RemoteHostStore.shared.remove(id: host.id)
                if case RemoteSSHError.authenticationFailed = error {
                    // Often the server only takes keys. Fall back to adding the key by hand:
                    // the verify step now shows it, and "Trust" signs in with the key.
                    installsKeyWithPassword = false
                    errorText = String(localizable: .workbenchAddHostPasswordInstallRejected(RemoteSSHSession.describe(error)))
                } else {
                    errorText = RemoteSSHSession.describe(error)
                }
                step = .verify(address: host.primaryAddress, key: hostKey)
                return
            }
            await manager.disconnect(host.id)
            RemoteHostStore.setPassword(nil, for: host.id)
            host.authMethod = .key
        } else if authMethod == .password {
            RemoteHostStore.setPassword(pendingPassword, for: host.id)
        }

        RemoteHostStore.shared.save(host)
        savedHostID = host.id
        do {
            _ = try await manager.connectedSession(for: host.id)
            workbench.show(.remote(host.id))
            workbench.segment = .files
            close()
        } catch {
            // Saved anyway; the user can fix the server side and connect later.
            errorText = String(localizable: .workbenchAddHostSavedButFailed(RemoteSSHSession.describe(error)))
            step = .verify(address: host.primaryAddress, key: hostKey)
            workbench.show(.remote(host.id))
        }
    }
}
/// Labelled input in the prototype's style: caption above, 44pt bordered field.
struct WBField<Field: View>: View {
    let title: String
    /// Shown in red under the field, which also gets a red border.
    var error: String? = nil
    @ViewBuilder var field: () -> Field

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 13))
                .foregroundStyle(WB.text2)
            field()
                .font(.system(size: 15))
                .foregroundStyle(WB.text)
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .wbCard(radius: 10, stroke: error == nil ? WB.fieldBorder : WB.danger, lineWidth: error == nil ? 1 : 1.5)
            if let error {
                Text(error)
                    .font(.system(size: 12.5))
                    .foregroundStyle(WB.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Monospaced grey block for commands, fingerprints and keys.
struct WBCodeBlock: View {
    let text: String
    var size: CGFloat = 13
    var weight: Font.Weight = .regular
    var lineLimit: Int? = nil

    var body: some View {
        Text(verbatim: text)
            .font(.system(size: size, weight: weight, design: .monospaced))
            .foregroundStyle(WB.text)
            .lineLimit(lineLimit)
            .truncationMode(.middle)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 8).fill(WB.codeBlock))
    }
}
