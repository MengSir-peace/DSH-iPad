//
//  RemoteSSHSession.swift
//  ExcalidrawZ
//
//  一台主机的一条 SSH 连接(Citadel / SwiftNIO SSH):按顺序尝试地址、
//  校验钉住的主机公钥、执行命令、SFTP 文件操作。连接只在 App 前台存在,
//  断了由 RemoteConnectionManager 重连。
//

import Foundation
import Citadel
import NIOCore
import NIOSSH

/// One file or folder as SFTP reports it.
struct RemoteFileEntry: Hashable, Sendable {
    var name: String
    /// Absolute path on the remote machine.
    var path: String
    var isDirectory: Bool
    var isSymlink: Bool
    var size: Int64
    var modified: Date?
    var permissions: UInt32?

    /// A plain file, not a pipe, socket or device (unknown counts as plain).
    var isRegularFile: Bool {
        guard !isDirectory, !isSymlink else { return false }
        guard let permissions else { return true }
        return permissions & 0o170000 == 0o100000
    }
}

/// Output of one remote command.
struct RemoteCommandResult: Sendable {
    var stdout: String
    var stderr: String
    var exitCode: Int
    var truncated: Bool
    var duration: TimeInterval
}

/// Records the host key the server presents and compares it with the pinned one.
/// `pinned == nil` is the probe used while adding a host: it records the key and
/// then stops the handshake, so no credentials are sent to an unverified server.
final class RemoteHostKeyCheck: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    struct ProbeFinished: Error {}

    let pinned: String?
    private let lock = NSLock()
    private var presented: String?
    private var mismatched = false

    init(pinned: String?) {
        self.pinned = pinned
    }

    var presentedKey: String? {
        lock.lock()
        defer { lock.unlock() }
        return presented
    }

    var didMismatch: Bool {
        lock.lock()
        defer { lock.unlock() }
        return mismatched
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let key = RemoteSSHIdentity.normalized(String(openSSHPublicKey: hostKey))
        lock.lock()
        presented = key
        lock.unlock()

        guard let pinned else {
            validationCompletePromise.fail(ProbeFinished())
            return
        }
        if RemoteSSHIdentity.normalized(pinned) == key {
            validationCompletePromise.succeed(())
        } else {
            lock.lock()
            mismatched = true
            lock.unlock()
            validationCompletePromise.fail(RemoteSSHError.hostKeyMismatch(expected: pinned, presented: key))
        }
    }
}

actor RemoteSSHSession {
    static let connectTimeoutSeconds: Int64 = 8
    /// Citadel's own limit for version exchange, key exchange and login, counted
    /// from before the TCP connect and not configurable. It fails with the same
    /// `ChannelError.connectTimeout`, so the amount tells the two apart.
    static let citadelLoginTimeoutSeconds: Int64 = 10
    /// SFTP read size per request: under what servers send in one reply (OpenSSH stops
    /// just short of 256 KB). One that sends less is asked again for the rest.
    static let readChunkBytes = 64 * 1024
    /// SFTP write size per request (Citadel's own slice size).
    static let writeSliceBytes = 32_000
    /// Requests a read or write keeps in flight at once: one at a time, a transfer goes
    /// at a piece per round trip, which on Wi-Fi is most of the time it takes.
    static let requestsInFlight = 16

    let hostID: UUID
    private var client: SSHClient?
    private var sftp: SFTPClient?
    private(set) var connectedAddress: String?
    private(set) var homeDirectory: String?

    init(hostID: UUID) {
        self.hostID = hostID
    }

    var isConnected: Bool {
        client?.isConnected ?? false
    }

    // MARK: - Connecting

    /// Reads the host key at the first address that answers, without logging in.
    static func probeHostKey(addresses: [String], port: Int, username: String) async throws -> (address: String, key: String) {
        guard !addresses.isEmpty else { throw RemoteSSHError.noAddress }
        var failures: [String] = []
        for address in addresses {
            let endpoint = RemoteHost.endpoint(address, defaultPort: port)
            let check = RemoteHostKeyCheck(pinned: nil)
            let settings = clientSettings(
                endpoint: endpoint,
                authenticationMethod: { .passwordBased(username: username, password: "") },
                check: check
            )
            let started = Date()
            do {
                let client = try await SSHClient.connect(to: settings)
                try? await client.close()
            } catch {
                if check.presentedKey == nil {
                    failures.append("\(endpoint.host):\(endpoint.port) — \(describe(error, host: endpoint.host))")
                    logAttempt("remote.ssh.probe.failed", endpoint: endpoint, started: started, error: error)
                }
            }
            if let key = check.presentedKey {
                logAttempt("remote.ssh.probe.finished", endpoint: endpoint, started: started, error: nil)
                return (address, key)
            }
        }
        throw RemoteSSHError.connectFailed(failures.joined(separator: "; "))
    }

    /// Settings shared by the probe and real connections, so both negotiate the
    /// same host key algorithm. `.all` adds AES-CTR, DH group 14 and ssh-rsa on top
    /// of NIOSSH's defaults (AES-GCM, ECDH/Curve25519, Ed25519/ECDSA host keys);
    /// without them servers such as Dropbear, many NAS and routers, or sshd set to
    /// chacha20/AES-CTR ciphers only fail the handshake. The extras are appended,
    /// so a server that offers Ed25519 still pins the same key as before.
    private static func clientSettings(
        endpoint: (host: String, port: Int),
        authenticationMethod: @escaping @Sendable () -> SSHAuthenticationMethod,
        check: RemoteHostKeyCheck
    ) -> SSHClientSettings {
        var settings = SSHClientSettings(
            host: endpoint.host,
            port: endpoint.port,
            authenticationMethod: authenticationMethod,
            hostKeyValidator: .custom(check)
        )
        settings.algorithms = .all
        settings.connectTimeout = .seconds(connectTimeoutSeconds)
        return settings
    }

    /// Connects through the first address that works. Stops at once if any
    /// address presents a different host key.
    @discardableResult
    func connect(host: RemoteHost) async throws -> String {
        await close()
        guard !host.addresses.isEmpty else { throw RemoteSSHError.noAddress }
        guard let pinned = host.pinnedHostKey else { throw RemoteSSHError.hostKeyNotTrusted }
        let makeAuth = try Self.authenticationFactory(for: host)

        var failures: [String] = []
        for address in host.addresses {
            let endpoint = RemoteHost.endpoint(address, defaultPort: host.port)
            let check = RemoteHostKeyCheck(pinned: pinned)
            let settings = Self.clientSettings(endpoint: endpoint, authenticationMethod: makeAuth, check: check)
            let started = Date()
            do {
                let client = try await SSHClient.connect(to: settings)
                self.client = client
                self.connectedAddress = address
                self.homeDirectory = try? await sftpClient().getRealPath(atPath: ".")
                Self.logAttempt("remote.ssh.connect.finished", endpoint: endpoint, started: started, error: nil)
                return address
            } catch {
                Self.logAttempt("remote.ssh.connect.failed", endpoint: endpoint, started: started, error: error)
                if check.didMismatch, let presented = check.presentedKey {
                    throw RemoteSSHError.hostKeyMismatch(expected: pinned, presented: presented)
                }
                if Self.isAuthenticationFailure(error) {
                    throw RemoteSSHError.authenticationFailed(Self.describe(error))
                }
                failures.append("\(endpoint.host):\(endpoint.port) — \(Self.describe(error, host: endpoint.host))")
            }
        }
        throw RemoteSSHError.connectFailed(failures.joined(separator: "; "))
    }

    func close() async {
        if let sftp {
            try? await sftp.close()
        }
        if let client {
            try? await client.close()
        }
        sftp = nil
        client = nil
        connectedAddress = nil
    }

    /// Cheap round trip used as a heartbeat.
    func ping() async throws {
        _ = try await sftpClient().getRealPath(atPath: ".")
    }

    private static func authenticationFactory(for host: RemoteHost) throws -> @Sendable () -> SSHAuthenticationMethod {
        let username = host.username
        switch host.authMethod {
            case .key:
                let key = try RemoteSSHIdentity.privateKey()
                return { .ed25519(username: username, privateKey: key) }
            case .password:
                guard let password = RemoteHostStore.password(for: host.id) else {
                    throw RemoteSSHError.missingPassword
                }
                return { .passwordBased(username: username, password: password) }
        }
    }

    private static func isAuthenticationFailure(_ error: Error) -> Bool {
        if let error = error as? SSHClientError {
            switch error {
                case .allAuthenticationOptionsFailed,
                        .unsupportedPasswordAuthentication,
                        .unsupportedPrivateKeyAuthentication,
                        .unsupportedHostBasedAuthentication:
                    return true
                default:
                    return false
            }
        }
        return false
    }

    /// `host` is the address that was dialled; it lets an unreachable LAN address
    /// point at the Local Network permission instead of Tailscale / VPN.
    static func describe(_ error: Error, host: String? = nil) -> String {
        if let error = error as? LocalizedError, let text = error.errorDescription { return text }
        if let reason = networkReason(error, host: host) { return reason }
        if let reason = handshakeReason(error) { return reason }
        let text = String(describing: error)
        return text.count > 200 ? String(text.prefix(200)) + "…" : text
    }

    /// Like `describe`, but a file operation the server refused reads as why ("no
    /// permission") instead of a dump of the SFTP status.
    static func describeFileError(_ error: Error) -> String {
        guard let status = sftpStatus(error) else { return describe(error) }
        switch status.errorCode {
            case .permissionDenied: return String(localizable: .remoteErrorPermissionDenied)
            case .noSuchFile: return String(localizable: .remoteErrorNoSuchFile)
            default: return status.message.isEmpty ? describe(error) : status.message
        }
    }

    /// The server said there's no such file or folder.
    static func isNoSuchFile(_ error: Error) -> Bool {
        sftpStatus(error)?.errorCode == .noSuchFile
    }

    private static func sftpStatus(_ error: Error) -> SFTPMessage.Status? {
        if let status = error as? SFTPMessage.Status { return status }
        if let sftp = error as? SFTPError, case .errorStatus(let reported) = sftp { return reported }
        return nil
    }

    /// The server and NIOSSH had no cipher, key exchange or host key type in common,
    /// or what answered on the port doesn't speak SSH-2.
    static func handshakeReason(_ error: Error) -> String? {
        guard let error = error as? NIOSSHError else { return nil }
        switch error.type {
            case .keyExchangeNegotiationFailure:
                return String(localizable: .remoteNetworkNoCommonAlgorithm)
            case .unsupportedVersion, .excessiveVersionLength:
                return String(localizable: .remoteNetworkNotSSH)
            case .protocolViolation where String(describing: error).contains("version exchange"):
                return String(localizable: .remoteNetworkNotSSH)
            default:
                return nil
        }
    }

    /// Plain words for the usual connect failures. NIO wraps the socket error a few
    /// levels deep (NIOConnectionError → SingleConnectionFailure → IOError), so look
    /// through the error's fields instead of naming NIOPosix types.
    static func networkReason(_ error: Error, host: String? = nil) -> String? {
        var codes: [Int32] = []
        var timedOut = false
        var handshakeTimedOut = false
        var lookupFailed = false
        func visit(_ value: Any, label: String?, depth: Int) {
            if let io = value as? IOError { codes.append(io.errnoCode) }
            if let channel = value as? ChannelError, case .connectTimeout(let amount) = channel {
                if amount == .seconds(RemoteSSHSession.citadelLoginTimeoutSeconds) {
                    handshakeTimedOut = true
                } else {
                    timedOut = true
                }
            }
            let mirror = Mirror(reflecting: value)
            // NIOConnectionError.dnsAError / dnsAAAAError are optionals; set means the lookup failed.
            if let label, label.hasPrefix("dns"), mirror.displayStyle == .optional, !mirror.children.isEmpty {
                lookupFailed = true
            }
            guard depth < 5 else { return }
            for child in mirror.children {
                visit(child.value, label: child.label, depth: depth + 1)
            }
        }
        visit(error, label: nil, depth: 0)

        if codes.contains(ECONNREFUSED) {
            return String(localizable: .remoteNetworkRefused)
        }
        if lookupFailed, codes.isEmpty {
            return String(localizable: .remoteNetworkUnknownHost)
        }
        // The port answered but no SSH login finished in time: not an SSH port
        // (HTTP, a proxy, a Cloudflare tunnel), a very slow link, or sshd stuck on
        // reverse DNS (UseDNS) before it replies.
        if handshakeTimedOut, codes.isEmpty, !timedOut {
            return String(localizable: .remoteNetworkHandshakeTimedOut)
        }
        let unreachable = codes.contains(where: { [EHOSTUNREACH, ENETUNREACH, EHOSTDOWN, ENETDOWN].contains($0) })
        // iOS refuses LAN connections without the Local Network permission; the socket
        // then fails with "no route to host" or never answers.
        let connectTimedOut = timedOut || handshakeTimedOut || codes.contains(ETIMEDOUT)
        if unreachable || connectTimedOut, let host, isLocalNetworkAddress(host) {
            return String(localizable: .remoteNetworkLocalNetworkPermission)
        }
        if connectTimedOut {
            return String(localizable: .remoteNetworkTimedOut)
        }
        if unreachable {
            return String(localizable: .remoteNetworkUnreachable)
        }
        return nil
    }

    /// Private IPv4 ranges, link-local, unique-local IPv6 and `.local` names: the
    /// addresses iOS's Local Network permission covers. Tailscale (100.64/10, fd7a:115c:a1e0::/48) is not.
    static func isLocalNetworkAddress(_ host: String) -> Bool {
        let lower = host.lowercased()
        if lower.hasSuffix(".local") { return true }
        if lower.contains(":") {
            if lower.hasPrefix("fd7a:115c:a1e0:") { return false } // Tailscale
            return lower.hasPrefix("fe80:") || lower.hasPrefix("fc") || lower.hasPrefix("fd")
        }
        let parts = lower.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else { return false }
        switch (parts[0], parts[1]) {
            case (10, _), (192, 168), (169, 254): return true
            case (172, 16...31): return true
            default: return false
        }
    }

    /// One line per dial in the temporary diagnostics log (workbench sidebar › 设置), so a
    /// failing address can be looked at after the fact.
    private static func logAttempt(_ event: String, endpoint: (host: String, port: Int), started: Date, error: Error?) {
        #if DEBUG || TEMP_DIAGNOSTICS
        var metrics = [
            "host": endpoint.host,
            "port": String(endpoint.port),
            "durationMs": String(Int(Date().timeIntervalSince(started) * 1000)),
        ]
        if let error {
            metrics["reason"] = describe(error, host: endpoint.host)
            metrics["error"] = String(String(describing: error).prefix(500))
        }
        DiagnosticLogStore.shared.event(event, category: "remote", metrics: metrics)
        #endif
    }

    // MARK: - Commands

    /// Runs a command through the user's login shell. A non-zero exit code is a
    /// result, not an error.
    func run(_ command: String, timeoutSeconds: Int, maxOutputBytes: Int = 256 * 1024) async throws -> RemoteCommandResult {
        guard let client, client.isConnected else { throw RemoteSSHError.notConnected }
        let started = Date()
        let timeout = max(1, timeoutSeconds)
        let result: RemoteCommandResult? = try await withThrowingTaskGroup(of: RemoteCommandResult?.self) { group in
            group.addTask {
                var stdout = Data()
                var stderr = Data()
                var truncated = false
                var exitCode = 0
                do {
                    let stream = try await client.executeCommandStream(command)
                    for try await chunk in stream {
                        switch chunk {
                            case .stdout(let buffer):
                                if stdout.count + buffer.readableBytes <= maxOutputBytes {
                                    stdout.append(contentsOf: buffer.readableBytesView)
                                } else {
                                    truncated = true
                                }
                            case .stderr(let buffer):
                                if stderr.count + buffer.readableBytes <= maxOutputBytes {
                                    stderr.append(contentsOf: buffer.readableBytesView)
                                } else {
                                    truncated = true
                                }
                        }
                    }
                } catch let failed as SSHClient.CommandFailed {
                    exitCode = failed.exitCode
                }
                return RemoteCommandResult(
                    stdout: String(decoding: stdout, as: UTF8.self),
                    stderr: String(decoding: stderr, as: UTF8.self),
                    exitCode: exitCode,
                    truncated: truncated,
                    duration: Date().timeIntervalSince(started)
                )
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout) * 1_000_000_000)
                return nil
            }
            let first = try await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard let result else { throw RemoteSSHError.commandTimedOut(timeout) }
        return result
    }

    /// Appends the iPad's public key to ~/.ssh/authorized_keys unless it is there.
    func installAuthorizedKey(_ publicKey: String) async throws {
        let key = Self.shellQuote(publicKey)
        let script = """
        umask 077; mkdir -p "$HOME/.ssh" && touch "$HOME/.ssh/authorized_keys" && \
        (grep -qxF \(key) "$HOME/.ssh/authorized_keys" || printf '%s\\n' \(key) >> "$HOME/.ssh/authorized_keys")
        """
        let result = try await run(script, timeoutSeconds: 20)
        guard result.exitCode == 0 else {
            throw RemoteSSHError.connectFailed(result.stderr.isEmpty ? "exit \(result.exitCode)" : result.stderr)
        }
    }

    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - SFTP

    private func sftpClient() async throws -> SFTPClient {
        if let sftp, sftp.isActive { return sftp }
        guard let client, client.isConnected else { throw RemoteSSHError.notConnected }
        let opened = try await client.openSFTP()
        sftp = opened
        return opened
    }

    func list(_ path: String) async throws -> [RemoteFileEntry] {
        let sftp = try await sftpClient()
        let names = try await sftp.listDirectory(atPath: path)
        var entries: [RemoteFileEntry] = []
        for component in names.flatMap(\.components) {
            let name = component.filename
            guard name != ".", name != ".." else { continue }
            let childPath = Self.join(path, name)
            var entry = Self.entry(name: name, path: childPath, attributes: component.attributes)
            if entry.isSymlink, let target = try? await sftp.getAttributes(at: childPath) {
                let resolved = Self.entry(name: name, path: childPath, attributes: target)
                entry.isDirectory = resolved.isDirectory
                entry.size = resolved.size
            }
            entries.append(entry)
        }
        return entries.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    func stat(_ path: String) async throws -> RemoteFileEntry {
        let attributes = try await sftpClient().getAttributes(at: path)
        let name = path.split(separator: "/").last.map(String.init) ?? "/"
        return Self.entry(name: name, path: path, attributes: attributes)
    }

    /// Up to `length` bytes from `offset`, asked for in pieces several at a time; less
    /// only at the end of the file.
    func read(_ path: String, offset: Int64 = 0, length: Int) async throws -> Data {
        let file = try await sftpClient().openFile(filePath: path, flags: .read)
        let start = UInt64(max(0, offset))
        let pieces = Self.pieces(length: length, size: Self.readChunkBytes)
        var received: [Int: ByteBuffer] = [:]
        do {
            try await withThrowingTaskGroup(of: (Int, ByteBuffer).self) { group in
                var next = 0
                func send() {
                    guard next < pieces.count else { return }
                    let index = next
                    let piece = pieces[index]
                    group.addTask { (index, try await Self.readFully(file, from: start + UInt64(piece.lowerBound), count: piece.count)) }
                    next += 1
                }
                for _ in 0..<Self.requestsInFlight { send() }
                for try await (index, buffer) in group {
                    received[index] = buffer
                    send()
                }
            }
        } catch {
            try? await file.close()
            throw error
        }
        try? await file.close()
        var result = Data()
        result.reserveCapacity(length)
        for (index, piece) in pieces.enumerated() {
            guard let buffer = received[index] else { break }
            result.append(contentsOf: buffer.readableBytesView)
            if buffer.readableBytes < piece.count { break }
        }
        return result
    }

    /// `count` bytes from `offset`, asking again for what a reply left out; less only at
    /// the end of the file.
    private static func readFully(_ file: SFTPFile, from offset: UInt64, count: Int) async throws -> ByteBuffer {
        var buffer = ByteBuffer()
        while buffer.readableBytes < count {
            var chunk = try await file.read(from: offset + UInt64(buffer.readableBytes), length: UInt32(count - buffer.readableBytes))
            if chunk.readableBytes == 0 { break }
            buffer.writeBuffer(&chunk)
        }
        return buffer
    }

    /// `length` bytes cut into consecutive ranges of at most `size`.
    nonisolated static func pieces(length: Int, size: Int) -> [Range<Int>] {
        stride(from: 0, to: max(0, length), by: size).map { $0 ..< min($0 + size, length) }
    }

    func write(_ path: String, data: Data, append: Bool) async throws {
        let flags: SFTPOpenFileFlags = append ? [.write, .create, .append] : [.write, .create, .truncate]
        let file = try await sftpClient().openFile(filePath: path, flags: flags)
        do {
            var offset: UInt64 = 0
            if append {
                offset = (try? await file.readAttributes().size) ?? 0
            }
            try await file.write(ByteBuffer(bytes: data), at: offset)
        } catch {
            try? await file.close()
            throw error
        }
        try? await file.close()
    }

    /// Writes `data` at `offset`, making the file if needed and keeping what's there:
    /// an upload sends a file in pieces, and after a break carries on where it stopped.
    func write(_ path: String, data: Data, at offset: Int64) async throws {
        let file = try await sftpClient().openFile(filePath: path, flags: [.write, .create])
        let start = UInt64(max(0, offset))
        let pieces = Self.pieces(length: data.count, size: Self.writeSliceBytes)
        do {
            // Several pieces in flight at once; each lands at its own offset.
            try await withThrowingTaskGroup(of: Void.self) { group in
                var next = 0
                func send() {
                    guard next < pieces.count else { return }
                    let piece = pieces[next]
                    let slice = ByteBuffer(bytes: data[data.startIndex + piece.lowerBound ..< data.startIndex + piece.upperBound])
                    group.addTask { try await file.write(slice, at: start + UInt64(piece.lowerBound)) }
                    next += 1
                }
                for _ in 0..<Self.requestsInFlight { send() }
                for try await _ in group { send() }
            }
        } catch {
            try? await file.close()
            throw error
        }
        try? await file.close()
    }

    func makeDirectory(_ path: String, recursive: Bool) async throws {
        let sftp = try await sftpClient()
        guard recursive else {
            try await sftp.createDirectory(atPath: path)
            return
        }
        var current = path.hasPrefix("/") ? "" : "."
        for part in path.split(separator: "/") {
            current += "/" + part
            if (try? await sftp.getAttributes(at: current)) == nil {
                try await sftp.createDirectory(atPath: current)
            }
        }
    }

    func remove(_ path: String, recursive: Bool) async throws {
        let sftp = try await sftpClient()
        let info = try await stat(path)
        if info.isDirectory, !info.isSymlink {
            if recursive {
                for child in try await list(path) {
                    try await remove(child.path, recursive: true)
                }
            }
            try await sftp.rmdir(at: path)
        } else {
            try await sftp.remove(at: path)
        }
    }

    func move(_ source: String, to destination: String) async throws {
        try await sftpClient().rename(at: source, to: destination)
    }

    // MARK: - Helpers

    static func join(_ directory: String, _ name: String) -> String {
        if directory.hasSuffix("/") { return directory + name }
        return directory + "/" + name
    }

    private static func entry(name: String, path: String, attributes: SFTPFileAttributes) -> RemoteFileEntry {
        let mode = attributes.permissions ?? 0
        let type = mode & 0o170000
        return RemoteFileEntry(
            name: name,
            path: path,
            isDirectory: type == 0o040000,
            isSymlink: type == 0o120000,
            size: Int64(attributes.size ?? 0),
            modified: attributes.accessModificationTime?.modificationTime,
            permissions: attributes.permissions
        )
    }
}

// MARK: - Interactive shell

extension RemoteSSHSession {
    /// Opens the user's login shell on a pseudo-terminal for the workbench terminal.
    /// `perform` gets the shell's output and a writer for keystrokes and window
    /// size; the channel closes when it returns.
    func withShell(
        columns: Int,
        rows: Int,
        perform: @escaping @Sendable (TTYOutput, TTYStdinWriter) async throws -> Void
    ) async throws {
        guard let client, client.isConnected else { throw RemoteSSHError.notConnected }
        let request = SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: true,
            term: "xterm-256color",
            terminalCharacterWidth: max(columns, 20),
            terminalRowHeight: max(rows, 5),
            terminalPixelWidth: 0,
            terminalPixelHeight: 0,
            terminalModes: SSHTerminalModes([:])
        )
        try await client.withPTY(request, perform: perform)
    }
}

// MARK: - Direct TCP/IP

/// One forwarded connection through the SSH session.
struct RemoteDirectTCPIPLink: @unchecked Sendable {
    fileprivate let channel: Channel

    func write(_ data: Data) {
        var buffer = channel.allocator.buffer(capacity: data.count)
        buffer.writeBytes(data)
        channel.writeAndFlush(buffer, promise: nil)
    }

    func close() {
        channel.close(promise: nil)
    }
}

private final class DirectTCPIPInbound: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let onData: @Sendable (Data) -> Void
    private let onClose: @Sendable () -> Void

    init(onData: @escaping @Sendable (Data) -> Void, onClose: @escaping @Sendable () -> Void) {
        self.onData = onData
        self.onClose = onClose
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        if let bytes = buffer.readBytes(length: buffer.readableBytes) { onData(Data(bytes)) }
    }

    func channelInactive(context: ChannelHandlerContext) {
        onClose()
        context.fireChannelInactive()
    }
}

extension RemoteSSHSession {
    /// Opens a connection to a port on the server's loopback through this session.
    func openDirectTCPIP(
        port: Int,
        onData: @escaping @Sendable (Data) -> Void,
        onClose: @escaping @Sendable () -> Void
    ) async throws -> RemoteDirectTCPIPLink {
        guard let client, client.isConnected else { throw RemoteSSHError.notConnected }
        let settings = SSHChannelType.DirectTCPIP(
            targetHost: "127.0.0.1",
            targetPort: port,
            originatorAddress: try SocketAddress(ipAddress: "127.0.0.1", port: 0)
        )
        let channel = try await client.createDirectTCPIPChannel(using: settings) { channel in
            channel.pipeline.addHandler(DirectTCPIPInbound(onData: onData, onClose: onClose))
        }
        return RemoteDirectTCPIPLink(channel: channel)
    }
}
