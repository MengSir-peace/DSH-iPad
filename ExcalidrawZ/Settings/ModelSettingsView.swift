//
//  ModelSettingsView.swift
//  ExcalidrawZ
//
//  设置 › 模型:地址、模型 ID、Key。远程主机上的 dsh 用它启动;配对了电脑
//  的话,保存时一并交给云端并在那边验证。另外从这台设备直接发一次很小的请求验证。
//

import SwiftUI

struct ModelSettingsView: View {
    @ObservedObject private var settings = ModelSettings.shared
    @ObservedObject private var cloud = CloudSettings.shared

    @State private var baseURL = ""
    @State private var model = ""
    @State private var key = ""
    @State private var isBusy = false
    @State private var verdict: ModelSettings.Verdict?
    @State private var cloudCheck: CloudModelCheck?
    @State private var errorText: String?

    private var canSave: Bool {
        !isBusy && !baseURL.trimmingCharacters(in: .whitespaces).isEmpty
            && !model.trimmingCharacters(in: .whitespaces).isEmpty
            && (settings.hasAPIKey || !key.trimmingCharacters(in: .whitespaces).isEmpty)
    }

    var body: some View {
        SettingsFormContainer {
            Section {
                TextField(String(localizable: .modelSettingsBaseURL), text: $baseURL, prompt: Text(verbatim: "https://api.deepseek.com/anthropic"))
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField(String(localizable: .modelSettingsModel), text: $model, prompt: Text(verbatim: ModelSettings.defaultModel))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField(
                    String(localizable: .modelSettingsKey),
                    text: $key,
                    prompt: Text(localizable: settings.hasAPIKey ? .modelSettingsKeyKept : .modelSettingsKeyPlaceholder)
                )
                .textContentType(.password)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .releasesSecureInput()
                if settings.hasAPIKey {
                    HStack {
                        Label(String(localizable: .modelSettingsKeySaved), systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .font(.footnote)
                        Spacer()
                        Button(String(localizable: .modelSettingsKeyDelete), role: .destructive) {
                            key = ""
                            settings.removeAPIKey()
                        }
                        .font(.footnote)
                    }
                }
                Button {
                    save()
                } label: {
                    HStack(spacing: 8) {
                        if isBusy { ProgressView().controlSize(.small) }
                        Text(localizable: cloud.isConfigured ? .modelSettingsSaveAndSend : .modelSettingsSave)
                    }
                }
                .disabled(!canSave)
                results
            } header: {
                Text(localizable: .modelSettingsTitle)
            } footer: {
                Text(localizable: .modelSettingsFooter)
            }
        }
        .onAppear {
            baseURL = settings.baseURLString
            model = settings.model
        }
    }

    @ViewBuilder
    private var results: some View {
        if let verdict {
            resultRow(verdict == .ok, String(localizable: .modelSettingsCheckDevice), detail: detail(for: verdict))
        }
        if let cloudCheck {
            resultRow(cloudCheck.model.ok, String(localizable: .modelCheckModel), detail: cloudCheck.model.message)
            resultRow(cloudCheck.cloud.ok, String(localizable: .modelCheckCloud), detail: cloudCheck.cloud.message)
            resultRow(cloudCheck.version.ok, String(localizable: .modelCheckVersion), detail: cloudCheck.version.message)
        }
        if let errorText {
            Text(errorText).foregroundStyle(.red).font(.footnote)
        }
        if let error = settings.keychainError {
            Text(error).foregroundStyle(.red).font(.footnote)
        }
    }

    private func resultRow(_ ok: Bool, _ title: String, detail: String?) -> some View {
        Label {
            Text(detail.map { "\(title): \($0)" } ?? title)
                .font(.footnote)
        } icon: {
            Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(ok ? .green : .red)
        }
    }

    private func detail(for verdict: ModelSettings.Verdict) -> String? {
        switch verdict {
            case .ok: return nil
            case .keyRejected: return String(localizable: .modelSettingsKeyRejected)
            case .modelNotFound: return String(localizable: .modelSettingsModelNotFound)
            case .noBalance: return String(localizable: .modelSettingsNoBalance)
            case .unavailable(let status): return String(localizable: .modelSettingsUnavailable(String(status)))
            case .unreachable(let reason): return reason
        }
    }

    private func save() {
        isBusy = true
        verdict = nil
        cloudCheck = nil
        errorText = nil
        Task {
            defer { isBusy = false }
            do {
                cloudCheck = try await settings.save(baseURL: baseURL, model: model, key: key)
                key = ""
                baseURL = settings.baseURLString
                model = settings.model
            } catch {
                errorText = (error as? CloudError)?.message ?? error.localizedDescription
            }
            verdict = await settings.verify()
        }
    }
}
