//
//  DshClient.swift
//  ExcalidrawZ
//
//  Client for `dsh web`'s Remote API: unary calls over HTTP, streams over one WebSocket. A closed
//  socket ends the identity behind its cookie, so reconnecting always starts at /connect. Approvals
//  still pending on the host arrive again on the new `$events` stream.
//

#if os(iOS)
import Foundation

/// JSON from the wire. It is only read, never mutated, after parsing.
struct DshJSON: @unchecked Sendable {
    let value: Any
    var dict: [String: Any] { value as? [String: Any] ?? [:] }
}

struct DshApprovalRequest: Sendable, Equatable {
    let eventID: String
    let sessionID: String
    let toolName: String
    let callID: String?
    let reason: String
}

/// The Agent's question, as a dsh `user-questions/request`.
struct DshQuestionRequest: Sendable, Equatable {
    let eventID: String
    let sessionID: String
    let items: [RemoteQuestion.Item]

    /// Nil when it holds nothing this App can show.
    init?(eventID: String, sessionID: String, request: [String: Any]) {
        let questions = request["questions"] as? [[String: Any]] ?? []
        let items = questions.compactMap { question -> RemoteQuestion.Item? in
            guard let id = question["id"] as? String, let text = question["question"] as? String else { return nil }
            let options = (question["options"] as? [[String: Any]] ?? []).compactMap { option -> RemoteQuestion.Option? in
                (option["label"] as? String).map { RemoteQuestion.Option(label: $0, description: option["description"] as? String) }
            }
            return RemoteQuestion.Item(
                id: id, question: text, detail: question["detail"] as? String, header: question["header"] as? String,
                options: options, multiSelect: question["multiSelect"] as? Bool ?? false
            )
        }
        guard !items.isEmpty else { return nil }
        self.eventID = eventID
        self.sessionID = sessionID
        self.items = items
    }
}

actor DshClient {
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    private static let readyTimeout: TimeInterval = 15

    private let origin: String
    private let token: String
    private let session: URLSession
    private var cookie = ""
    private var clientID = ""
    private var socket: URLSessionWebSocketTask?
    private var generation = 0
    private var followed: Set<String> = []
    private var followItems: [String: [DshJSON]] = [:]
    private var approvals: [String: DshApprovalRequest] = [:]
    private var questions: [String: DshQuestionRequest] = [:]

    init(origin: String, token: String) {
        self.origin = origin
        self.token = token
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 180
        session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    var isConnected: Bool { socket != nil && !clientID.isEmpty }

    func ensureConnected() async throws {
        if isConnected { return }
        generation += 1
        let current = generation
        socket?.cancel(with: .goingAway, reason: nil)
        clientID = ""
        approvals = [:]
        questions = [:]
        let encoded = token.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? token
        guard let connectURL = URL(string: "\(origin)/connect?token=\(encoded)&interactions=answer"),
              let muxURL = URL(string: origin.replacingOccurrences(of: "http://", with: "ws://") + "/api/remote.mux") else {
            throw CloudError.notConnected
        }
        let (_, response) = try await session.data(for: URLRequest(url: connectURL))
        cookie = ((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Set-Cookie") ?? "").components(separatedBy: ";")[0]
        guard !cookie.isEmpty else { throw CloudError.notConnected }

        var upgrade = URLRequest(url: muxURL)
        upgrade.setValue(cookie, forHTTPHeaderField: "Cookie")
        let socket = session.webSocketTask(with: upgrade)
        socket.maximumMessageSize = 64 * 1024 * 1024
        socket.resume()
        self.socket = socket
        Task { await self.readLoop(socket, generation: current) }
        try await send(["type": "open", "streamId": "events", "endpoint": "$events", "payload": ["args": [String: Any]()]])

        let deadline = Date().addingTimeInterval(Self.readyTimeout)
        while clientID.isEmpty {
            guard generation == current, self.socket != nil, Date() < deadline else { throw CloudError.notConnected }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let sessions = followed
        followed = []
        for id in sessions { try await follow(id) }
    }

    func close() {
        generation += 1
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        clientID = ""
        followed = []
        followItems = [:]
    }

    private func send(_ message: [String: Any]) async throws {
        guard let socket else { throw CloudError.notConnected }
        let data = try JSONSerialization.data(withJSONObject: message)
        try await socket.send(.string(String(decoding: data, as: UTF8.self)))
    }

    private func readLoop(_ socket: URLSessionWebSocketTask, generation: Int) async {
        while generation == self.generation {
            guard let message = try? await socket.receive() else {
                if generation == self.generation {
                    self.socket = nil
                    clientID = ""
                }
                return
            }
            guard case .string(let text) = message,
                  let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
                  object["type"] as? String == "item",
                  let stream = object["streamId"] as? String else { continue }
            let value = object["value"] as? [String: Any] ?? [:]
            if stream == "events" { onEvent(value) }
            else { followItems[stream, default: []].append(DshJSON(value: value)) }
        }
    }

    private func onEvent(_ frame: [String: Any]) {
        switch frame["type"] as? String {
            case "ready":
                clientID = frame["clientId"] as? String ?? ""
            case "waterfall":
                guard let eventID = frame["eventId"] as? String else { return }
                let request = frame["request"] as? [String: Any] ?? [:]
                if frame["event"] as? String == "approval/request" {
                    // Only the wording dsh localized for people; the bare reason is for the log.
                    let display = request["displayReason"] as? [String: Any]
                    approvals[eventID] = DshApprovalRequest(
                        eventID: eventID,
                        sessionID: frame["agentId"] as? String ?? "",
                        toolName: request["toolName"] as? String ?? "",
                        callID: request["callId"] as? String,
                        reason: (display?["zh"] ?? display?["en"]) as? String ?? ""
                    )
                } else if frame["event"] as? String == "user-questions/request",
                          let question = DshQuestionRequest(eventID: eventID, sessionID: frame["agentId"] as? String ?? "", request: request) {
                    questions[eventID] = question
                } else {
                    // Nothing native shows this; the host's next answerer decides.
                    Task { try? await self.call("$events/result", ["clientId": self.clientID, "eventId": eventID, "outcome": ["kind": "next"]]) }
                }
            case "cancel":
                if let eventID = frame["eventId"] as? String {
                    approvals[eventID] = nil
                    questions[eventID] = nil
                }
            default:
                break
        }
    }

    /// Calls one Remote method and returns its value. A dropped identity reconnects once.
    @discardableResult
    func call(_ endpoint: String, _ args: [String: Any]) async throws -> DshJSON {
        try await ensureConnected()
        let body: [String: Any] = ["type": "client-request", "rpcId": UUID().uuidString, "method": endpoint, "payload": ["args": args]]
        var (data, status) = try await post(endpoint, body)
        if status == 401 {
            socket = nil
            clientID = ""
            try await ensureConnected()
            (data, status) = try await post(endpoint, body)
        }
        guard let reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let result = reply["result"] as? [String: Any] else { throw CloudError.http(status) }
        guard result["ok"] as? Bool == true else {
            let error = result["error"] as? [String: Any]
            throw CloudError.remote((error?["message"] ?? error?["code"]) as? String ?? endpoint)
        }
        return DshJSON(value: result["value"] ?? [String: Any]())
    }

    private func post(_ endpoint: String, _ body: [String: Any]) async throws -> (Data, Int) {
        guard let url = URL(string: "\(origin)/api/\(endpoint)") else { throw CloudError.notConnected }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    /// Opens the session's history stream once per connection. Its first frame is a snapshot.
    func follow(_ sessionID: String) async throws {
        try await ensureConnected()
        guard !followed.contains(sessionID) else { return }
        followed.insert(sessionID)
        try await send(["type": "open", "streamId": sessionID, "endpoint": "session/follow", "payload": ["args": ["request": [
            "address": ["kind": "session", "sessionId": sessionID],
            "maxMessages": 500,
        ]]]])
    }

    func takeFollowItems(_ sessionID: String) -> [DshJSON] {
        let items = followItems[sessionID] ?? []
        followItems[sessionID] = []
        return items
    }

    func pendingApprovals(_ sessionID: String) -> [DshApprovalRequest] {
        approvals.values.filter { $0.sessionID == sessionID }.sorted { $0.eventID < $1.eventID }
    }

    func answer(eventID: String, allow: Bool) async throws {
        approvals[eventID] = nil
        try await call("$events/result", [
            "clientId": clientID, "eventId": eventID,
            "outcome": ["kind": "result", "value": allow ? "allowed-once" : "rejected"],
        ])
    }

    func pendingQuestions(_ sessionID: String) -> [DshQuestionRequest] {
        questions.values.filter { $0.sessionID == sessionID }.sorted { $0.eventID < $1.eventID }
    }

    func answerQuestion(eventID: String, answers: [RemoteQuestion.Answer]) async throws {
        questions[eventID] = nil
        let encoded: [[String: Any]] = answers.map { answer in
            var item: [String: Any] = ["id": answer.id, "selected": answer.selected]
            if let custom = answer.custom { item["custom"] = custom }
            return item
        }
        try await call("$events/result", [
            "clientId": clientID, "eventId": eventID,
            "outcome": ["kind": "result", "value": ["answers": encoded]],
        ])
    }

    func createSession(cwd: String) async throws -> String {
        let value = try await call("session/create", ["request": ["cwd": cwd]]).dict
        let summary = value["session"] as? [String: Any] ?? value
        guard let id = (summary["sessionId"] ?? value["sessionId"]) as? String else { throw CloudError.remote("session/create") }
        return id
    }

    func prompt(sessionID: String, text: String, requestID: String) async throws {
        try await call("session/prompt", ["request": [
            "requestId": requestID, "sessionId": sessionID, "mode": "queue",
            "content": [["type": "text", "text": text]],
        ]])
    }

    /// Runs a slash command in the session without sending it to the model ("/permission read-only").
    func command(sessionID: String, line: String) async throws {
        let value = try await call("commands/execute", ["agentId": sessionID, "line": line, "submittedAttachments": [Any]()]).dict
        guard !value.isEmpty else { throw CloudError.remote(line) }
        if let result = value["result"] as? [String: Any], result["kind"] as? String == "error" {
            throw CloudError.remote(result["text"] as? String ?? line)
        }
    }

    func cancel(sessionID: String) async throws {
        try await call("session/cancel", ["request": ["sessionId": sessionID]])
    }

    /// dsh before 0.2.2 has no `session/state`; its session list says the same.
    private var hasSessionState = true

    func isRunning(sessionID: String) async throws -> Bool {
        if hasSessionState {
            do {
                return try await call("session/state", ["request": ["sessionId": sessionID]]).dict["running"] as? Bool ?? false
            } catch CloudError.http(let status) where status == 404 {
                hasSessionState = false
            }
        }
        let items = try await call("session/list", ["_request": [String: Any]()]).dict["items"] as? [[String: Any]] ?? []
        return items.first { $0["sessionId"] as? String == sessionID }?["running"] as? Bool ?? false
    }
}
#endif
