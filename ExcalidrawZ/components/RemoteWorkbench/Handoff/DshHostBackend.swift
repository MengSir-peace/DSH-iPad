//
//  DshHostBackend.swift
//  ExcalidrawZ
//
//  Connects the App to a remote host's `dsh web`, which only listens on the host's loopback:
//  through the host's existing SSH session, one tunnel to dsh web and one to the approvals
//  plugin. The same Remote API client as for a cloud sandbox runs on top.
//

#if os(iOS)
import Foundation

/// One approval waiting in a host's dsh (see `DshRemote.approvalsPlugin`).
struct DshHostApproval: Equatable, Sendable {
    let id: String
    let sessionId: String
    let toolName: String
    let callId: String?
    let arguments: String?
    let reason: String
    let createdAt: Double
}

@MainActor
final class DshHostBackend {
    static let shared = DshHostBackend()

    struct Link {
        let client: DshClient
        let web: DshRemote.Web
        let home: String
        let tunnel: DshTunnel
        let brokerTunnel: DshTunnel
        let brokerOrigin: String
    }

    private var links: [UUID: Link] = [:]
    private var pendingLinks: [UUID: Task<Link, Error>] = [:]
    private let http: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        return URLSession(configuration: config)
    }()

    /// The model from Settings › Model, which every machine's dsh runs on.
    static func currentModel() throws -> DshRemote.Model {
        let settings = ModelSettings.shared
        guard let key = settings.apiKey, !key.isEmpty, !settings.trimmedBaseURL.isEmpty, !settings.trimmedModel.isEmpty else {
            throw DshRemoteError.noModel
        }
        return DshRemote.Model(baseURL: settings.trimmedBaseURL, model: settings.trimmedModel, key: key)
    }

    /// The host's dsh web, started with this device's model if it isn't running with it.
    func link(hostID: UUID) async throws -> Link {
        let model = try Self.currentModel()
        if let existing = links[hostID] {
            if let probe = probes[hostID], existing.web.fp == DshRemote.fingerprint(model: model, dsh: probe.dshPath ?? "") {
                return existing
            }
            drop(hostID)
        }
        return try await open(hostID) { session in
            let probe = try await self.probe(hostID: hostID, session: session)
            return (try await DshRemote.ensureWeb(session, probe: probe, model: model), probe.home)
        }
    }

    /// The host's dsh web only if one is already running (another device may have started it).
    func existingLink(hostID: UUID) async throws -> Link? {
        if let existing = links[hostID] { return existing }
        let session = try await RemoteConnectionManager.shared.connectedSession(for: hostID)
        guard try await DshRemote.runningWeb(session) != nil else { return nil }
        return try await open(hostID) { session in
            guard let web = try await DshRemote.runningWeb(session) else { throw DshRemoteError.notInstalled }
            let home = RemoteConnectionManager.shared.homeDirectories[hostID] ?? ""
            return (web, home)
        }
    }

    private var probes: [UUID: DshRemote.Probe] = [:]

    func probe(hostID: UUID, session: RemoteSSHSession? = nil) async throws -> DshRemote.Probe {
        let connected: RemoteSSHSession
        if let session { connected = session } else { connected = try await RemoteConnectionManager.shared.connectedSession(for: hostID) }
        let probe = try await DshRemote.probe(connected)
        probes[hostID] = probe
        return probe
    }

    private func open(_ hostID: UUID, web: @escaping (RemoteSSHSession) async throws -> (DshRemote.Web, String)) async throws -> Link {
        if let pending = pendingLinks[hostID] { return try await pending.value }
        let task = Task<Link, Error> {
            let session = try await RemoteConnectionManager.shared.connectedSession(for: hostID)
            let (info, home) = try await web(session)
            let tunnel = DshTunnel(session: session, targetPort: info.webPort)
            let brokerTunnel = DshTunnel(session: session, targetPort: info.brokerPort)
            do {
                let port = try await tunnel.start()
                let brokerPort = try await brokerTunnel.start()
                let client = DshClient(origin: "http://127.0.0.1:\(port)", token: info.token)
                try await client.ensureConnected()
                return Link(client: client, web: info, home: home, tunnel: tunnel, brokerTunnel: brokerTunnel, brokerOrigin: "http://127.0.0.1:\(brokerPort)")
            } catch {
                // The SSH session is the host's own; only the listeners are ours.
                tunnel.stopListening()
                brokerTunnel.stopListening()
                throw error
            }
        }
        pendingLinks[hostID] = task
        defer { pendingLinks[hostID] = nil }
        let link = try await task.value
        links[hostID] = link
        return link
    }

    func drop(_ hostID: UUID) {
        guard let link = links.removeValue(forKey: hostID) else { return }
        link.tunnel.stopListening()
        link.brokerTunnel.stopListening()
        Task { await link.client.close() }
    }

    /// Whether this device has a live link to the host's dsh right now.
    func isLinked(_ hostID: UUID) -> Bool { links[hostID] != nil }

    // MARK: - Approvals and questions

    struct Pending {
        var approvals: [DshHostApproval] = []
        var questions: [DshQuestionRequest] = []
    }

    /// What the host's plugin holds, oldest first.
    func pending(_ link: Link) async throws -> Pending {
        guard let url = URL(string: link.brokerOrigin + "/pending") else { return Pending() }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(link.web.brokerToken)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await http.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw CloudError.http(status) }
        return Self.parsePending(data)
    }

    nonisolated static func parsePending(_ data: Data) -> Pending {
        let items = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["items"] as? [[String: Any]] ?? []
        var pending = Pending()
        for item in items.sorted(by: { ($0["createdAt"] as? Double ?? 0) < ($1["createdAt"] as? Double ?? 0) }) {
            guard let id = item["id"] as? String else { continue }
            let session = item["sessionId"] as? String ?? ""
            if item["kind"] as? String == "question" {
                if let question = DshQuestionRequest(eventID: id, sessionID: session, request: ["questions": item["questions"] ?? []]) {
                    pending.questions.append(question)
                }
                continue
            }
            pending.approvals.append(DshHostApproval(
                id: id,
                sessionId: session,
                toolName: item["toolName"] as? String ?? "",
                callId: item["callId"] as? String,
                arguments: item["arguments"] as? String,
                reason: item["reason"] as? String ?? "",
                createdAt: item["createdAt"] as? Double ?? 0
            ))
        }
        return pending
    }

    /// False when it was no longer waiting: another device answered first, or the turn stopped.
    @discardableResult
    func answer(_ link: Link, id: String, allow: Bool) async throws -> Bool {
        try await post(link, ["id": id, "allow": allow])
    }

    @discardableResult
    func answer(_ link: Link, id: String, answers: [RemoteQuestion.Answer]) async throws -> Bool {
        let encoded: [[String: Any]] = answers.map { answer in
            var item: [String: Any] = ["id": answer.id, "selected": answer.selected]
            if let custom = answer.custom { item["custom"] = custom }
            return item
        }
        return try await post(link, ["id": id, "answers": encoded])
    }

    private func post(_ link: Link, _ body: [String: Any]) async throws -> Bool {
        guard let url = URL(string: link.brokerOrigin + "/answer") else { return false }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(link.web.brokerToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (_, response) = try await http.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 404 { return false }
        guard status == 200 else { throw CloudError.http(status) }
        return true
    }
}
#endif
