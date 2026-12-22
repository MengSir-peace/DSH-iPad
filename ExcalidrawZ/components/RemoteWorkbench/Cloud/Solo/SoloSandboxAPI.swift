//
//  SoloSandboxAPI.swift
//  ExcalidrawZ
//
//  Function Compute's Agent sandboxes through their E2B-compatible API, called from the device with
//  the person's sandbox API key: create, set the timeout, stop, list, and run one command inside
//  (the sandbox's own process API, Connect protocol with JSON). Field names follow the E2B SDK the
//  control plane used (e2b 2.31.0).
//

#if os(iOS)
import Foundation

struct SoloSandboxAPI: Sendable {
    let apiKey: String
    let region: String

    nonisolated(unsafe) static var session = URLSession.shared
    static let envdPort = 49983
    static let template = "base"

    var domain: String { "\(region).e2b.fc.aliyuncs.com" }
    private var api: String { "https://api.\(region).e2b.fc.aliyuncs.com" }

    struct Created: Decodable, Sendable {
        var sandboxID: String
        var domain: String?
        var envdVersion: String?
        var envdAccessToken: String?
        var trafficAccessToken: String?
    }

    struct Listed: Decodable, Sendable {
        var sandboxID: String
        var metadata: [String: String]?
        var state: String?
    }

    enum Failure: Error, Equatable, LocalizedError {
        case http(Int, String)
        case command(Int, String)

        var errorDescription: String? {
            switch self {
                case .http(let status, let body): return String(localizable: .soloSandboxRefused("\(status) \(body.prefix(120))"))
                case .command(let code, let text): return String(localizable: .soloSandboxRefused("exit \(code): \(text.prefix(160))"))
            }
        }
    }

    private func request(_ method: String, _ path: String, json: Any? = nil) async throws -> (Data, Int) {
        var request = URLRequest(url: URL(string: api + path)!)
        request.httpMethod = method
        request.timeoutInterval = 60
        request.setValue(apiKey, forHTTPHeaderField: "X-API-KEY")
        if let json {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: json)
        }
        let (data, response) = try await Self.session.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private func ok(_ result: (Data, Int)) throws -> Data {
        guard (200..<300).contains(result.1) else { throw Failure.http(result.1, String(decoding: result.0.prefix(300), as: UTF8.self)) }
        return result.0
    }

    /// Ends by itself after `timeoutSeconds` unless that is moved. No traffic from outside reaches it
    /// without its traffic token; it may reach out (the model, the package mirror, the bucket).
    func create(timeoutSeconds: Int, metadata: [String: String]) async throws -> Created {
        let body: [String: Any] = [
            "templateID": Self.template, "metadata": metadata, "timeout": timeoutSeconds,
            "secure": true, "allow_internet_access": true, "network": ["allowPublicTraffic": false],
            "autoPause": false, "autoResume": ["enabled": false],
        ]
        return try JSONDecoder().decode(Created.self, from: try ok(try await request("POST", "/sandboxes", json: body)))
    }

    /// From now: FC counts the timeout again from this call.
    func setTimeout(_ sandboxID: String, seconds: Int) async throws {
        _ = try ok(try await request("POST", "/sandboxes/\(sandboxID)/timeout", json: ["timeout": seconds]))
    }

    /// Gone already counts as stopped.
    func kill(_ sandboxID: String) async throws {
        let result = try await request("DELETE", "/sandboxes/\(sandboxID)")
        if result.1 == 404 { return }
        _ = try ok(result)
    }

    /// "running" or "paused", or nil once it's gone.
    func state(_ sandboxID: String) async throws -> String? {
        let result = try await request("GET", "/sandboxes/\(sandboxID)")
        if result.1 == 404 { return nil }
        let object = try JSONSerialization.jsonObject(with: try ok(result)) as? [String: Any]
        return object?["state"] as? String ?? "running"
    }

    /// The sandboxes carrying all of `metadata`.
    func list(metadata: [String: String]) async throws -> [Listed] {
        let pairs = metadata.keys.sorted().map { "\(SoloBucket.queryValue($0))=\(SoloBucket.queryValue(metadata[$0]!))" }.joined(separator: "&")
        let result = try await request("GET", "/v2/sandboxes?metadata=\(SoloBucket.queryValue(pairs))&state=running,paused")
        return try JSONDecoder().decode([Listed].self, from: try ok(result))
    }

    func host(_ sandboxID: String, port: Int, domain: String? = nil) -> String {
        "\(port)-\(sandboxID).\(domain ?? self.domain)"
    }

    /// Runs `bash -l -c command` in the sandbox as its user and waits for it to end. The command is
    /// expected to be short: anything long-running backgrounds itself.
    @discardableResult
    func run(_ sandboxID: String, domain: String?, accessToken: String?, command: String, envs: [String: String]) async throws -> String {
        var request = URLRequest(url: URL(string: "https://\(host(sandboxID, port: Self.envdPort, domain: domain))/process.Process/Start")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("application/connect+json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        request.setValue("Basic \(Data("user:".utf8).base64EncodedString())", forHTTPHeaderField: "Authorization")
        request.setValue(sandboxID, forHTTPHeaderField: "E2b-Sandbox-Id")
        request.setValue(String(Self.envdPort), forHTTPHeaderField: "E2b-Sandbox-Port")
        request.setValue("50", forHTTPHeaderField: "Keepalive-Ping-Interval")
        if let accessToken { request.setValue(accessToken, forHTTPHeaderField: "X-Access-Token") }
        let message: [String: Any] = ["process": ["cmd": "/bin/bash", "args": ["-l", "-c", command], "envs": envs], "stdin": false]
        request.httpBody = Self.envelope(try JSONSerialization.data(withJSONObject: message))
        let (data, response) = try await Self.session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw Failure.http(status, String(decoding: data.prefix(300), as: UTF8.self)) }
        return try Self.outcome(of: data)
    }

    /// One Connect message: a flag byte, the length (big-endian), the JSON.
    nonisolated static func envelope(_ json: Data, flags: UInt8 = 0) -> Data {
        var data = Data([flags])
        let length = UInt32(json.count).bigEndian
        withUnsafeBytes(of: length) { data.append(contentsOf: $0) }
        data.append(json)
        return data
    }

    /// The process's stdout when it exited 0. Its events arrive as Connect messages; the last one
    /// (flag 2) carries an error when the call itself failed.
    nonisolated static func outcome(of data: Data) throws -> String {
        var offset = data.startIndex
        var stdout = Data()
        var stderr = Data()
        var exit: Int?
        while offset + 5 <= data.endIndex {
            let flags = data[offset]
            let length = data[(offset + 1)..<(offset + 5)].reduce(0) { $0 << 8 | Int($1) }
            let start = offset + 5
            guard start + length <= data.endIndex else { break }
            let object = (try? JSONSerialization.jsonObject(with: data[start..<(start + length)])) as? [String: Any]
            offset = start + length
            if flags & 0x02 != 0 {
                if let error = object?["error"] as? [String: Any] {
                    throw Failure.command(-1, (error["message"] as? String) ?? (error["code"] as? String) ?? "envd error")
                }
                continue
            }
            guard let event = object?["event"] as? [String: Any] else { continue }
            if let output = event["data"] as? [String: Any] {
                if let text = (output["stdout"] as? String).flatMap({ Data(base64Encoded: $0) }) { stdout.append(text) }
                if let text = (output["stderr"] as? String).flatMap({ Data(base64Encoded: $0) }) { stderr.append(text) }
            }
            if let end = event["end"] as? [String: Any] {
                // Proto JSON leaves a zero exit code out.
                exit = (end["exitCode"] as? Int) ?? ((end["error"] as? String).map { _ in -1 } ?? 0)
            }
        }
        let text = String(decoding: stdout, as: UTF8.self)
        guard let exit else { throw Failure.command(-1, "the command never reported its end") }
        guard exit == 0 else { throw Failure.command(exit, String(decoding: stderr.suffix(400), as: UTF8.self)) }
        return text
    }
}
#endif
