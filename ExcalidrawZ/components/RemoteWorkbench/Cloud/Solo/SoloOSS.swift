//
//  SoloOSS.swift
//  ExcalidrawZ
//
//  The person's own OSS bucket, signed here with their key (signature V1): a drive kept there with
//  no control plane in between. The sandbox's side is relay-core/lib/oss.mjs; the two must sign
//  alike (SoloOSSTests checks a vector from the Node side).
//

#if os(iOS)
import CryptoKit
import Foundation

struct SoloCredentials: Codable, Equatable, Sendable {
    var accessKeyId: String
    var accessKeySecret: String
    var securityToken: String?
    /// Temporary credentials only: when they stop working, in ms.
    var expiration: Double?
}

enum SoloOSSError: Error, Equatable, LocalizedError {
    /// Written with `create` and somebody was first.
    case exists
    case http(Int, code: String)

    var errorDescription: String? {
        switch self {
            case .exists: return String(localizable: .soloOSSRefused("FileAlreadyExists"))
            case .http(let status, let code): return String(localizable: .soloOSSRefused(code.isEmpty ? String(status) : "\(status) \(code)"))
        }
    }
}

struct SoloBucket: Sendable {
    let bucket: String
    let region: String
    let credentials: SoloCredentials
    /// Tests: a plain HTTP server standing in for the bucket's host.
    var endpoint: URL?

    nonisolated(unsafe) static var session = URLSession.shared

    struct Listed: Equatable, Sendable {
        var key: String
        var etag: String
    }

    // MARK: Signing

    /// Verb, Content-MD5 (unused), Content-Type, Date (or Expires), the x-oss- headers in order, then the resource.
    nonisolated static func stringToSign(method: String, type: String = "", date: String, ossHeaders: [String: String] = [:], bucket: String, key: String, subresources: [String: String] = [:]) -> String {
        let headers = ossHeaders
            .map { ($0.key.lowercased(), $0.value.trimmingCharacters(in: .whitespaces)) }
            .sorted { $0.0.utf8.lexicographicallyPrecedes($1.0.utf8) }
            .map { "\($0.0):\($0.1)\n" }
            .joined()
        let sub = subresources.keys.sorted().map { subresources[$0]!.isEmpty ? $0 : "\($0)=\(subresources[$0]!)" }.joined(separator: "&")
        return "\(method)\n\n\(type)\n\(date)\n\(headers)/\(bucket)/\(key)" + (sub.isEmpty ? "" : "?\(sub)")
    }

    nonisolated static func sign(_ secret: String, _ text: String) -> String {
        Data(HMAC<Insecure.SHA1>.authenticationCode(for: Data(text.utf8), using: SymmetricKey(data: Data(secret.utf8)))).base64EncodedString()
    }

    /// As JavaScript's encodeURIComponent, which the sandbox's side uses for the same keys.
    nonisolated static func component(_ text: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.!~*'()")
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
    }

    /// RFC 3986 for query values: what the signature and token need.
    nonisolated static func queryValue(_ text: String) -> String {
        var allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        allowed.insert(charactersIn: "-_.~")
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
    }

    nonisolated static func httpDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.string(from: date)
    }

    func origin(internal inside: Bool = false) -> String {
        if let endpoint { return endpoint.absoluteString.hasSuffix("/") ? String(endpoint.absoluteString.dropLast()) : endpoint.absoluteString }
        return "https://\(bucket).oss-\(region)\(inside ? "-internal" : "").aliyuncs.com"
    }

    private func url(_ key: String, query: [(String, String)] = [], internal inside: Bool = false) -> URL {
        let path = key.split(separator: "/", omittingEmptySubsequences: false).map { Self.component(String($0)) }.joined(separator: "/")
        let search = query.isEmpty ? "" : "?" + query.map { "\($0.0)=\(Self.queryValue($0.1))" }.joined(separator: "&")
        return URL(string: "\(origin(internal: inside))/\(path)\(search)")!
    }

    private func signed(_ method: String, _ key: String, type: String = "", headers: [String: String] = [:], query: [(String, String)] = []) -> URLRequest {
        var ossHeaders = headers
        if let token = credentials.securityToken { ossHeaders["x-oss-security-token"] = token }
        let date = Self.httpDate(Date())
        let signature = Self.sign(credentials.accessKeySecret, Self.stringToSign(method: method, type: type, date: date, ossHeaders: ossHeaders, bucket: bucket, key: key))
        var request = URLRequest(url: url(key, query: query))
        request.httpMethod = method
        request.timeoutInterval = 60
        request.setValue(date, forHTTPHeaderField: "Date")
        request.setValue("OSS \(credentials.accessKeyId):\(signature)", forHTTPHeaderField: "Authorization")
        for (name, value) in ossHeaders { request.setValue(value, forHTTPHeaderField: name) }
        if !type.isEmpty { request.setValue(type, forHTTPHeaderField: "Content-Type") }
        return request
    }

    private func check(_ data: Data, _ response: URLResponse, allowMissing: Bool = true) throws -> Int {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 404, allowMissing { return status }
        guard (200..<300).contains(status) else {
            let text = String(decoding: data, as: UTF8.self)
            let code = Self.tags("Code", in: text).first ?? ""
            if status == 409, code == "FileAlreadyExists" { throw SoloOSSError.exists }
            throw SoloOSSError.http(status, code: code)
        }
        return status
    }

    // MARK: Objects

    /// The object's bytes, or nil when there is none.
    func get(_ key: String) async throws -> Data? {
        let (data, response) = try await Self.session.data(for: signed("GET", key))
        return try check(data, response) == 404 ? nil : data
    }

    func getJSON(_ key: String) async throws -> [String: Any]? {
        guard let data = try await get(key) else { return nil }
        return try JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    func has(_ key: String) async throws -> Bool {
        let (data, response) = try await Self.session.data(for: signed("HEAD", key))
        return try check(data, response) != 404
    }

    /// With `create` the object is only written if there is none: the first writer of a key is the only one.
    func put(_ key: String, _ body: Data, type: String = "application/octet-stream", create: Bool = false) async throws {
        var request = signed("PUT", key, type: type, headers: create ? ["x-oss-forbid-overwrite": "true"] : [:])
        request.httpBody = body
        let (data, response) = try await Self.session.data(for: request)
        _ = try check(data, response, allowMissing: false)
    }

    func putJSON(_ key: String, _ value: Any, create: Bool = false) async throws {
        try await put(key, try JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes]), type: "application/json", create: create)
    }

    /// A large file straight from disk.
    func put(_ key: String, file: URL) async throws {
        var request = signed("PUT", key, type: "application/octet-stream")
        request.timeoutInterval = 600
        let (data, response) = try await Self.session.upload(for: request, fromFile: file)
        _ = try check(data, response, allowMissing: false)
    }

    func delete(_ key: String) async throws {
        let (data, response) = try await Self.session.data(for: signed("DELETE", key))
        _ = try check(data, response)
    }

    /// Keys under `prefix` after `marker`, in order. ListObjects (V1): its parameters aren't
    /// sub-resources, so the request is signed for the bucket itself.
    func list(_ prefix: String, marker: String? = nil, limit: Int = .max) async throws -> [Listed] {
        var found: [Listed] = []
        var next = marker
        while found.count < limit {
            var query = [("prefix", prefix), ("max-keys", String(min(1000, limit - found.count)))]
            if let next { query.append(("marker", next)) }
            let (data, response) = try await Self.session.data(for: signed("GET", "", query: query))
            _ = try check(data, response, allowMissing: false)
            let text = String(decoding: data, as: UTF8.self)
            let before = found.count
            for contents in Self.tags("Contents", in: text) {
                guard let key = Self.tags("Key", in: contents).first else { continue }
                found.append(Listed(key: key, etag: Self.tags("ETag", in: contents).first ?? ""))
            }
            guard text.contains("<IsTruncated>true</IsTruncated>"), found.count > before else { break }
            next = Self.tags("NextMarker", in: text).first ?? found.last?.key
        }
        return found
    }

    /// A URL anyone holding it can use for a while: what the sandbox's boot downloads with curl.
    func presign(_ method: String, _ key: String, internal inside: Bool = true, type: String = "", seconds: Int = 3600) -> URL {
        let expires = String(Int(Date().timeIntervalSince1970) + seconds)
        var sub: [String: String] = [:]
        if let token = credentials.securityToken { sub["security-token"] = token }
        let signature = Self.sign(credentials.accessKeySecret, Self.stringToSign(method: method, type: type, date: expires, bucket: bucket, key: key, subresources: sub))
        var query = [("OSSAccessKeyId", credentials.accessKeyId), ("Expires", expires), ("Signature", signature)]
        if let token = credentials.securityToken { query.append(("security-token", token)) }
        return url(key, query: query, internal: inside)
    }

    // MARK: XML

    /// The text of each `<tag>…</tag>`, entities undone. OSS's listings are flat enough for this.
    nonisolated static func tags(_ tag: String, in text: String) -> [String] {
        var values: [String] = []
        var rest = text[...]
        while let open = rest.range(of: "<\(tag)>"), let close = rest.range(of: "</\(tag)>", range: open.upperBound..<rest.endIndex) {
            let value = String(rest[open.upperBound..<close.lowerBound])
                .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
                .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&apos;", with: "'")
                .replacingOccurrences(of: "&amp;", with: "&")
            values.append(value)
            rest = rest[close.upperBound...]
        }
        return values
    }
}

/// Temporary credentials for a sandbox, limited to the drive's prefix: what goes into it instead of
/// the person's own key, when they gave a role for it (RAM role ARN).
enum SoloSTS {
    nonisolated(unsafe) static var session = URLSession.shared

    static func assumeRole(_ key: SoloCredentials, roleArn: String, bucket: String, prefix: String, seconds: Int = 12 * 3600) async throws -> SoloCredentials {
        let policy: [String: Any] = [
            "Version": "1",
            "Statement": [
                ["Effect": "Allow", "Action": ["oss:GetObject", "oss:PutObject", "oss:DeleteObject"], "Resource": ["acs:oss:*:*:\(bucket)/\(prefix)/*"]],
                ["Effect": "Allow", "Action": ["oss:ListObjects"], "Resource": ["acs:oss:*:*:\(bucket)"], "Condition": ["StringLike": ["oss:Prefix": ["\(prefix)/*"]]]],
            ],
        ]
        let timestamp = ISO8601DateFormatter().string(from: Date())
        var params: [String: String] = [
            "Action": "AssumeRole", "Version": "2015-04-01", "Format": "JSON",
            "RoleArn": roleArn, "RoleSessionName": "excalidrawz-solo", "DurationSeconds": String(seconds),
            "Policy": String(decoding: try JSONSerialization.data(withJSONObject: policy, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self),
            "AccessKeyId": key.accessKeyId, "SignatureMethod": "HMAC-SHA1", "SignatureVersion": "1.0",
            "SignatureNonce": UUID().uuidString, "Timestamp": timestamp,
        ]
        let canonical = params.keys.sorted().map { "\(SoloBucket.queryValue($0))=\(SoloBucket.queryValue(params[$0]!))" }.joined(separator: "&")
        params["Signature"] = SoloBucket.sign(key.accessKeySecret + "&", "GET&%2F&" + SoloBucket.queryValue(canonical))
        let query = params.keys.sorted().map { "\(SoloBucket.queryValue($0))=\(SoloBucket.queryValue(params[$0]!))" }.joined(separator: "&")
        let (data, response) = try await session.data(from: URL(string: "https://sts.aliyuncs.com/?\(query)")!)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard status == 200, let found = object?["Credentials"] as? [String: Any],
              let id = found["AccessKeyId"] as? String, let secret = found["AccessKeySecret"] as? String,
              let token = found["SecurityToken"] as? String else {
            throw SoloOSSError.http(status, code: object?["Code"] as? String ?? "")
        }
        let expiration = (found["Expiration"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
        return SoloCredentials(accessKeyId: id, accessKeySecret: secret, securityToken: token, expiration: expiration.map { $0.timeIntervalSince1970 * 1000 })
    }
}
#endif
