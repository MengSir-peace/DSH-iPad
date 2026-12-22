//
//  CloudControl.swift
//  ExcalidrawZ
//
//  The cloud drive as the App sees it: its tasks, where its Agent's sandbox is, and its files.
//  The drive lives in the person's own OSS bucket and its Agent in an FC sandbox this device
//  starts itself (Solo/SoloCloud.swift); nothing runs in between.
//

#if os(iOS)
import Foundation
import Security
import UIKit

struct CloudLease: Codable, Equatable, Sendable {
    var holder: String?
    var epoch: Int
    var expiresAt: Double
    var live: Bool?
    /// No sandbox runs: the next turn starts one.
    var parked: Bool?

    func isLive(now: Date = Date()) -> Bool {
        holder != nil && (live ?? (expiresAt > now.timeIntervalSince1970 * 1000))
    }
}

struct CloudSandbox: Codable, Equatable, Sendable {
    var status: String
    var sshPort: Int?
    var webPort: Int?
    var webToken: String?
    var sshUser: String?
    var hostKey: String?
    /// "wss" for a cloud sandbox: SSH goes over a WebSocket through the provider's gateway.
    var transport: String?
    var host: String?
    var trafficToken: String?
    /// Why it's resting: "idle", or "lost" for one that went away by itself.
    var reason: String?

    var isReady: Bool { status == "ready" }
    /// Gone, or about to be. The next turn starts a new one.
    var isResting: Bool { status == "parked" || status == "parking" }
}

struct CloudSessionInfo: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var title: String?
    var summary: String?
    var updatedAt: Double?
    var lastSeq: Int?
    var location: String?
    var rev: Int?
}

/// What the sandbox last reported about its turns.
struct CloudActivity: Codable, Equatable, Sendable {
    var side: String?
    var at: Double?
    var running: [String]?
    var pending: [String: [String]]?
}

/// Something a person must hear about: both versions kept, a paused delete, a failed sync.
struct CloudNotice: Codable, Equatable, Identifiable, Sendable {
    struct Resolved: Codable, Equatable, Sendable {
        var action: String?
        var at: Double?
    }

    var id: String
    var kind: String
    var side: String?
    var at: Double?
    var resolved: Resolved?
    var path: String?
    var copy: String?
    var count: Int?
    var total: Int?
    var message: String?

    var isMassDelete: Bool { kind == "mass-delete" }
}

struct CloudWorkspace: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var path: String
    var title: String?
    var rev: Int
    var revAt: Double?
    var lease: CloudLease
    var sessions: [String: CloudSessionInfo]
    var sandbox: CloudSandbox?
    var activity: CloudActivity?
    var notices: [CloudNotice]?
    /// "drive" for the drive: one workspace whose top-level directories are its folders.
    var kind: String?
    /// The folders made in the drive, including empty ones.
    var folders: [String]?

    var isDrive: Bool { kind == "drive" }

    var name: String {
        if let title, !title.isEmpty { return title }
        return (path as NSString).lastPathComponent
    }
    var isInCloud: Bool { lease.holder == "cloud" }
    /// No sandbox running: reading needs none, the next turn starts one.
    var isResting: Bool { isInCloud && (sandbox == nil || sandbox?.isResting == true) }
    var sortedSessions: [CloudSessionInfo] {
        sessions.values.sorted { ($0.updatedAt ?? 0) > ($1.updatedAt ?? 0) }
    }
    var openNotices: [CloudNotice] { (notices ?? []).filter { $0.resolved == nil } }
    func isRunning(_ sessionID: String) -> Bool { activity?.running?.contains(sessionID) == true }
    /// Any task's turn: the Agent works on the drive as a whole.
    var hasRunningTurn: Bool { activity?.running?.isEmpty == false }
    func needsYou(_ sessionID: String) -> Bool { activity?.pending?[sessionID]?.isEmpty == false }
    func otherTasks(than sessionID: String) -> Int { sessions.keys.filter { $0 != sessionID }.count }
}

/// A revision's file table.
struct CloudRevision: Decodable, Sendable {
    struct Entry: Decodable, Sendable {
        var type: String?
        var sha: String?
        var size: Int64?
        var target: String?
    }

    var rev: Int
    var createdAt: Double?
    var files: [String: Entry]
}

/// A device whose key lets it into the drive's sandboxes.
struct CloudDevice: Decodable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    var kind: String?
    var pairedAt: Double?
    var lastSeenAt: Double?
}

/// How much a drive keeps in object storage. There is no limit; this is what is paid for.
struct CloudUsage: Decodable, Equatable, Sendable {
    var usedBytes: Int64

    /// "已用 3.2 GB".
    var text: String { String(localizable: .driveUsageUsed(ByteCountFormatter.string(fromByteCount: usedBytes, countStyle: .file))) }
}

struct CloudModelSettings: Decodable, Equatable, Sendable {
    var keySet: Bool
    var baseURL: String?
    var model: String?
}

/// The checks after saving the model.
struct CloudModelCheck: Decodable, Equatable, Sendable {
    struct Item: Decodable, Equatable, Sendable {
        var ok: Bool
        var message: String?
        var code: String?
        var status: Int?

        /// Why it failed, in words; nil when it passed or the reason has no words of its own.
        var reason: String? {
            if let message { return message }
            guard !ok else { return nil }
            switch code {
                case "model/key-rejected": return String(localizable: .modelSettingsKeyRejected)
                case "model/not-found": return String(localizable: .modelSettingsModelNotFound)
                case "model/no-balance": return String(localizable: .modelSettingsNoBalance)
                case "model/unreachable": return String(localizable: .modelSettingsUnreachable)
                case "model/unavailable": return status.map { String(localizable: .modelSettingsUnavailable(String($0))) }
                default: return nil
            }
        }
    }

    var model: Item
    var cloud: Item
    var version: Item
}

/// Times as the interface shows them: the time today, with the date otherwise. Never a revision number.
enum CloudTime {
    static func text(_ milliseconds: Double?) -> String {
        guard let milliseconds, milliseconds > 0 else { return "—" }
        let date = Date(timeIntervalSince1970: milliseconds / 1000)
        return Calendar.current.isDateInToday(date)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(date: .abbreviated, time: .shortened)
    }
}

enum CloudError: Error, Equatable {
    case notConfigured
    /// Refused, with a stable code.
    case refused(code: String)
    case http(Int)
    case sandboxTimedOut
    /// The sandbox reported it could not start.
    case sandboxFailed
    /// dsh answered with an error.
    case remote(String)
    case notConnected

    var isModelMissing: Bool { self == .refused(code: "model/not-configured") }

    var message: String {
        switch self {
            case .notConfigured: return String(localizable: .cloudErrorNotConfigured)
            case .refused("lock/held"): return String(localizable: .cloudErrorLockHeld)
            case .refused("folder/bad-name"): return String(localizable: .cloudErrorBadTitle)
            case .refused("folder/exists"): return String(localizable: .cloudErrorFolderExists)
            case .refused("folder/busy"): return String(localizable: .cloudErrorFolderBusy)
            case .refused(let code): return String(localizable: .cloudErrorRefused(code))
            case .http(let status): return String(localizable: .cloudErrorRefused(String(status)))
            case .sandboxTimedOut: return String(localizable: .cloudErrorSandboxTimeout)
            case .sandboxFailed: return String(localizable: .cloudErrorSandboxFailed)
            case .remote(let text): return text
            case .notConnected: return String(localizable: .cloudErrorNotConnected)
        }
    }
}

/// One cloud drive: the person's own bucket and sandbox key. The secrets are in the Keychain.
struct CloudDrive: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    /// This device's entry in the drive's device list.
    var deviceID: String?
    var solo: SoloDriveConfig?
    /// What the drive's Agent may do, as on a host. Drives added before there was a choice: nil.
    var agentAccess: RemoteHost.AgentAccess?

    /// Drives from before the choice keep what they always had: full access.
    var access: RemoteHost.AgentAccess { agentAccess ?? .full }

    /// The drive's one workspace, the same on every device of the drive.
    var workspaceID: String? {
        solo.map { SoloCloud.workspaceID(bucket: $0.bucket, prefix: SoloLayout(prefix: $0.prefix).prefix) }
    }

    /// "OSS · cn-beijing · my-bucket/excalidrawz", where the drive keeps its files.
    var address: String {
        guard let solo else { return "" }
        let prefix = SoloLayout(prefix: solo.prefix).prefix
        return "OSS · \(solo.region) · \(solo.bucket)" + (prefix.isEmpty ? "" : "/" + prefix)
    }

    /// "oss://my-bucket/excalidrawz/", to paste into another tool.
    var ossURL: String {
        guard let solo else { return "" }
        let prefix = SoloLayout(prefix: solo.prefix).prefix
        return "oss://\(solo.bucket)/" + (prefix.isEmpty ? "" : prefix + "/")
    }
}

/// The cloud drives this device has, which of them "文件" shows, and which are disconnected. A
/// drive's secrets (OSS key, sandbox key, model key) never leave the Keychain except in requests to
/// that bucket, that sandbox service and that model, and into the sandboxes this device starts.
@MainActor
final class CloudSettings: ObservableObject {
    static let shared = CloudSettings()

    private static let drivesKey = "RemoteWorkbench.cloudDrives"
    /// Before several drives could be shown at once, the one looked at was kept here.
    private static let activeKey = "RemoteWorkbench.cloudActiveDrive"
    private static let shownKey = "RemoteWorkbench.cloudShownDrives"
    private static let disconnectedKey = "RemoteWorkbench.cloudDisconnectedDrives"
    private static let service = "com.meng.ExcalidrawZ.cloud-control"

    @Published private(set) var drives: [CloudDrive] {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(drives), forKey: Self.drivesKey) }
    }
    /// The drives with a section in "文件".
    @Published private(set) var shownDriveIDs: Set<String> {
        didSet { UserDefaults.standard.set(shownDriveIDs.sorted(), forKey: Self.shownKey) }
    }
    /// Disconnected here: nothing watches them until they're connected again. Their keys stay.
    @Published private(set) var disconnectedDriveIDs: Set<String> {
        didSet { UserDefaults.standard.set(disconnectedDriveIDs.sorted(), forKey: Self.disconnectedKey) }
    }

    private init() {
        let defaults = UserDefaults.standard
        let stored = defaults.data(forKey: Self.drivesKey).flatMap { try? JSONDecoder().decode([CloudDrive].self, from: $0) } ?? []
        // Drives joined through a control plane, which the App no longer has: their tokens go.
        for drive in stored where drive.solo == nil {
            _ = KeychainPasswordStore(service: Self.service, account: "token-\(drive.id)").delete()
        }
        let drives = stored.filter { $0.solo != nil }
        let ids = Set(drives.map(\.id))
        var shown: Set<String>
        if let raw = defaults.stringArray(forKey: Self.shownKey) {
            shown = Set(raw).intersection(ids)
        } else {
            // Upgrading: the drive that was looked at stays shown.
            let active = defaults.string(forKey: Self.activeKey).flatMap { ids.contains($0) ? $0 : nil } ?? drives.first?.id
            shown = Set([active].compactMap { $0 })
        }
        self.drives = drives
        self.shownDriveIDs = shown
        self.disconnectedDriveIDs = Set(defaults.stringArray(forKey: Self.disconnectedKey) ?? []).intersection(ids)
        defaults.set(try? JSONEncoder().encode(drives), forKey: Self.drivesKey)
        defaults.set(shown.sorted(), forKey: Self.shownKey)
        defaults.removeObject(forKey: Self.activeKey)
        defaults.removeObject(forKey: "RemoteWorkbench.cloudControlURL")
        defaults.removeObject(forKey: "RemoteWorkbench.cloudDeviceID")
    }

    private static func soloStore(_ driveID: String) -> KeychainPasswordStore {
        KeychainPasswordStore(service: service, account: "solo-\(driveID)")
    }

    /// One per drive, for as long as the App runs: it remembers what it saw in the bucket.
    private var soloClouds: [String: SoloCloud] = [:]

    private func soloCloud(_ drive: CloudDrive) -> SoloCloud? {
        if let found = soloClouds[drive.id] { return found }
        guard let config = drive.solo, let text = Self.soloStore(drive.id).read(),
              let secrets = try? JSONDecoder().decode(SoloSecrets.self, from: Data(text.utf8)) else { return nil }
        let store = Self.soloStore(drive.id)
        let cloud = SoloCloud(config: config, secrets: secrets, deviceID: drive.deviceID ?? drive.id) { secrets in
            if let data = try? JSONEncoder().encode(secrets) { _ = store.save(String(decoding: data, as: UTF8.self)) }
        }
        soloClouds[drive.id] = cloud
        return cloud
    }

    // MARK: Finding a drive

    func drive(id: String) -> CloudDrive? { drives.first { $0.id == id } }

    /// The drive a workspace (and so a task, a file, a sandbox) belongs to.
    func drive(forWorkspace workspaceID: String) -> CloudDrive? {
        drives.first { $0.workspaceID == workspaceID }
    }

    func solo(for driveID: String) -> SoloCloud? { drive(id: driveID).flatMap { soloCloud($0) } }
    func client(for driveID: String) -> CloudControlClient? { solo(for: driveID).map(CloudControlClient.init(solo:)) }

    func solo(forWorkspace workspaceID: String) -> SoloCloud? { drive(forWorkspace: workspaceID).flatMap { soloCloud($0) } }
    func client(forWorkspace workspaceID: String) -> CloudControlClient? { solo(forWorkspace: workspaceID).map(CloudControlClient.init(solo:)) }

    /// What this device is called on a drive. On the Mac the device name API answers "iPad", so the
    /// machine's own name is used.
    nonisolated static var deviceName: String {
        #if targetEnvironment(macCatalyst)
        let host = ProcessInfo.processInfo.hostName
        return host.hasSuffix(".local") ? String(host.dropLast(6)) : host
        #else
        return UIDevice.current.name
        #endif
    }

    // MARK: Shown and connected

    /// The drives "文件" shows, in the order they were added.
    var shownDrives: [CloudDrive] { drives.filter { shownDriveIDs.contains($0.id) } }

    func isShown(_ driveID: String) -> Bool { shownDriveIDs.contains(driveID) }

    func setShown(_ driveID: String, _ isShown: Bool) {
        guard drive(id: driveID) != nil else { return }
        if isShown { shownDriveIDs.insert(driveID) } else { shownDriveIDs.remove(driveID) }
    }

    /// Watched and usable: not disconnected here.
    func isConnected(_ driveID: String) -> Bool { !disconnectedDriveIDs.contains(driveID) }

    var connectedDrives: [CloudDrive] { drives.filter { isConnected($0.id) } }

    /// Every connected drive's sandbox service, for what concerns them all (going to the background).
    var connectedSolos: [SoloCloud] { connectedDrives.compactMap { soloCloud($0) } }

    /// Some drive is connected: there is somewhere in the cloud to start a task.
    var isConfigured: Bool { connectedDrives.contains { soloCloud($0) != nil } }

    func connect(_ driveID: String) { disconnectedDriveIDs.remove(driveID) }
    func disconnect(_ driveID: String) {
        guard drive(id: driveID) != nil else { return }
        disconnectedDriveIDs.insert(driveID)
    }

    func setAgentAccess(_ access: RemoteHost.AgentAccess, for driveID: String) {
        guard let index = drives.firstIndex(where: { $0.id == driveID }) else { return }
        drives[index].agentAccess = access
    }

    func rename(_ driveID: String, to name: String) {
        guard let index = drives.firstIndex(where: { $0.id == driveID }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { drives[index].name = trimmed }
    }

    /// Adds a drive kept in the person's own bucket, its Agent in sandboxes this device starts with
    /// their sandbox key. Checks both answer, puts this device's key in the drive, and shows it.
    /// The model set in Settings › Model comes along when there is one.
    func addSoloDrive(name: String, config: SoloDriveConfig, secrets: SoloSecrets, deviceName: String, publicKey: String?) async throws -> CloudDrive {
        var secrets = secrets
        let model = ModelSettings.shared
        if secrets.modelKey == nil, let key = model.apiKey, !key.isEmpty, !model.trimmedModel.isEmpty {
            secrets.modelBaseURL = model.trimmedBaseURL
            secrets.modelID = model.trimmedModel
            secrets.modelKey = key
        }
        let deviceID = UUID().uuidString
        let probe = SoloCloud(config: config, secrets: secrets, deviceID: deviceID) { _ in }
        try await probe.check()
        _ = try await probe.registerDevice(name: deviceName, kind: "device", publicKey: publicKey)
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var drive = drives.first { $0.solo?.bucket == config.bucket && $0.solo?.prefix == config.prefix }
            ?? CloudDrive(id: UUID().uuidString, name: "", deviceID: nil)
        drive.name = trimmedName.isEmpty ? (drive.name.isEmpty ? String(localizable: .cloudDriveDefaultName) : drive.name) : trimmedName
        drive.deviceID = deviceID
        drive.solo = config
        guard let data = try? JSONEncoder().encode(secrets), Self.soloStore(drive.id).save(String(decoding: data, as: UTF8.self)) == errSecSuccess else {
            throw CloudError.refused(code: "keychain")
        }
        soloClouds[drive.id] = nil
        if let index = drives.firstIndex(where: { $0.id == drive.id }) { drives[index] = drive } else { drives.append(drive) }
        disconnectedDriveIDs.remove(drive.id)
        shownDriveIDs.insert(drive.id)
        return drive
    }

    /// Leaves a drive here: its secrets go; what's in the bucket stays.
    func remove(_ driveID: String) {
        _ = Self.soloStore(driveID).delete()
        soloClouds[driveID] = nil
        drives.removeAll { $0.id == driveID }
        shownDriveIDs.remove(driveID)
        disconnectedDriveIDs.remove(driveID)
    }
}

#if DEBUG
extension CloudSettings {
    /// UI tests configure the model settings through launch environment.
    static func applyUITestEnvironment() {
        let env = ProcessInfo.processInfo.environment
        if let key = env["AI_UI_KEY"], let base = env["AI_UI_BASE_URL"], let model = env["AI_UI_MODEL"] {
            let settings = ModelSettings.shared
            settings.baseURLString = base
            settings.model = model
            _ = settings.setAPIKey(key)
        }
    }
}
#endif

/// One drive, as the interface calls it. Everything is answered from its bucket and its sandbox
/// service (SoloCloud).
struct CloudControlClient: Sendable {
    let solo: SoloCloud

    func workspaces() async throws -> [CloudWorkspace] { [try await solo.drive()] }
    func workspace(_ id: String) async throws -> CloudWorkspace { try await solo.drive() }
    func drive() async throws -> CloudWorkspace { try await solo.drive() }

    /// The Agent is wanted: a sandbox starts unless one is ready or starting.
    func wake() async throws { try await solo.wake() }

    /// An empty folder in the drive.
    func createFolder(_ name: String) async throws -> CloudWorkspace { try await solo.createFolder(name) }
    func renameFolder(_ name: String, to newName: String) async throws { try await solo.renameFolder(name, to: newName) }
    func deleteFolder(_ name: String) async throws { try await solo.deleteFolder(name) }

    /// This device's key lets it into the drive's sandboxes. The same key again changes nothing.
    func registerDevice(name: String, publicKey: String?) async throws -> String {
        try await solo.registerDevice(name: name, kind: "device", publicKey: publicKey)
    }

    func setModel(baseURL: String, model: String, key: String) async { await solo.setModel(baseURL: baseURL, model: model, key: key) }
    func modelSettings() async -> CloudModelSettings { await solo.modelSettings() }
    func verifyModel() async -> CloudModelCheck { await solo.verifyModel() }

    // MARK: Reading without starting anything

    func revision(workspaceID: String) async throws -> CloudRevision { try await solo.revision() }
    func blob(sha: String) async throws -> Data { try await solo.blob(sha: sha) }

    /// The latest revision's file table exactly as stored, every field kept: a person's edit sends
    /// it back with only their change.
    func rawFiles(workspaceID: String) async throws -> (rev: Int, files: [String: Any]) { try await solo.rawFiles() }

    /// A person's change as the next revision. The sessions stay as they are.
    func contribute(workspaceID: String, parentRev: Int, files: [String: Any]) async throws {
        try await solo.contribute(parentRev: parentRev, files: files)
    }

    /// The table as the sync core writes it: paths in order, each entry's fields in the core's order.
    /// The same entry in another order would look like a change to the sandbox, even a conflict.
    nonisolated static func tableJSON(_ files: [String: Any]) throws -> String {
        let order = ["type", "sha", "size", "exec", "target"]
        func json(_ value: Any) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes]), as: UTF8.self)
        }
        var entries: [String] = []
        for path in files.keys.sorted(by: { $0.utf16.lexicographicallyPrecedes($1.utf16) }) {
            guard let entry = files[path] as? [String: Any] else { continue }
            let keys = order.filter { entry[$0] != nil } + entry.keys.filter { !order.contains($0) }.sorted()
            let fields = try keys.map { key in "\(try json(key)):\(try json(entry[key]!))" }
            entries.append("\(try json(path)):{\(fields.joined(separator: ","))}")
        }
        return "{" + entries.joined(separator: ",") + "}"
    }

    /// Puts a file's bytes in the bucket under their hash, unless they're there already.
    func upload(sha: String, file: URL) async throws { try await solo.upload(sha: sha, file: file) }

    /// A session's events from the latest revision, after `seq`. Events stay as parsed JSON:
    /// they go through the same mapping as the live stream.
    func sessionLog(workspaceID: String, sessionID: String, after seq: Int) async throws -> [[String: Any]] {
        try await sessionLogWithEnd(workspaceID: workspaceID, sessionID: sessionID, after: seq).events
    }

    /// The same, with where the log ends now: a transcript past that end was split off as a branch.
    func sessionLogWithEnd(workspaceID: String, sessionID: String, after seq: Int) async throws -> (events: [[String: Any]], lastSeq: Int?) {
        try await solo.sessionLog(sessionID: sessionID, after: seq)
    }

    /// Waits until something changes in the bucket after `seq`, and returns the newest number.
    func waitForEvents(after seq: Int, waitMs: Int) async throws -> Int { try await solo.waitForEvents(after: seq, waitMs: waitMs) }

    // MARK: Notices and devices

    func resolveNotice(workspaceID: String, noticeID: String, action: String) async throws {
        try await solo.resolveNotice(noticeID: noticeID, action: action)
    }

    func devices() async throws -> [CloudDevice] { try await solo.devices() }
    func removeDevice(id: String) async throws { try await solo.removeDevice(id: id) }
    func usage() async throws -> CloudUsage { try await solo.usage() }
}
#endif
