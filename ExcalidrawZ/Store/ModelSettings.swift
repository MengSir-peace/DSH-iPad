//
//  ModelSettings.swift
//  ExcalidrawZ
//
//  设置 › 模型:Agent 用的模型地址、模型 ID 和 Key,只填一次。远程主机上的 dsh 用它启动,
//  云端(dsh)保存时一并交给控制面;都按 Anthropic 兼容接口调用,所以地址不带 /v1。
//  Key 只进钥匙串,沿用以前「AI」设置页存的那一项。
//

import Foundation
import Combine
import Security

@MainActor
final class ModelSettings: ObservableObject {
    static let shared = ModelSettings()

    private enum Keys {
        static let baseURL = "ModelSettings.baseURL"
        static let model = "ModelSettings.model"
        /// The old on-device Agent's settings, read once to fill these.
        static let legacyBaseURL = "DeepSeekGateway.baseURL"
        static let legacyModel = "DeepSeekGateway.model"
    }

    static let defaultModel = "deepseek-flash"

    @Published var baseURLString: String {
        didSet { defaults.set(baseURLString, forKey: Keys.baseURL) }
    }

    @Published var model: String {
        didSet { defaults.set(model, forKey: Keys.model) }
    }

    @Published private(set) var hasAPIKey: Bool
    @Published private(set) var keychainError: String?

    private let defaults = UserDefaults.standard

    private init() {
        let defaults = UserDefaults.standard
        self.baseURLString = defaults.string(forKey: Keys.baseURL)
            ?? defaults.string(forKey: Keys.legacyBaseURL).map(Self.anthropicBase) ?? ""
        self.model = defaults.string(forKey: Keys.model)
            ?? defaults.string(forKey: Keys.legacyModel) ?? Self.defaultModel
        self.hasAPIKey = Self.keychain.read() != nil
    }

    var trimmedBaseURL: String { Self.anthropicBase(baseURLString) }
    var trimmedModel: String { model.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// An address the cloud and Claude Code both take: HTTPS, no trailing "/" or "/v1"
    /// (both add the API path themselves).
    static func anthropicBase(_ raw: String) -> String {
        var endpoint = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while endpoint.hasSuffix("/") { endpoint.removeLast() }
        if endpoint.hasSuffix("/v1") { endpoint.removeLast(3) }
        while endpoint.hasSuffix("/") { endpoint.removeLast() }
        return endpoint
    }

    var isBaseURLValid: Bool {
        guard let url = URL(string: trimmedBaseURL), url.scheme == "https", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { return false }
        return true
    }

    // MARK: - API Key (Keychain)

    /// The item the old "AI" settings page wrote, so a saved key carries over.
    private static let keychain = KeychainPasswordStore(
        service: "com.meng.ExcalidrawZ.deepseek-gateway",
        account: "openai-compatible.apikey"
    )

    var apiKey: String? { Self.keychain.read() }

    /// An empty key is ignored; removing goes through `removeAPIKey()`.
    @discardableResult
    func setAPIKey(_ key: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let status = Self.keychain.save(trimmed)
        hasAPIKey = Self.keychain.read() != nil
        keychainError = status == errSecSuccess ? nil : String(localizable: .modelSettingsKeychainSaveFailed(String(status)))
        return status == errSecSuccess
    }

    func removeAPIKey() {
        let status = Self.keychain.delete()
        hasAPIKey = Self.keychain.read() != nil
        keychainError = status == errSecSuccess || status == errSecItemNotFound
            ? nil : String(localizable: .modelSettingsKeychainDeleteFailed(String(status)))
    }

    // MARK: - Saving

    /// Saves what was typed (an empty key keeps the saved one) and gives it to every connected
    /// drive's sandboxes as well, returning the drives' own check (a failing one first).
    func save(baseURL: String, model: String, key: String) async throws -> CloudModelCheck? {
        baseURLString = Self.anthropicBase(baseURL)
        self.model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !setAPIKey(key) {
            throw ModelSettingsError.keychain(keychainError ?? "")
        }
        let clients = CloudSettings.shared.connectedDrives.compactMap { CloudSettings.shared.client(for: $0.id) }
        guard !clients.isEmpty else { return nil }
        var checks: [CloudModelCheck] = []
        for client in clients {
            if let saved = apiKey {
                await client.setModel(baseURL: trimmedBaseURL, model: trimmedModel, key: saved)
            }
            checks.append(await client.verifyModel())
        }
        await CloudHub.shared.refreshModel(force: true)
        // One drive whose check failed is what to show.
        return checks.first { !($0.model.ok && $0.cloud.ok && $0.version.ok) } ?? checks.first
    }

    // MARK: - Checking

    enum Verdict: Equatable {
        case ok
        case keyRejected
        case modelNotFound
        case noBalance
        case unavailable(Int)
        case unreachable(String)
    }

    /// One tiny Messages request from this device, the same one the cloud and Claude Code make.
    func verify() async -> Verdict {
        guard isBaseURLValid, let key = apiKey,
              let url = URL(string: trimmedBaseURL + "/v1/messages") else { return .unreachable(String(localizable: .modelSettingsInvalidAddress)) }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        let body: [String: Any] = ["model": trimmedModel, "max_tokens": 1, "messages": [["role": "user", "content": "ping"]]]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            switch status {
                case 200..<300: return .ok
                case 401, 403: return .keyRejected
                case 404: return .modelNotFound
                case 402: return .noBalance
                default: return .unavailable(status)
            }
        } catch {
            return .unreachable(error.localizedDescription)
        }
    }
}

enum ModelSettingsError: LocalizedError {
    case keychain(String)

    var errorDescription: String? {
        switch self {
            case .keychain(let message): return message
        }
    }
}
