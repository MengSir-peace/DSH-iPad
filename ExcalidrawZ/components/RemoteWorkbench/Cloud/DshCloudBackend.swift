//
//  DshCloudBackend.swift
//  ExcalidrawZ
//
//  Connects the App to a sandbox's `dsh web`, which only listens on the sandbox's loopback:
//  SSH with the device key over the sandbox's WebSocket bridge, a direct-tcpip channel per
//  request, and a loopback listener on the iPad so URLSession can use them. The sandbox's host key
//  comes from the bucket, where the sandbox wrote it.
//

#if os(iOS)
import Foundation
import Network
import UIKit

final class DshTunnel: @unchecked Sendable {
    let session: RemoteSSHSession
    private let targetPort: Int
    private let queue = DispatchQueue(label: "DshTunnel")
    private var listener: NWListener?

    init(session: RemoteSSHSession, targetPort: Int) {
        self.session = session
        self.targetPort = targetPort
    }

    /// Starts listening on the iPad's loopback and returns the port.
    func start() async throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in self?.bridge(connection) }
        return try await withCheckedThrowingContinuation { continuation in
            var resumed = false
            listener.stateUpdateHandler = { state in
                guard !resumed else { return }
                switch state {
                    case .ready:
                        resumed = true
                        continuation.resume(returning: listener.port?.rawValue ?? 0)
                    case .failed(let error):
                        resumed = true
                        continuation.resume(throwing: error)
                    default:
                        break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() async {
        stopListening()
        await session.close()
    }

    /// For a session shared with other tunnels.
    func stopListening() {
        listener?.cancel()
        listener = nil
    }

    private func bridge(_ connection: NWConnection) {
        connection.start(queue: queue)
        let session = session
        let targetPort = targetPort
        Task { [weak self] in
            do {
                let link = try await session.openDirectTCPIP(
                    port: targetPort,
                    onData: { data in connection.send(content: data, completion: .contentProcessed { _ in }) },
                    onClose: { connection.cancel() }
                )
                self?.pump(connection, to: link)
            } catch {
                connection.cancel()
            }
        }
    }

    private func pump(_ connection: NWConnection, to link: RemoteDirectTCPIPLink) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            if let data, !data.isEmpty { link.write(data) }
            if isComplete || error != nil {
                link.close()
                connection.cancel()
            } else {
                self?.pump(connection, to: link)
            }
        }
    }
}

/// A cloud sandbox takes SSH only as a WebSocket through its provider's gateway, which checks the
/// sandbox's traffic token. This listens on the iPad's loopback and carries each connection over one.
final class WebSocketBridge: @unchecked Sendable {
    private let url: URL
    private let token: String
    private let queue = DispatchQueue(label: "WebSocketBridge")
    private var listener: NWListener?
    private let session = URLSession(configuration: .ephemeral)

    init(url: URL, token: String) {
        self.url = url
        self.token = token
    }

    func start() async throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in self?.bridge(connection) }
        return try await withCheckedThrowingContinuation { continuation in
            var resumed = false
            listener.stateUpdateHandler = { state in
                guard !resumed else { return }
                switch state {
                    case .ready:
                        resumed = true
                        continuation.resume(returning: listener.port?.rawValue ?? 0)
                    case .failed(let error):
                        resumed = true
                        continuation.resume(throwing: error)
                    default:
                        break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        session.invalidateAndCancel()
    }

    private func bridge(_ connection: NWConnection) {
        var request = URLRequest(url: url)
        request.setValue(token, forHTTPHeaderField: "e2b-traffic-access-token")
        let socket = session.webSocketTask(with: request)
        socket.resume()
        connection.start(queue: queue)
        receive(from: socket, into: connection)
        send(from: connection, to: socket)
    }

    private func receive(from socket: URLSessionWebSocketTask, into connection: NWConnection) {
        socket.receive { [weak self] result in
            switch result {
                case .success(.data(let data)):
                    connection.send(content: data, completion: .contentProcessed { _ in })
                    self?.receive(from: socket, into: connection)
                case .success(.string(let text)):
                    connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in })
                    self?.receive(from: socket, into: connection)
                default:
                    connection.cancel()
            }
        }
    }

    private func send(from connection: NWConnection, to socket: URLSessionWebSocketTask) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            if let data, !data.isEmpty {
                socket.send(.data(data)) { sendError in
                    if sendError != nil { connection.cancel() }
                }
            }
            if isComplete || error != nil {
                socket.cancel(with: .normalClosure, reason: nil)
                connection.cancel()
            } else {
                self?.send(from: connection, to: socket)
            }
        }
    }
}

@MainActor
final class DshCloudBackend {
    static let shared = DshCloudBackend()

    struct Link {
        let client: DshClient
        let tunnel: DshTunnel
        let token: String
        let bridge: WebSocketBridge
    }

    private static let sandboxTimeoutSeconds = 150
    private var links: [String: Link] = [:]
    private var pendingLinks: [String: Task<Link, Error>] = [:]

    /// The drive a workspace belongs to.
    private func control(_ workspaceID: String) throws -> CloudControlClient {
        guard let client = CloudSettings.shared.client(forWorkspace: workspaceID) else { throw CloudError.notConfigured }
        return client
    }

    /// Starts the drive's sandbox if none is up, and waits for its `dsh web`.
    @discardableResult
    func ensureInCloud(workspaceID: String) async throws -> CloudWorkspace {
        let control = try self.control(workspaceID)
        var workspace = try await control.workspace(workspaceID)
        if !Self.isUsable(workspace) { try await control.wake() }
        var waited = 0
        while true {
            workspace = try await control.workspace(workspaceID)
            if Self.isUsable(workspace) { return workspace }
            if workspace.sandbox?.status == "failed" { throw CloudError.sandboxFailed }
            waited += 1
            if waited >= Self.sandboxTimeoutSeconds { throw CloudError.sandboxTimedOut }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    /// Reported ready and not seen gone: a sandbox FC deleted is caught on the next look.
    nonisolated static func isUsable(_ workspace: CloudWorkspace) -> Bool {
        workspace.isInCloud && workspace.sandbox?.isReady == true && workspace.lease.isLive()
    }

    /// The live connection to the drive's sandbox, opened on demand.
    func link(workspaceID: String) async throws -> Link {
        // Using the sandbox keeps it a while longer.
        if let solo = CloudSettings.shared.solo(forWorkspace: workspaceID) { Task { await solo.touch(.used) } }
        let workspace = try await control(workspaceID).workspace(workspaceID)
        guard workspace.isInCloud, let sandbox = workspace.sandbox, sandbox.isReady,
              let token = sandbox.webToken else { throw CloudError.notConnected }
        if let existing = links[workspaceID] {
            if existing.token == token, await existing.tunnel.session.isConnected { return existing }
            await drop(workspaceID)
        }
        if let pending = pendingLinks[workspaceID] { return try await pending.value }
        let task = Task { try await self.open(workspace: workspace, sandbox: sandbox, token: token) }
        pendingLinks[workspaceID] = task
        defer { pendingLinks[workspaceID] = nil }
        let link = try await task.value
        links[workspaceID] = link
        return link
    }

    private func open(workspace: CloudWorkspace, sandbox: CloudSandbox, token: String) async throws -> Link {
        let control = try self.control(workspace.id)
        guard let webPort = sandbox.webPort, let user = sandbox.sshUser, let hostKey = sandbox.hostKey,
              let gateway = sandbox.host, let traffic = sandbox.trafficToken, let url = URL(string: "wss://\(gateway)/ssh") else { throw CloudError.notConnected }
        // This device's key must be in the sandbox; registering again with the same key is a no-op.
        _ = try await control.registerDevice(name: CloudSettings.deviceName, publicKey: RemoteSSHIdentity.openSSHPublicKey())
        let bridge = WebSocketBridge(url: url, token: traffic)
        let port = Int(try await bridge.start())
        let host = RemoteHost(
            id: UUID(uuidString: workspace.id) ?? UUID(),
            name: String(localizable: .cloudHostName),
            username: user,
            port: port,
            addresses: ["127.0.0.1"],
            authMethod: .key,
            pinnedHostKey: hostKey
        )
        let session = RemoteSSHSession(hostID: host.id)
        try await session.connect(host: host)
        let tunnel = DshTunnel(session: session, targetPort: webPort)
        let local = try await tunnel.start()
        let client = DshClient(origin: "http://127.0.0.1:\(local)", token: token)
        try await client.ensureConnected()
        return Link(client: client, tunnel: tunnel, token: token, bridge: bridge)
    }

    func drop(_ workspaceID: String) async {
        guard let link = links.removeValue(forKey: workspaceID) else { return }
        await link.client.close()
        await link.tunnel.stop()
        link.bridge.stop()
    }
}
#endif
