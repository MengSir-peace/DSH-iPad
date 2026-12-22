//
//  SoloCloud.swift
//  ExcalidrawZ
//
//  A drive kept in the person's own OSS bucket, its Agent in an FC sandbox this device starts
//  itself: no control plane. It answers what the App asks a control plane (CloudControlClient
//  routes here), from the bucket, and decides the sandbox's life: started for a turn, given 30
//  minutes while one runs and 5 once it's over, after which FC deletes it. The layout is in
//  relay-core/SOLO.md; the sandbox's side is relay-core/lib/solo.mjs.
//

#if os(iOS)
import CryptoKit
import Foundation
import UIKit

/// What a solo drive is, apart from its secrets.
struct SoloDriveConfig: Codable, Equatable, Sendable {
    var region: String
    var bucket: String
    var prefix: String
    /// A RAM role the sandbox gets temporary credentials from, limited to the prefix. Without one
    /// the sandbox gets the key typed here.
    var roleArn: String?
}

/// Kept in the Keychain.
struct SoloSecrets: Codable, Equatable, Sendable {
    var accessKeyId: String
    var accessKeySecret: String
    var sandboxKey: String
    var modelBaseURL: String?
    var modelID: String?
    var modelKey: String?
}

/// Where everything of one drive lives under the prefix. relay-core/lib/solo.mjs has the same.
struct SoloLayout: Sendable {
    let prefix: String

    init(prefix: String) {
        var trimmed = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        while trimmed.hasPrefix("/") { trimmed.removeFirst() }
        self.prefix = trimmed
    }

    static func pad(_ n: Int) -> String { String(format: "%010d", n) }
    static func number(_ key: String) -> Int {
        let name = (key as NSString).lastPathComponent.replacingOccurrences(of: ".json", with: "")
        return Int(name) ?? 0
    }

    var drive: String { "\(prefix)/drive" }
    func blob(_ sha: String) -> String { "\(prefix)/blobs/\(sha)" }
    var revisions: String { "\(drive)/revisions/" }
    func revision(_ rev: Int) -> String { revisions + Self.pad(rev) + ".json" }
    var head: String { "\(drive)/head.json" }
    var gens: String { "\(drive)/gens/" }
    func gen(_ n: Int) -> String { gens + Self.pad(n) + ".json" }
    func cloud(_ n: Int) -> String { "\(drive)/cloud/\(Self.pad(n))/" }
    var folders: String { "\(drive)/folders/" }
    func folder(_ name: String) -> String { folders + SoloBucket.component(name) }
    var notices: String { "\(drive)/notices/" }
    func resolved(_ id: String) -> String { notices + id + ".resolved.json" }
    func plainLog(_ sha: String) -> String { "\(drive)/plain/\(sha).jsonl" }
    var devices: String { "\(prefix)/devices/" }
    func device(_ id: String) -> String { devices + id + ".json" }
    func core(_ sha: String) -> String { "\(prefix)/runtime/relay-core-\(sha).tgz" }
    var manifest: String { "\(prefix)/runtime/manifest.json" }
}

actor SoloCloud {
    /// Where the drive is checked out in its sandbox: the same place a control plane's sandbox uses.
    static let drivePath = "/home/user/云盘"
    static let driveTitle = "云盘"
    /// While a turn runs, and how long it may run on with nobody here; then once it's over.
    static let busySeconds = 30 * 60
    static let idleSeconds = 5 * 60
    /// A sandbox that hasn't said it's ready by then won't.
    static let startLimit: TimeInterval = 5 * 60
    /// A claim with no sandbox behind it: the device that claimed it went away.
    static let claimLimit: TimeInterval = 2 * 60
    static let pollNanoseconds: UInt64 = 3_000_000_000

    let workspaceID: String
    let layout: SoloLayout
    private(set) var config: SoloDriveConfig
    private(set) var secrets: SoloSecrets
    let deviceID: String
    private let saveSecrets: @Sendable (SoloSecrets) -> Void
    /// Tests: a stand-in for the bucket (relay-core/test/fake-oss.mjs).
    private let endpoint: URL?

    init(config: SoloDriveConfig, secrets: SoloSecrets, deviceID: String, endpoint: URL? = nil, saveSecrets: @escaping @Sendable (SoloSecrets) -> Void) {
        self.endpoint = endpoint
        self.config = config
        self.secrets = secrets
        self.deviceID = deviceID
        self.saveSecrets = saveSecrets
        layout = SoloLayout(prefix: config.prefix)
        workspaceID = Self.workspaceID(bucket: config.bucket, prefix: layout.prefix)
    }

    /// The same on every device of the drive: tasks recorded on one are found on another.
    nonisolated static func workspaceID(bucket: String, prefix: String) -> String {
        let hex = SHA256.hash(data: Data("solo:\(bucket)/\(prefix)".utf8)).map { String(format: "%02x", $0) }.joined()
        let c = Array(hex.prefix(32))
        return "\(String(c[0..<8]))-\(String(c[8..<12]))-\(String(c[12..<16]))-\(String(c[16..<20]))-\(String(c[20..<32]))".uppercased()
    }

    var bucket: SoloBucket {
        SoloBucket(bucket: config.bucket, region: config.region, credentials: SoloCredentials(accessKeyId: secrets.accessKeyId, accessKeySecret: secrets.accessKeySecret), endpoint: endpoint)
    }
    var sandboxes: SoloSandboxAPI { SoloSandboxAPI(apiKey: secrets.sandboxKey, region: config.region) }

    // MARK: State seen in the bucket

    private struct Gen {
        var n: Int
        var claimedAt: Double
        var etags: [String: String] = [:]
        var sandbox: [String: Any]?
        var ready: [String: Any]?
        var activity: [String: Any]?
        var failed: String?
        var stopped = false

        var sandboxID: String? { sandbox?["sandboxId"] as? String }
        var domain: String? { sandbox?["domain"] as? String }
        var running: [String] { activity?["running"] as? [String] ?? [] }
        /// The files the sandbox's Agent is writing. Their owners are dsh's process ids (numbers).
        var locks: [String] { Array((activity?["locks"] as? [String: Any] ?? [:]).keys) }
    }

    private var head = 0
    private var latest: (rev: Int, data: Data, object: [String: Any])?
    private var gen: Gen?
    private var alive: (n: Int, at: Date, alive: Bool)?
    private var waking: Task<Void, Never>?
    private var lastTouch = Date.distantPast
    private var turnHere = false
    private var seq = 0
    private var fingerprint = ""
    private var notices: [String: (etag: String, notice: CloudNotice)] = [:]
    private var registered: String?
    private var coreKey: String?
    private var sandboxCredentials: SoloCredentials?

    private static var now: Double { Date().timeIntervalSince1970 * 1000 }

    /// The newest revision number. Counts on from what is known: revisions are only ever added.
    private func findHead() async throws -> Int {
        if head == 0, let hint = try? await bucket.getJSON(layout.head)?["rev"] as? Int, hint > 0, (try? await bucket.has(layout.revision(hint))) == true {
            head = hint
        }
        let newer = try await bucket.list(layout.revisions, marker: head == 0 ? nil : layout.revision(head))
        for entry in newer { head = max(head, SoloLayout.number(entry.key)) }
        return head
    }

    private func latestRevision() async throws -> (rev: Int, data: Data, object: [String: Any]) {
        let rev = try await findHead()
        if let latest, latest.rev == rev { return latest }
        guard rev > 0 else {
            let empty = Data(#"{"rev":0,"files":{},"sessions":{},"attachments":[]}"#.utf8)
            return (0, empty, ["rev": 0, "files": [String: Any](), "sessions": [String: Any](), "attachments": [Any]()])
        }
        guard let data = try await bucket.get(layout.revision(rev)),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw CloudError.refused(code: "revision/not-found") }
        latest = (rev, data, object)
        return (rev, data, object)
    }

    /// The newest sandbox claim and what the bucket says about it.
    private func loadGen() async throws -> Gen? {
        let claims = try await bucket.list(layout.gens, marker: gen.map { layout.gen($0.n) })
        if let newest = claims.map({ SoloLayout.number($0.key) }).max(), newest > (gen?.n ?? 0) {
            let claim = try await bucket.getJSON(layout.gen(newest))
            gen = Gen(n: newest, claimedAt: claim?["at"] as? Double ?? Self.now)
        }
        guard var current = gen else { return nil }
        for entry in try await bucket.list(layout.cloud(current.n)) {
            let name = (entry.key as NSString).lastPathComponent
            guard current.etags[name] != entry.etag else { continue }
            current.etags[name] = entry.etag
            let object = try await bucket.getJSON(entry.key)
            switch name {
                case "sandbox.json": current.sandbox = object
                case "ready.json": current.ready = object
                case "activity.json": current.activity = object
                case "failed.json": current.failed = object?["message"] as? String ?? ""
                case "stopped.json": current.stopped = true
                default: break
            }
        }
        gen = current
        return current
    }

    private func markStopped(_ n: Int) async {
        try? await bucket.putJSON(layout.cloud(n) + "stopped.json", ["at": Self.now, "device": deviceID])
        if gen?.n == n { gen?.stopped = true }
    }

    /// What the interface calls the sandbox's state. Asks FC whether a ready one still exists, at
    /// most every 15 seconds: it deletes sandboxes when their time runs out.
    private func sandboxState(_ current: Gen?, asked: Bool = true) async -> CloudSandbox {
        // Asked for and not claimed yet: what the bucket still shows is the one before.
        if asked, waking != nil, current?.sandboxID == nil || current?.stopped == true || current?.failed != nil {
            return CloudSandbox(status: "starting")
        }
        guard let current else { return CloudSandbox(status: "parked", reason: "new") }
        if current.stopped { return CloudSandbox(status: "parked", reason: "idle") }
        if current.failed != nil { return CloudSandbox(status: "failed") }
        let age = (Self.now - current.claimedAt) / 1000
        if let ready = current.ready, let sandboxID = current.sandboxID {
            if alive?.n != current.n || Date().timeIntervalSince(alive!.at) > 15 {
                // Gone is a 404; not being able to ask (offline) counts as still there.
                var exists = true
                do { exists = try await sandboxes.state(sandboxID) != nil } catch {}
                alive = (current.n, Date(), exists)
            }
            guard alive?.alive == true else {
                await markStopped(current.n)
                return CloudSandbox(status: "parked", reason: "idle")
            }
            return CloudSandbox(
                status: "ready", sshPort: ready["sshPort"] as? Int, webPort: ready["webPort"] as? Int,
                webToken: ready["webToken"] as? String, sshUser: ready["sshUser"] as? String, hostKey: ready["hostKey"] as? String,
                transport: "wss", host: sandboxes.host(sandboxID, port: 8080, domain: current.domain),
                trafficToken: current.sandbox?["trafficAccessToken"] as? String
            )
        }
        if current.sandbox == nil, age > Self.claimLimit { return CloudSandbox(status: "parked", reason: "lost") }
        if age > Self.startLimit {
            if let sandboxID = current.sandboxID { try? await sandboxes.kill(sandboxID) }
            try? await bucket.putJSON(layout.cloud(current.n) + "failed.json", ["message": "the sandbox never got ready", "at": Self.now])
            gen?.failed = "timeout"
            return CloudSandbox(status: "failed")
        }
        return CloudSandbox(status: "starting")
    }

    // MARK: The drive

    func drive() async throws -> CloudWorkspace {
        let revision = try await latestRevision()
        let current = try await loadGen()
        let sandbox = await sandboxState(current)
        let sessions = (revision.object["sessions"] as? [String: [String: Any]] ?? [:]).reduce(into: [String: CloudSessionInfo]()) { result, item in
            let s = item.value
            result[item.key] = CloudSessionInfo(
                id: item.key, title: s["title"] as? String, summary: s["summary"] as? String,
                updatedAt: s["updatedAt"] as? Double, lastSeq: s["lastSeq"] as? Int, location: "cloud", rev: revision.rev
            )
        }
        let activity: CloudActivity? = sandbox.isReady ? CloudActivity(
            side: "cloud", at: current?.activity?["at"] as? Double, running: current?.running ?? [],
            pending: current?.activity?["pending"] as? [String: [String]] ?? [:]
        ) : nil
        return CloudWorkspace(
            id: workspaceID, path: Self.drivePath, title: Self.driveTitle, rev: revision.rev,
            revAt: revision.object["createdAt"] as? Double,
            lease: CloudLease(holder: "cloud", epoch: current?.n ?? 0, expiresAt: 0, live: true, parked: !sandbox.isReady),
            sessions: sessions, sandbox: sandbox, activity: activity, notices: try await loadNotices(),
            kind: "drive", folders: try await markerFolders()
        )
    }

    private func markerFolders() async throws -> [String] {
        try await bucket.list(layout.folders).compactMap {
            String($0.key.dropFirst(layout.folders.count)).removingPercentEncoding
        }.filter { !$0.isEmpty }.sorted()
    }

    private func folderNames() async throws -> Set<String> {
        var names = Set(try await markerFolders())
        for path in (try await latestRevision().object["files"] as? [String: Any] ?? [:]).keys where path.contains("/") {
            names.insert(String(path.split(separator: "/")[0]))
        }
        return names
    }

    private func loadNotices() async throws -> [CloudNotice] {
        let listed = try await bucket.list(layout.notices)
        let resolved = Set(listed.compactMap { $0.key.hasSuffix(".resolved.json") ? ($0.key as NSString).lastPathComponent.replacingOccurrences(of: ".resolved.json", with: "") : nil })
        for entry in listed where !entry.key.hasSuffix(".resolved.json") {
            let id = (entry.key as NSString).lastPathComponent.replacingOccurrences(of: ".json", with: "")
            if notices[id]?.etag == entry.etag || resolved.contains(id) && notices[id] != nil { continue }
            guard let data = try await bucket.get(entry.key), let notice = try? JSONDecoder().decode(CloudNotice.self, from: data) else { continue }
            notices[id] = (entry.etag, notice)
        }
        return notices.values.map { item in
            var notice = item.notice
            if resolved.contains(notice.id), notice.resolved == nil { notice.resolved = CloudNotice.Resolved(action: "resolved", at: nil) }
            return notice
        }.sorted { ($0.resolved == nil ? 0 : 1, -($0.at ?? 0)) < ($1.resolved == nil ? 0 : 1, -($1.at ?? 0)) }
    }

    func resolveNotice(noticeID: String, action: String) async throws {
        try await bucket.putJSON(layout.resolved(noticeID), ["action": action, "at": Self.now])
    }

    /// Something changed in the bucket since `seq` was handed out, or `waitMs` passed.
    func waitForEvents(after seq: Int, waitMs: Int) async throws -> Int {
        let deadline = Date().addingTimeInterval(Double(waitMs) / 1000)
        repeat {
            let now = try await currentFingerprint()
            if now != fingerprint {
                fingerprint = now
                self.seq += 1
            }
            if self.seq > seq { return self.seq }
            try await Task.sleep(nanoseconds: Self.pollNanoseconds)
        } while Date() < deadline
        return self.seq
    }

    private func currentFingerprint() async throws -> String {
        let rev = try await findHead()
        let claims = try await bucket.list(layout.gens, marker: gen.map { layout.gen($0.n) })
        let n = max(gen?.n ?? 0, claims.map { SoloLayout.number($0.key) }.max() ?? 0)
        let cloud = n == 0 ? [] : try await bucket.list(layout.cloud(n))
        let notices = try await bucket.list(layout.notices)
        let folders = try await bucket.list(layout.folders)
        return "\(rev)|\(n)|" + (cloud + notices + folders).map { "\($0.key)=\($0.etag)" }.joined(separator: ",")
    }

    // MARK: Folders and a person's edits

    private func requireIdle(_ folder: String) throws {
        guard let gen, gen.ready != nil, !gen.stopped else { return }
        if !gen.running.isEmpty || gen.locks.contains(where: { $0 == folder || $0.hasPrefix(folder + "/") }) {
            throw CloudError.refused(code: "folder/busy")
        }
    }

    nonisolated static func validName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        return !trimmed.isEmpty && !trimmed.contains("/") && trimmed != "." && trimmed != ".." && !trimmed.hasPrefix(".") && trimmed.utf8.count <= 255
    }

    func createFolder(_ raw: String) async throws -> CloudWorkspace {
        let name = raw.trimmingCharacters(in: .whitespaces).precomposedStringWithCanonicalMapping
        guard Self.validName(name) else { throw CloudError.refused(code: "folder/bad-name") }
        if try await folderNames().contains(name) { throw CloudError.refused(code: "folder/exists") }
        try await bucket.put(layout.folder(name), Data())
        return try await drive()
    }

    func renameFolder(_ raw: String, to rawTo: String) async throws {
        let name = raw.precomposedStringWithCanonicalMapping
        let to = rawTo.trimmingCharacters(in: .whitespaces).precomposedStringWithCanonicalMapping
        guard Self.validName(to) else { throw CloudError.refused(code: "folder/bad-name") }
        let names = try await folderNames()
        guard names.contains(name) else { throw CloudError.refused(code: "folder/not-found") }
        if names.contains(to) { throw CloudError.refused(code: "folder/exists") }
        _ = try await loadGen()
        try requireIdle(name)
        try await commitChange { files in
            Dictionary(uniqueKeysWithValues: files.map { path, entry in
                (path == name || path.hasPrefix(name + "/") ? to + path.dropFirst(name.count) : path, entry)
            })
        }
        if try await bucket.has(layout.folder(name)) {
            try await bucket.put(layout.folder(to), Data())
            try await bucket.delete(layout.folder(name))
        }
    }

    func deleteFolder(_ raw: String) async throws {
        let name = raw.precomposedStringWithCanonicalMapping
        guard try await folderNames().contains(name) else { throw CloudError.refused(code: "folder/not-found") }
        _ = try await loadGen()
        try requireIdle(name)
        try await commitChange { files in files.filter { path, _ in !(path == name || path.hasPrefix(name + "/")) } }
        try? await bucket.delete(layout.folder(name))
    }

    /// The latest files changed by `change`, as the next revision; again from the newer one if someone was first.
    private func commitChange(_ change: ([String: Any]) -> [String: Any]) async throws {
        for _ in 0..<5 {
            let revision = try await latestRevision()
            do {
                try await writeRevision(parent: revision, files: change(revision.object["files"] as? [String: Any] ?? [:]))
                return
            } catch CloudError.refused(code: "revision/behind") {
                continue
            }
        }
        throw CloudError.refused(code: "revision/behind")
    }

    /// The table exactly as stored, every field kept: a person's edit sends it back with only their change.
    func rawFiles() async throws -> (rev: Int, files: [String: Any]) {
        let revision = try await latestRevision()
        return (revision.rev, revision.object["files"] as? [String: Any] ?? [:])
    }

    /// A person's change as the next revision. A file the sandbox's Agent is writing can't change under it.
    func contribute(parentRev: Int, files: [String: Any]) async throws {
        let revision = try await latestRevision()
        guard revision.rev == parentRev else { throw CloudError.refused(code: "revision/behind") }
        if let current = try await loadGen(), current.ready != nil, !current.stopped {
            let previous = revision.object["files"] as? [String: Any] ?? [:]
            for path in current.locks where !Self.sameEntry(previous[path], files[path]) {
                throw CloudError.refused(code: "lock/held")
            }
        }
        try await writeRevision(parent: revision, files: files)
    }

    nonisolated static func sameEntry(_ a: Any?, _ b: Any?) -> Bool {
        let a = a as? [String: Any], b = b as? [String: Any]
        return a?["type"] as? String == b?["type"] as? String && a?["sha"] as? String == b?["sha"] as? String && a?["target"] as? String == b?["target"] as? String
    }

    /// Written once: being refused means someone else wrote that number first.
    private func writeRevision(parent: (rev: Int, data: Data, object: [String: Any]), files: [String: Any]) async throws {
        let rev = parent.rev + 1
        let sessions = SoloJSON.value(of: "sessions", in: parent.data) ?? "{}"
        let attachments = SoloJSON.value(of: "attachments", in: parent.data) ?? "[]"
        let text = #"{"rev":\#(rev),"parentRev":\#(parent.rev),"holder":"device","epoch":\#(gen?.n ?? 0),"createdAt":\#(Int(Self.now)),"files":\#(try CloudControlClient.tableJSON(files)),"sessions":\#(sessions),"attachments":\#(attachments)}"#
        do {
            try await bucket.put(layout.revision(rev), Data(text.utf8), type: "application/json", create: true)
        } catch SoloOSSError.exists {
            throw CloudError.refused(code: "revision/behind")
        }
        head = rev
        latest = nil
        try? await bucket.putJSON(layout.head, ["rev": rev])
    }

    func revision() async throws -> CloudRevision {
        try JSONDecoder().decode(CloudRevision.self, from: try await latestRevision().data)
    }

    func blob(sha: String) async throws -> Data {
        guard let data = try await bucket.get(layout.blob(sha)) else { throw CloudError.refused(code: "blob/not-found") }
        return data
    }

    func upload(sha: String, file: URL) async throws {
        if try await bucket.has(layout.blob(sha)) { return }
        try await bucket.put(layout.blob(sha), file: file)
    }

    /// A session's events from the latest revision, after `seq`. A compressed log is read from its
    /// plain copy, which the sandbox writes next to it.
    func sessionLog(sessionID: String, after seq: Int) async throws -> (events: [[String: Any]], lastSeq: Int?) {
        let revision = try await latestRevision()
        guard let session = (revision.object["sessions"] as? [String: [String: Any]])?[sessionID],
              let log = session["log"] as? String,
              let sha = ((session["files"] as? [String: Any])?[log] as? [String: Any])?["sha"] as? String else {
            throw CloudError.refused(code: "session/not-found")
        }
        let data = log.hasSuffix(".zstd") ? try await bucket.get(layout.plainLog(sha)) : try await bucket.get(layout.blob(sha))
        var events: [[String: Any]] = []
        for line in String(decoding: data ?? Data(), as: UTF8.self).split(separator: "\n") {
            guard let event = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let eventSeq = event["seq"] as? Int, eventSeq > seq else { continue }
            events.append(event)
        }
        return (events, session["lastSeq"] as? Int)
    }

    func usage() async throws -> CloudUsage {
        let object = try await latestRevision().object
        var sizes: [String: Int64] = [:]
        func count(_ entry: Any?) {
            guard let entry = entry as? [String: Any], let sha = entry["sha"] as? String else { return }
            sizes[sha] = (entry["size"] as? NSNumber)?.int64Value ?? 0
        }
        (object["files"] as? [String: Any] ?? [:]).values.forEach(count)
        for session in (object["sessions"] as? [String: [String: Any]] ?? [:]).values {
            (session["files"] as? [String: Any] ?? [:]).values.forEach(count)
        }
        (object["attachments"] as? [Any] ?? []).forEach(count)
        return CloudUsage(usedBytes: sizes.values.reduce(0, +))
    }

    // MARK: Devices and the model

    /// This device's key lets it into the drive's sandboxes. Writing the same again is skipped.
    func registerDevice(name: String, kind: String, publicKey: String?) async throws -> String {
        let record: [String: Any] = ["name": name, "kind": kind, "publicKey": publicKey ?? "", "at": Self.now]
        let summary = "\(name)|\(kind)|\(publicKey ?? "")"
        if registered != summary {
            try await bucket.putJSON(layout.device(deviceID), record)
            registered = summary
        }
        return deviceID
    }

    func devices() async throws -> [CloudDevice] {
        var found: [CloudDevice] = []
        for entry in try await bucket.list(layout.devices) {
            guard let object = try await bucket.getJSON(entry.key) else { continue }
            let id = (entry.key as NSString).lastPathComponent.replacingOccurrences(of: ".json", with: "")
            found.append(CloudDevice(id: id, name: object["name"] as? String ?? "iPad", kind: object["kind"] as? String ?? "device", pairedAt: object["at"] as? Double, lastSeenAt: object["at"] as? Double))
        }
        return found
    }

    func removeDevice(id: String) async throws { try await bucket.delete(layout.device(id)) }

    func modelSettings() -> CloudModelSettings {
        CloudModelSettings(keySet: secrets.modelKey?.isEmpty == false, baseURL: secrets.modelBaseURL, model: secrets.modelID)
    }

    func setModel(baseURL: String, model: String, key: String) {
        secrets.modelBaseURL = baseURL
        secrets.modelID = model
        secrets.modelKey = key
        saveSecrets(secrets)
    }

    /// The model answers with the key, and the sandbox API takes the sandbox key.
    func verifyModel() async -> CloudModelCheck {
        var model = CloudModelCheck.Item(ok: false, code: "model/not-configured")
        if let base = secrets.modelBaseURL, let id = secrets.modelID, let key = secrets.modelKey, !key.isEmpty {
            if base.hasPrefix("mock:") {
                model = CloudModelCheck.Item(ok: true, code: "model/mock")
            } else if let url = URL(string: base.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/v1/messages") {
                var request = URLRequest(url: url)
                request.httpMethod = "POST"
                request.timeoutInterval = 15
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue(key, forHTTPHeaderField: "x-api-key")
                request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
                request.httpBody = try? JSONSerialization.data(withJSONObject: ["model": id, "max_tokens": 1, "messages": [["role": "user", "content": "ping"]]])
                if let reply = try? await URLSession.shared.data(for: request), let status = (reply.1 as? HTTPURLResponse)?.statusCode {
                    switch status {
                        case 200..<300: model = CloudModelCheck.Item(ok: true)
                        case 401, 403: model = CloudModelCheck.Item(ok: false, code: "model/key-rejected")
                        case 404: model = CloudModelCheck.Item(ok: false, code: "model/not-found")
                        case 402: model = CloudModelCheck.Item(ok: false, code: "model/no-balance")
                        default: model = CloudModelCheck.Item(ok: false, code: "model/unavailable", status: status)
                    }
                } else {
                    model = CloudModelCheck.Item(ok: false, code: "model/unreachable")
                }
            }
        }
        let cloud = (try? await sandboxes.list(metadata: ["app": "excalidrawz-solo"])) != nil
        return CloudModelCheck(model: model, cloud: CloudModelCheck.Item(ok: cloud, code: cloud ? nil : "cloud/unavailable"), version: CloudModelCheck.Item(ok: true))
    }

    /// The bucket and the sandbox API both take these credentials: checked before a drive is added.
    func check() async throws {
        _ = try await bucket.list(layout.drive + "/", limit: 1)
        do {
            _ = try await sandboxes.list(metadata: ["app": "excalidrawz-solo"])
        } catch {
            throw CloudError.refused(code: "cloud/unavailable")
        }
    }

    // MARK: The sandbox's life

    /// The Agent is wanted: start a sandbox unless one is ready or starting. Returns at once; the
    /// drive's sandbox state says how it goes.
    func wake() throws {
        guard secrets.modelKey?.isEmpty == false, secrets.modelID?.isEmpty == false else { throw CloudError.refused(code: "model/not-configured") }
        guard waking == nil else { return }
        waking = Task {
            do {
                try await start()
            } catch {
                logSolo("start failed: \(error)")
            }
            waking = nil
        }
    }

    private func start() async throws {
        let current = try await loadGen()
        let state = await sandboxState(current, asked: false)
        if state.isReady || state.status == "starting" { return }
        let n = (current?.n ?? 0) + 1
        do {
            try await bucket.putJSON(layout.gen(n), ["gen": n, "device": deviceID, "at": Self.now], create: true)
        } catch SoloOSSError.exists {
            // Another device is starting one: that's the one.
            return
        }
        gen = Gen(n: n, claimedAt: Self.now)
        if let old = current, let sandboxID = old.sandboxID, !old.stopped {
            try? await sandboxes.kill(sandboxID)
            await markStopped(old.n)
        }
        var created: SoloSandboxAPI.Created?
        do {
            let core = try await ensureCore()
            let manifest = await runtimeManifest()
            let credentials = try await credentialsForSandbox()
            let made = try await sandboxes.create(timeoutSeconds: Self.busySeconds, metadata: ["app": "excalidrawz-solo", "drive": workspaceID, "gen": String(n)])
            created = made
            let record: [String: Any] = [
                "sandboxId": made.sandboxID, "domain": made.domain ?? sandboxes.domain, "envdAccessToken": made.envdAccessToken ?? "",
                "trafficAccessToken": made.trafficAccessToken ?? "", "createdAt": Self.now,
            ]
            try await bucket.putJSON(layout.cloud(n) + "sandbox.json", record)
            gen?.sandbox = record
            try await sandboxes.run(made.sandboxID, domain: made.domain, accessToken: made.envdAccessToken, command: Self.bootCommand, envs: try await bootEnvironment(n: n, core: core, manifest: manifest, credentials: credentials))
            lastTouch = Date()
            logSolo("sandbox \(n) (\(made.sandboxID)) booting")
        } catch {
            if let created { try? await sandboxes.kill(created.sandboxID) }
            try? await bucket.putJSON(layout.cloud(n) + "failed.json", ["message": String(String(describing: error).prefix(300)), "at": Self.now])
            gen?.failed = String(describing: error)
            throw error
        }
    }

    /// Unpacks the relay core this App carries and runs its boot in the background.
    static let bootCommand = [
        "set -e",
        "rm -rf /tmp/relay-core && mkdir -p /tmp/relay-core",
        #"curl -fsS "$RELAY_CORE_URL" | tar -xzf - -C /tmp/relay-core"#,
        "setsid nohup bash /tmp/relay-core/bin/solo-boot.sh > /tmp/relay-boot.log 2>&1 < /dev/null &",
        "echo started",
    ].joined(separator: "\n")

    private func bootEnvironment(n: Int, core: String, manifest: [String: String], credentials: SoloCredentials) async throws -> [String: String] {
        let soloConfig: [String: Any] = ["bucket": config.bucket, "region": config.region, "prefix": layout.prefix, "driveId": workspaceID, "gen": n, "path": Self.drivePath, "title": Self.driveTitle]
        var creds: [String: Any] = ["accessKeyId": credentials.accessKeyId, "accessKeySecret": credentials.accessKeySecret]
        if let token = credentials.securityToken { creds["securityToken"] = token }
        let bucket = bucket
        return [
            "RELAY_CORE_URL": bucket.presign("GET", core).absoluteString,
            "RELAY_RUNTIME_URL": bucket.presign("GET", manifest["runtime"]!).absoluteString,
            "RELAY_DEBS_URL": bucket.presign("GET", manifest["debs"]!).absoluteString,
            "RELAY_PYLIBS_URL": bucket.presign("GET", manifest["pylibs"]!).absoluteString,
            "RELAY_FAILED_URL": bucket.presign("PUT", layout.cloud(n) + "failed.json").absoluteString,
            "RELAY_SOLO_CONFIG": String(decoding: try JSONSerialization.data(withJSONObject: soloConfig), as: UTF8.self),
            "RELAY_OSS_CREDENTIALS": String(decoding: try JSONSerialization.data(withJSONObject: creds), as: UTF8.self),
            "RELAY_AUTHORIZED_KEYS": try await authorizedKeys(),
            "RELAY_DRIVE_PATH": Self.drivePath,
            "RELAY_MODEL_ID": secrets.modelID ?? "",
            "RELAY_MODEL_BASE_URL": secrets.modelBaseURL ?? "",
            "DEEPSEEK_API_KEY": secrets.modelKey ?? "",
        ]
    }

    private func authorizedKeys() async throws -> String {
        _ = try await registerDevice(name: CloudSettings.deviceName, kind: "device", publicKey: try? RemoteSSHIdentity.openSSHPublicKey())
        var lines: [String] = []
        for entry in try await bucket.list(layout.devices) {
            guard let key = try await bucket.getJSON(entry.key)?["publicKey"] as? String, key.hasPrefix("ssh-ed25519 ") else { continue }
            lines.append("no-agent-forwarding,no-X11-forwarding \(key)")
        }
        return lines.sorted().joined(separator: "\n")
    }

    /// The relay core in this App's bundle, in the bucket by its hash: what the sandbox's boot runs.
    private func ensureCore() async throws -> String {
        if let coreKey { return coreKey }
        guard let url = Bundle.main.url(forResource: "relay-core", withExtension: "tgz") else { throw CloudError.refused(code: "solo/no-relay-core") }
        let data = try Data(contentsOf: url)
        let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let key = layout.core(sha)
        if try await !bucket.has(key) { try await bucket.put(key, data, type: "application/gzip") }
        coreKey = key
        return key
    }

    /// The runtime archives in the bucket: named in the manifest, or the control plane's defaults.
    private func runtimeManifest() async -> [String: String] {
        var keys = [
            "runtime": "relay/runtime/relay-runtime-0.2.2-rc.1.tgz",
            "debs": "relay/runtime/debs-trixie-amd64.tgz",
            "pylibs": "relay/runtime/pylibs-cp313-x86_64.tgz",
        ]
        if let found = try? await bucket.getJSON(layout.manifest) {
            for (name, value) in found { if let key = value as? String, keys[name] != nil { keys[name] = key } }
        }
        return keys
    }

    /// Temporary ones from the role, renewed when less than two hours are left; otherwise the key typed here.
    private func credentialsForSandbox() async throws -> SoloCredentials {
        guard let role = config.roleArn?.trimmingCharacters(in: .whitespaces), !role.isEmpty else { return bucket.credentials }
        if let cached = sandboxCredentials, let expiration = cached.expiration, expiration - Self.now > 2 * 3600 * 1000 { return cached }
        let fresh = try await SoloSTS.assumeRole(bucket.credentials, roleArn: role, bucket: config.bucket, prefix: layout.prefix)
        sandboxCredentials = fresh
        return fresh
    }

    enum Touch: Sendable {
        /// A turn was sent: it may run on for a while with nobody here.
        case turnStarted
        /// The person is using the sandbox (at most once a minute counts).
        case used
        case turnEnded
        /// The App went to the background: unless a turn runs, the sandbox goes soon.
        case background
    }

    /// Moves the sandbox's end: FC deletes it when that comes.
    func touch(_ kind: Touch) async {
        guard let current = gen, let sandboxID = current.sandboxID, !current.stopped, current.failed == nil else { return }
        let busy = turnHere || !current.running.isEmpty
        let seconds: Int
        switch kind {
            case .turnStarted:
                turnHere = true
                seconds = Self.busySeconds
            case .turnEnded:
                turnHere = false
                seconds = Self.idleSeconds
            case .used:
                guard Date().timeIntervalSince(lastTouch) > 60 else { return }
                seconds = busy ? Self.busySeconds : Self.idleSeconds
            case .background:
                guard !busy else { return }
                seconds = Self.idleSeconds
        }
        lastTouch = Date()
        do {
            try await sandboxes.setTimeout(sandboxID, seconds: seconds)
        } catch {
            logSolo("timeout \(seconds)s for \(sandboxID): \(error)")
        }
    }

    /// Sandboxes of this drive that aren't the newest claim's run on, and bill, until their time
    /// runs out: stopped here. A newest one FC no longer has is recorded as stopped.
    func cleanUp() async {
        guard let listed = try? await sandboxes.list(metadata: ["app": "excalidrawz-solo", "drive": workspaceID]) else { return }
        let current = try? await loadGen()
        for sandbox in listed where sandbox.sandboxID != current?.sandboxID || current?.stopped == true || current?.failed != nil {
            try? await sandboxes.kill(sandbox.sandboxID)
            logSolo("stopped leftover sandbox \(sandbox.sandboxID)")
        }
        if let current, let sandboxID = current.sandboxID, current.ready != nil, !current.stopped, !listed.contains(where: { $0.sandboxID == sandboxID }) {
            await markStopped(current.n)
        }
    }
}

/// The raw text of a top-level value in a JSON object, so a revision can carry its sessions on
/// exactly as the sandbox wrote them.
enum SoloJSON {
    static func value(of key: String, in data: Data) -> String? {
        let b = [UInt8](data)
        var i = 0
        let quote = UInt8(ascii: "\""), backslash = UInt8(ascii: "\\"), comma = UInt8(ascii: ","), colon = UInt8(ascii: ":")
        let opens: Set<UInt8> = [UInt8(ascii: "{"), UInt8(ascii: "[")]
        let closes: Set<UInt8> = [UInt8(ascii: "}"), UInt8(ascii: "]")]
        func space() { while i < b.count, [0x20, 0x0a, 0x0d, 0x09].contains(b[i]) { i += 1 } }
        /// From an opening quote to just past the closing one.
        func string() -> Bool {
            i += 1
            while i < b.count {
                if b[i] == backslash { i += 2; continue }
                if b[i] == quote { i += 1; return true }
                i += 1
            }
            return false
        }
        func skipValue() {
            space()
            guard i < b.count else { return }
            if b[i] == quote { _ = string(); return }
            if opens.contains(b[i]) {
                var level = 0
                while i < b.count {
                    if b[i] == quote { _ = string(); continue }
                    if opens.contains(b[i]) { level += 1 } else if closes.contains(b[i]) {
                        level -= 1
                        if level == 0 { i += 1; return }
                    }
                    i += 1
                }
                return
            }
            while i < b.count, b[i] != comma, !closes.contains(b[i]) { i += 1 }
        }
        space()
        guard i < b.count, b[i] == UInt8(ascii: "{") else { return nil }
        i += 1
        while true {
            space()
            guard i < b.count, b[i] == quote else { return nil }
            let start = i
            guard string() else { return nil }
            let name = String(decoding: b[(start + 1)..<(i - 1)], as: UTF8.self)
            space()
            guard i < b.count, b[i] == colon else { return nil }
            i += 1
            space()
            let valueStart = i
            skipValue()
            if name == key { return String(decoding: b[valueStart..<i], as: UTF8.self) }
            space()
            guard i < b.count, b[i] == comma else { return nil }
            i += 1
        }
    }
}

func logSolo(_ message: String) {
    #if DEBUG
    print("[solo] \(message)")
    #endif
}
#endif
