//
//  RemoteSSHIdentity.swift
//  ExcalidrawZ
//
//  iPad 自己的 SSH 身份:第一次用到时在本机生成一把 Ed25519 私钥,存进钥匙串,
//  不同步、不导出。公钥按 OpenSSH 格式给用户复制到服务器的 authorized_keys。
//

import Foundation
import CryptoKit
import Security

enum RemoteSSHIdentity {
    static let comment = "excalidrawz@ipad"

    private static let store = KeychainPasswordStore(
        service: "com.meng.ExcalidrawZ.ssh-identity",
        account: "ed25519"
    )
    private static let lock = NSLock()

    /// Loads the key, creating it on first use.
    static func privateKey() throws -> Curve25519.Signing.PrivateKey {
        lock.lock()
        defer { lock.unlock() }
        if let encoded = store.read(), let raw = Data(base64Encoded: encoded) {
            return try Curve25519.Signing.PrivateKey(rawRepresentation: raw)
        }
        let key = Curve25519.Signing.PrivateKey()
        let status = store.save(key.rawRepresentation.base64EncodedString())
        guard status == errSecSuccess else { throw RemoteSSHError.keychain(status) }
        return key
    }

    /// "ssh-ed25519 AAAA… excalidrawz@ipad"
    static func openSSHPublicKey() throws -> String {
        let raw = try privateKey().publicKey.rawRepresentation
        var blob = Data()
        appendSSHString(Data("ssh-ed25519".utf8), to: &blob)
        appendSSHString(raw, to: &blob)
        return "ssh-ed25519 \(blob.base64EncodedString()) \(comment)"
    }

    /// "SHA256:…" like `ssh-keygen -lf`, for any OpenSSH public key line.
    static func fingerprint(ofOpenSSHKey key: String) -> String? {
        let parts = key.split(separator: " ")
        guard parts.count >= 2, let blob = Data(base64Encoded: String(parts[1])) else { return nil }
        var encoded = Data(SHA256.hash(data: blob)).base64EncodedString()
        while encoded.hasSuffix("=") { encoded.removeLast() }
        return "SHA256:" + encoded
    }

    /// "ED25519", "ECDSA", "RSA"… for display next to a fingerprint.
    static func keyTypeLabel(ofOpenSSHKey key: String) -> String {
        let type = key.split(separator: " ").first.map(String.init) ?? ""
        if type.contains("ed25519") { return "ED25519" }
        if type.contains("ecdsa") { return "ECDSA" }
        if type.contains("rsa") { return "RSA" }
        return type.uppercased()
    }

    /// Type and base64 only, so comments never affect comparisons.
    static func normalized(_ key: String) -> String {
        key.split(separator: " ").prefix(2).joined(separator: " ")
    }

    private static func appendSSHString(_ bytes: Data, to blob: inout Data) {
        let length = UInt32(bytes.count)
        blob.append(UInt8((length >> 24) & 0xFF))
        blob.append(UInt8((length >> 16) & 0xFF))
        blob.append(UInt8((length >> 8) & 0xFF))
        blob.append(UInt8(length & 0xFF))
        blob.append(bytes)
    }
}

enum RemoteSSHError: LocalizedError, Equatable {
    case keychain(OSStatus)
    case noAddress
    case hostKeyNotTrusted
    case hostKeyMismatch(expected: String, presented: String)
    case authenticationFailed(String)
    case connectFailed(String)
    case notConnected
    case commandTimedOut(Int)
    case missingPassword
    case hostKeyUnavailable

    var errorDescription: String? {
        switch self {
            case .keychain(let status):
                return String(localizable: .remoteErrorKeychain(String(status)))
            case .noAddress:
                return String(localizable: .remoteErrorNoAddress)
            case .hostKeyNotTrusted:
                return String(localizable: .remoteErrorHostKeyNotTrusted)
            case .hostKeyMismatch(let expected, let presented):
                return String(localizable: .remoteErrorHostKeyMismatch(
                    RemoteSSHIdentity.fingerprint(ofOpenSSHKey: expected) ?? "?",
                    RemoteSSHIdentity.fingerprint(ofOpenSSHKey: presented) ?? "?"
                ))
            case .authenticationFailed(let detail):
                return String(localizable: .remoteErrorAuthenticationFailed(detail))
            case .connectFailed(let detail):
                return String(localizable: .remoteErrorConnectFailed(detail))
            case .notConnected:
                return String(localizable: .remoteErrorNotConnected)
            case .commandTimedOut(let seconds):
                return String(localizable: .remoteErrorCommandTimedOut(String(seconds)))
            case .missingPassword:
                return String(localizable: .remoteErrorMissingPassword)
            case .hostKeyUnavailable:
                return String(localizable: .remoteErrorHostKeyUnavailable)
        }
    }
}
