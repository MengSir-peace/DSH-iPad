import XCTest
import NIOCore
@testable import ExcalidrawZ

final class RemoteWorkbenchTests: XCTestCase {
    // MARK: - Connect errors in plain words

    private struct Wrapped: Error {
        let underlying: Error
    }

    private struct FakeConnectionError: Error {
        let dnsAError: Error?
        let dnsAAAAError: Error?
        let connectionErrors: [Error]
    }

    func testNetworkReasonFindsNestedSocketErrors() {
        let refused = Wrapped(underlying: IOError(errnoCode: ECONNREFUSED, reason: "connect"))
        XCTAssertEqual(RemoteSSHSession.networkReason(refused), String(localizable: .remoteNetworkRefused))

        let unreachable = FakeConnectionError(dnsAError: nil, dnsAAAAError: nil, connectionErrors: [IOError(errnoCode: EHOSTUNREACH, reason: "connect")])
        XCTAssertEqual(RemoteSSHSession.networkReason(unreachable), String(localizable: .remoteNetworkUnreachable))

        XCTAssertEqual(
            RemoteSSHSession.networkReason(ChannelError.connectTimeout(.seconds(RemoteSSHSession.connectTimeoutSeconds))),
            String(localizable: .remoteNetworkTimedOut)
        )
    }

    func testNetworkReasonTellsHandshakeTimeoutFromConnectTimeout() {
        let login = ChannelError.connectTimeout(.seconds(RemoteSSHSession.citadelLoginTimeoutSeconds))
        XCTAssertEqual(RemoteSSHSession.networkReason(login, host: "example.com"), String(localizable: .remoteNetworkHandshakeTimedOut))
    }

    func testNetworkReasonPointsLANFailuresAtLocalNetworkPermission() {
        let unreachable = Wrapped(underlying: IOError(errnoCode: EHOSTUNREACH, reason: "connect"))
        XCTAssertEqual(RemoteSSHSession.networkReason(unreachable, host: "192.168.1.20"), String(localizable: .remoteNetworkLocalNetworkPermission))
        XCTAssertEqual(RemoteSSHSession.networkReason(unreachable, host: "100.101.102.103"), String(localizable: .remoteNetworkUnreachable))
        XCTAssertEqual(RemoteSSHSession.networkReason(unreachable), String(localizable: .remoteNetworkUnreachable))

        for host in ["10.0.0.5", "172.16.0.1", "172.31.255.1", "192.168.0.1", "169.254.1.1", "mac-mini.local", "fe80::1", "fd00::1"] {
            XCTAssertTrue(RemoteSSHSession.isLocalNetworkAddress(host), host)
        }
        for host in ["172.32.0.1", "100.64.0.1", "203.0.113.8", "example.com", "2001:db8::1", "fd7a:115c:a1e0::1"] {
            XCTAssertFalse(RemoteSSHSession.isLocalNetworkAddress(host), host)
        }
    }

    // MARK: - Addresses

    func testParseAddressesAcceptsWhatPeoplePaste() {
        XCTAssertEqual(RemoteHost.parseAddresses("192.0.2.20, host.example.com\n198.51.100.3"), ["192.0.2.20", "host.example.com", "198.51.100.3"])
        XCTAssertEqual(RemoteHost.parseAddresses("root@example.com"), ["example.com"])
        XCTAssertEqual(RemoteHost.parseAddresses("example.com:2222"), ["example.com:2222"])
        XCTAssertEqual(RemoteHost.parseAddresses("ssh://me@example.com:2200/"), ["example.com:2200"])
        XCTAssertEqual(RemoteHost.parseAddresses("ssh -p 2222 me@example.com"), ["example.com:2222"])
        XCTAssertEqual(RemoteHost.parseAddresses("ssh me@example.com -p 2222 -i ~/.ssh/id_ed25519"), ["example.com:2222"])
        XCTAssertEqual(RemoteHost.parseAddresses("fe80::1, [fd00::2]:2222"), ["fe80::1", "[fd00::2]:2222"])
        XCTAssertEqual(RemoteHost.parseAddresses("a.example.com, A.example.com"), ["a.example.com"])

        XCTAssertEqual(RemoteHost.parseUsername("ssh -p 2222 me@example.com"), "me")
        XCTAssertEqual(RemoteHost.parseUsername("ssh -l admin example.com"), "admin")
        XCTAssertNil(RemoteHost.parseUsername("example.com"))
    }

    func testEndpointUsesPerAddressPortAndIgnoresOldUserPrefix() {
        func check(_ address: String, _ defaultPort: Int, _ host: String, _ port: Int, line: UInt = #line) {
            let endpoint = RemoteHost.endpoint(address, defaultPort: defaultPort)
            XCTAssertEqual(endpoint.host, host, line: line)
            XCTAssertEqual(endpoint.port, port, line: line)
        }
        check("example.com", 22, "example.com", 22)
        check("example.com:2222", 22, "example.com", 2222)
        check("root@example.com", 2200, "example.com", 2200)
        check("[fd00::2]:2222", 22, "fd00::2", 2222)
        check("fe80::1", 22, "fe80::1", 22)

        let host = RemoteHost(name: "lab", username: "me", port: 22, addresses: ["example.com:2222", "fd00::2"], authMethod: .key)
        XCTAssertEqual(host.sshCommands, ["ssh -p 2222 me@example.com", "ssh me@[fd00::2]"])
        XCTAssertEqual(host.displayAddress, "me@example.com:2222")
    }

    func testNetworkReasonTellsFailedLookupsApart() {
        let lookup = FakeConnectionError(dnsAError: Wrapped(underlying: CocoaError(.fileNoSuchFile)), dnsAAAAError: nil, connectionErrors: [])
        XCTAssertEqual(RemoteSSHSession.networkReason(lookup), String(localizable: .remoteNetworkUnknownHost))
        // Unset lookup fields must not read as a lookup failure.
        let neither = FakeConnectionError(dnsAError: nil, dnsAAAAError: nil, connectionErrors: [])
        XCTAssertNil(RemoteSSHSession.networkReason(neither))
    }

    // MARK: - Layout

    #if os(iOS)
    func testDockedAgentWidthLeavesRoomInNarrowWindows() {
        XCTAssertEqual(RemoteWorkbenchView.dockedAgentWidth(forWindowWidth: 1376), 380)
        XCTAssertEqual(RemoteWorkbenchView.dockedAgentWidth(forWindowWidth: 1032), 330)
        XCTAssertEqual(RemoteWorkbenchView.dockedAgentWidth(forWindowWidth: 700), 300)
    }
    #endif
}
