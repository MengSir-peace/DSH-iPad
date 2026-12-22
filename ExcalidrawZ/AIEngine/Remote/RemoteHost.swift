//
//  RemoteHost.swift
//  ExcalidrawZ
//
//  用户添加的远程主机(SSH)。主机列表存成 JSON;密码放钥匙串,不进 JSON。
//  一台主机可以有多个地址(局域网、公网、Tailscale…),连接时按顺序尝试,
//  但不管走哪个地址都校验同一个主机公钥。
//

import Foundation
import Security

struct RemoteHost: Codable, Identifiable, Hashable, Sendable {
    enum AuthMethod: String, Codable, Sendable {
        /// The iPad's own Ed25519 key (see `RemoteSSHIdentity`).
        case key
        /// Password kept in the keychain.
        case password
    }

    /// What the assistant may do on this machine.
    enum AgentAccess: String, Codable, Sendable, CaseIterable {
        /// Read and write every directory and run commands without asking;
        /// only destructive commands (rm -rf, mkfs, shutdown…) still ask.
        case full
        /// Read and write every directory without asking; confirm each command.
        case confirmCommands
        /// Read files only: no writes, no commands.
        case readOnly
    }

    var id: UUID
    var name: String
    var username: String
    var port: Int
    /// Tried in order until one connects.
    var addresses: [String]
    var authMethod: AuthMethod
    /// Pinned host key in OpenSSH format ("ssh-ed25519 AAAA…"). nil until the
    /// user has checked the fingerprint once.
    var pinnedHostKey: String?
    var agentAccess: AgentAccess
    var createdAt: Date
    var lastConnectedAt: Date?

    init(
        id: UUID = UUID(),
        name: String,
        username: String,
        port: Int = 22,
        addresses: [String],
        authMethod: AuthMethod,
        pinnedHostKey: String? = nil,
        agentAccess: AgentAccess = .full,
        createdAt: Date = Date(),
        lastConnectedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.username = username
        self.port = port
        self.addresses = addresses
        self.authMethod = authMethod
        self.pinnedHostKey = pinnedHostKey
        self.agentAccess = agentAccess
        self.createdAt = createdAt
        self.lastConnectedAt = lastConnectedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, username, port, addresses, authMethod, pinnedHostKey, agentAccess, createdAt, lastConnectedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        username = try container.decode(String.self, forKey: .username)
        port = try container.decodeIfPresent(Int.self, forKey: .port) ?? 22
        addresses = try container.decode([String].self, forKey: .addresses)
        authMethod = try container.decode(AuthMethod.self, forKey: .authMethod)
        pinnedHostKey = try container.decodeIfPresent(String.self, forKey: .pinnedHostKey)
        agentAccess = try container.decodeIfPresent(AgentAccess.self, forKey: .agentAccess) ?? .full
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        lastConnectedAt = try container.decodeIfPresent(Date.self, forKey: .lastConnectedAt)
    }

    var primaryAddress: String { addresses.first ?? "" }

    var displayAddress: String {
        let endpoint = Self.endpoint(primaryAddress, defaultPort: port)
        let base = "\(username)@\(Self.bracketed(endpoint.host))"
        return endpoint.port == 22 ? base : "\(base):\(endpoint.port)"
    }

    /// Folder name under `/remote` for the agent's file system: lowercase
    /// letters, digits, `-`, `_` and `.` only.
    var mountName: String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-_.")
        let mapped = name.lowercased().map { allowed.contains($0) ? $0 : "-" }
        let trimmed = String(mapped).trimmingCharacters(in: CharacterSet(charactersIn: "-."))
        return trimmed.isEmpty ? "host-\(id.uuidString.prefix(8).lowercased())" : trimmed
    }

    /// The equivalent command for connecting from a terminal, one per address.
    var sshCommands: [String] {
        addresses.map { address in
            let endpoint = Self.endpoint(address, defaultPort: port)
            let target = "\(username)@\(Self.bracketed(endpoint.host))"
            return endpoint.port == 22 ? "ssh \(target)" : "ssh -p \(endpoint.port) \(target)"
        }
    }

    /// Splits user input ("192.0.2.20, host.example.com\n198.51.100.3") into addresses.
    /// Each address may carry its own port ("example.com:2222", "[fe80::1]:2222").
    /// Also takes what people paste from a terminal: "root@host", "ssh://root@host:2222",
    /// "ssh -p 2222 root@host" — the user name is dropped here (see `parseUsername`)
    /// and `-p` becomes the address's port.
    static func parseAddresses(_ text: String) -> [String] {
        parse(text).addresses
    }

    /// The user name in pasted text ("root@host", "ssh -l root host"), used when
    /// the user-name field is left empty.
    static func parseUsername(_ text: String) -> String? {
        parse(text).username
    }

    /// ssh options that take a value; the value is not an address.
    private static let sshOptionsWithValue: Set<String> = [
        "-b", "-c", "-D", "-E", "-e", "-F", "-I", "-i", "-J", "-L", "-l", "-m", "-O", "-o", "-p", "-Q", "-R", "-S", "-W", "-w",
    ]

    private static func parse(_ text: String) -> (addresses: [String], username: String?) {
        var targets: [(user: String?, host: String, port: Int?)] = []
        var commandPort: Int?
        var commandUser: String?
        var option: String?
        for token in tokens(text) {
            if let pending = option {
                option = nil
                if pending == "-p", let value = Int(token), (1...65_535).contains(value) { commandPort = value }
                if pending == "-l" { commandUser = token }
                continue
            }
            if sshOptionsWithValue.contains(token) { option = token; continue }
            if token.hasPrefix("-") || token.lowercased() == "ssh" { continue }
            if let target = parseTarget(token) { targets.append(target) }
        }
        var seen = Set<String>()
        var addresses: [String] = []
        for target in targets {
            let port = target.port ?? commandPort
            let address = port.map { "\(bracketed(target.host)):\($0)" } ?? target.host
            if seen.insert(address.lowercased()).inserted { addresses.append(address) }
        }
        return (addresses, commandUser ?? targets.lazy.compactMap { $0.user }.first)
    }

    /// Host and port to dial for one saved address. Addresses saved before ports
    /// could be written per address may still contain "user@"; that is ignored.
    static func endpoint(_ address: String, defaultPort: Int) -> (host: String, port: Int) {
        guard let target = parseTarget(address) else { return (address, defaultPort) }
        return (target.host, target.port ?? defaultPort)
    }

    private static func tokens(_ text: String) -> [String] {
        text
            .split(whereSeparator: { $0 == "," || $0 == "\n" || $0 == " " || $0 == "\t" || $0 == "，" || $0 == "、" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// "ssh://user@host:22/path" → (user, host, port). Bare IPv6 ("fe80::1") is a host, not host:port.
    private static func parseTarget(_ token: String) -> (user: String?, host: String, port: Int?)? {
        var rest = Substring(token)
        if let scheme = rest.range(of: "://") {
            rest = rest[scheme.upperBound...]
            if let slash = rest.firstIndex(of: "/") { rest = rest[..<slash] }
        }
        var user: String?
        if let at = rest.lastIndex(of: "@") {
            let name = rest[..<at]
            if !name.isEmpty { user = String(name) }
            rest = rest[rest.index(after: at)...]
        }
        var host = rest
        var port: Int?
        if host.hasPrefix("["), let close = host.firstIndex(of: "]") {
            let after = host[host.index(after: close)...]
            if after.hasPrefix(":"), let value = Int(after.dropFirst()) { port = value }
            host = host[host.index(after: host.startIndex)..<close]
        } else if host.filter({ $0 == ":" }).count == 1, let colon = host.firstIndex(of: ":") {
            let tail = host[host.index(after: colon)...]
            if tail.isEmpty || Int(tail) != nil {
                port = Int(tail)
                host = host[..<colon]
            }
        }
        if let value = port, !(1...65_535).contains(value) { port = nil }
        let trimmed = host.trimmingCharacters(in: CharacterSet(charactersIn: "/").union(.whitespaces))
        guard !trimmed.isEmpty else { return nil }
        return (user, trimmed, port)
    }

    private static func bracketed(_ host: String) -> String {
        host.contains(":") ? "[\(host)]" : host
    }
}

/// Saved hosts. Main-actor because the workbench UI observes it.
@MainActor
final class RemoteHostStore: ObservableObject {
    static let shared = RemoteHostStore()

    @Published private(set) var hosts: [RemoteHost] = []

    private let fileURL: URL

    private init() {
        let base = AppDirectories.applicationSupport
        let directory = base
            .appendingPathComponent("ExcalidrawZ", isDirectory: true)
            .appendingPathComponent("RemoteHosts", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        fileURL = directory.appendingPathComponent("hosts.json")
        load()
    }

    func host(id: UUID) -> RemoteHost? {
        hosts.first { $0.id == id }
    }

    /// Adds or replaces a host (matched by id).
    func save(_ host: RemoteHost) {
        if let index = hosts.firstIndex(where: { $0.id == host.id }) {
            hosts[index] = host
        } else {
            hosts.append(host)
        }
        persist()
    }

    func setAgentAccess(_ access: RemoteHost.AgentAccess, for id: UUID) {
        guard let index = hosts.firstIndex(where: { $0.id == id }) else { return }
        hosts[index].agentAccess = access
        persist()
    }

    func remove(id: UUID) {
        hosts.removeAll { $0.id == id }
        _ = Self.passwordStore(for: id).delete()
        persist()
    }

    func markConnected(id: UUID) {
        guard let index = hosts.firstIndex(where: { $0.id == id }) else { return }
        hosts[index].lastConnectedAt = Date()
        persist()
    }

    // MARK: - Passwords

    nonisolated static func passwordStore(for hostID: UUID) -> KeychainPasswordStore {
        KeychainPasswordStore(service: "com.meng.ExcalidrawZ.remote-host", account: hostID.uuidString)
    }

    nonisolated static func password(for hostID: UUID) -> String? {
        passwordStore(for: hostID).read()
    }

    @discardableResult
    nonisolated static func setPassword(_ password: String?, for hostID: UUID) -> OSStatus {
        let store = passwordStore(for: hostID)
        guard let password, !password.isEmpty else { return store.delete() }
        return store.save(password)
    }

    // MARK: - Storage

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        hosts = (try? decoder.decode([RemoteHost].self, from: data)) ?? []
    }

    /// Folder names under `/remote`, unique even when two hosts share a name. Paths the
    /// workbench passes around (open from a tool row, "发给 Agent") look like
    /// `/remote/<name>/<absolute path>`; only hosts whose key was checked have one.
    func mountNames() -> [UUID: String] {
        var used: Set<String> = []
        var names: [UUID: String] = [:]
        for host in hosts where host.pinnedHostKey != nil {
            var name = host.mountName
            var suffix = 2
            while used.contains(name) {
                name = "\(host.mountName)-\(suffix)"
                suffix += 1
            }
            used.insert(name)
            names[host.id] = name
        }
        return names
    }

    private func persist() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(hosts) else { return }
        try? data.write(to: fileURL, options: [.atomic])
    }
}
