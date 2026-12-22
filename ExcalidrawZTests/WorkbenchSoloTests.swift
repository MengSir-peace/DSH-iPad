//
//  WorkbenchSoloTests.swift
//  ExcalidrawZTests
//
//  A drive with no control plane: signing as the sandbox's side does, the bucket layout, the
//  sandbox API's messages, and a live flow against a stand-in bucket when the test environment
//  names one (TEST_RUNNER_SOLO_OSS=http://127.0.0.1:9300, from `node relay-core/test/fake-oss.mjs`).
//

#if os(iOS)
import XCTest
@testable import ExcalidrawZ

final class WorkbenchSoloTests: XCTestCase {
    /// Vectors from relay-core/lib/oss.mjs: both sides must sign alike.
    func testSignsLikeTheSandbox() {
        let header = SoloBucket.stringToSign(method: "PUT", type: "application/json", date: "Tue, 25 Nov 2026 08:00:00 GMT",
                                             ossHeaders: ["x-oss-security-token": "TOKEN", "x-oss-forbid-overwrite": "true"], bucket: "b", key: "p/drive/revisions/0000000001.json")
        XCTAssertEqual(header, "PUT\n\napplication/json\nTue, 25 Nov 2026 08:00:00 GMT\nx-oss-forbid-overwrite:true\nx-oss-security-token:TOKEN\n/b/p/drive/revisions/0000000001.json")
        XCTAssertEqual(SoloBucket.sign("secret", header), "6JPzoXH9gVPkFAYci4BBJS5Mc3U=")
        let query = SoloBucket.stringToSign(method: "GET", date: "1790000000", bucket: "b", key: "p/runtime/relay-core-abc.tgz", subresources: ["security-token": "TOKEN"])
        XCTAssertEqual(SoloBucket.sign("secret", query), "SkApPUs9vD9LLW5jDMBi3O7UL0g=")
    }

    func testKeysAreLaidOutAsTheSandboxReadsThem() {
        let layout = SoloLayout(prefix: "/p/")
        XCTAssertEqual(layout.revision(12), "p/drive/revisions/0000000012.json")
        XCTAssertEqual(layout.gen(3), "p/drive/gens/0000000003.json")
        XCTAssertEqual(layout.cloud(3), "p/drive/cloud/0000000003/")
        XCTAssertEqual(layout.folder("周 报"), "p/drive/folders/%E5%91%A8%20%E6%8A%A5")
        XCTAssertEqual(SoloLayout.number("p/drive/gens/0000000042.json"), 42)
        XCTAssertEqual(SoloBucket.component("a b(c)!"), "a%20b(c)!")
    }

    func testTheDriveHasTheSameIdOnEveryDevice() {
        let id = SoloCloud.workspaceID(bucket: "b", prefix: "p")
        XCTAssertEqual(id, SoloCloud.workspaceID(bucket: "b", prefix: "p"))
        XCTAssertNotNil(UUID(uuidString: id))
        XCTAssertNotEqual(id, SoloCloud.workspaceID(bucket: "b", prefix: "q"))
    }

    func testARevisionsSessionsAreCarriedOnAsWritten() {
        let text = #"{"rev":3,"files":{"a/b.md":{"type":"file","sha":"x","size":1}},"sessions":{"s1":{"title":"写 \"报告\"","files":{"l":{"sha":"y"}},"n":[1,{"k":"}"}]}},"attachments":[{"id":"a"}],"tail":0.5}"#
        let data = Data(text.utf8)
        XCTAssertEqual(SoloJSON.value(of: "sessions", in: data), #"{"s1":{"title":"写 \"报告\"","files":{"l":{"sha":"y"}},"n":[1,{"k":"}"}]}}"#)
        XCTAssertEqual(SoloJSON.value(of: "attachments", in: data), #"[{"id":"a"}]"#)
        XCTAssertEqual(SoloJSON.value(of: "tail", in: data), "0.5")
        XCTAssertEqual(SoloJSON.value(of: "rev", in: data), "3")
        XCTAssertNil(SoloJSON.value(of: "missing", in: data))
    }

    func testACommandsOutcomeComesFromItsEvents() throws {
        func message(_ object: Any, flags: UInt8 = 0) throws -> Data {
            SoloSandboxAPI.envelope(try JSONSerialization.data(withJSONObject: object), flags: flags)
        }
        var stream = try message(["event": ["start": ["pid": 7]]])
        stream.append(try message(["event": ["data": ["stdout": Data("started\n".utf8).base64EncodedString()]]]))
        stream.append(try message(["event": ["end": ["exited": true, "status": "exit status 0"]]]))
        stream.append(try message([String: Any](), flags: 2))
        XCTAssertEqual(try SoloSandboxAPI.outcome(of: stream), "started\n")

        var failed = try message(["event": ["data": ["stderr": Data("curl: (22)".utf8).base64EncodedString()]]])
        failed.append(try message(["event": ["end": ["exitCode": 22, "exited": true]]]))
        XCTAssertThrowsError(try SoloSandboxAPI.outcome(of: failed)) { error in
            XCTAssertEqual(error as? SoloSandboxAPI.Failure, .command(22, "curl: (22)"))
        }
        let refused = try message(["error": ["code": "unauthenticated", "message": "bad token"]], flags: 2)
        XCTAssertThrowsError(try SoloSandboxAPI.outcome(of: refused))
    }

    // MARK: Live, against the stand-in bucket

    private var fakeOSS: URL? {
        ProcessInfo.processInfo.environment["SOLO_OSS"].flatMap(URL.init(string:))
    }

    private func cloud(prefix: String) throws -> SoloCloud {
        guard let endpoint = fakeOSS else { throw XCTSkip("no stand-in bucket (TEST_RUNNER_SOLO_OSS)") }
        return SoloCloud(
            config: SoloDriveConfig(region: "cn-beijing", bucket: "test-bucket", prefix: prefix),
            secrets: SoloSecrets(accessKeyId: "AK", accessKeySecret: "SK", sandboxKey: "unused", modelBaseURL: "mock:", modelID: "m", modelKey: "k"),
            deviceID: "ipad-1", endpoint: endpoint
        ) { _ in }
    }

    func testTheBucketTakesAKeyOnlyOnceWhenAsked() async throws {
        guard let endpoint = fakeOSS else { throw XCTSkip("no stand-in bucket (TEST_RUNNER_SOLO_OSS)") }
        let bucket = SoloBucket(bucket: "test-bucket", region: "cn-beijing", credentials: SoloCredentials(accessKeyId: "AK", accessKeySecret: "SK"), endpoint: endpoint)
        let key = "swift-\(UUID().uuidString)/once.json"
        try await bucket.putJSON(key, ["n": 1], create: true)
        do {
            try await bucket.putJSON(key, ["n": 2], create: true)
            XCTFail("written twice")
        } catch SoloOSSError.exists {}
        let stored = try await bucket.getJSON(key)
        XCTAssertEqual(stored?["n"] as? Int, 1)
        let listed = try await bucket.list(String(key.split(separator: "/")[0]) + "/")
        XCTAssertEqual(listed.map(\.key), [key])
        try await bucket.delete(key)
        let gone = try await bucket.get(key)
        XCTAssertNil(gone)
    }

    func testFoldersAndAPersonsEditsGoStraightToTheBucket() async throws {
        let solo = try cloud(prefix: "swift-\(UUID().uuidString)")
        var drive = try await solo.drive()
        XCTAssertEqual(drive.rev, 0)
        XCTAssertEqual(drive.sandbox?.status, "parked")
        XCTAssertTrue(drive.isDrive)

        drive = try await solo.createFolder("周报")
        XCTAssertEqual(drive.folders, ["周报"])
        do {
            _ = try await solo.createFolder("周报")
            XCTFail("made twice")
        } catch CloudError.refused(code: "folder/exists") {}

        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("季度报告".utf8).write(to: file)
        try await solo.upload(sha: "abc", file: file)
        let (rev, files) = try await solo.rawFiles()
        var next = files
        next["周报/a.md"] = ["type": "file", "sha": "abc", "size": 12, "exec": false]
        try await solo.contribute(parentRev: rev, files: next)
        do {
            try await solo.contribute(parentRev: rev, files: next)
            XCTFail("the same revision twice")
        } catch CloudError.refused(code: "revision/behind") {}

        try await solo.renameFolder("周报", to: "月报")
        drive = try await solo.drive()
        XCTAssertEqual(drive.rev, 2)
        XCTAssertEqual(drive.folders, ["月报"])
        let revision = try await solo.revision()
        XCTAssertNotNil(revision.files["月报/a.md"])
        let body = try await solo.blob(sha: "abc")
        XCTAssertEqual(String(decoding: body, as: UTF8.self), "季度报告")

        try await solo.deleteFolder("月报")
        let emptied = try await solo.revision()
        XCTAssertTrue(emptied.files.isEmpty)
        let used = try await solo.usage()
        XCTAssertEqual(used.usedBytes, 0)
    }

    func testATasksLogIsReadFromItsPlainCopy() async throws {
        let prefix = "swift-\(UUID().uuidString)"
        let solo = try cloud(prefix: prefix)
        let layout = SoloLayout(prefix: prefix)
        let bucket = SoloBucket(bucket: "test-bucket", region: "cn-beijing", credentials: SoloCredentials(accessKeyId: "AK", accessKeySecret: "SK"), endpoint: fakeOSS)
        let revision = #"{"rev":1,"parentRev":0,"holder":"cloud","epoch":1,"createdAt":1,"files":{},"sessions":{"s1":{"title":"写报告","log":"session.v4.jsonl.zstd","lastSeq":2,"updatedAt":5,"files":{"session.v4.jsonl.zstd":{"sha":"zz","size":10}}}},"attachments":[]}"#
        try await bucket.put(layout.revision(1), Data(revision.utf8), type: "application/json", create: true)
        try await bucket.put(layout.plainLog("zz"), Data("{\"seq\":1,\"type\":\"user/message\"}\n{\"seq\":2,\"type\":\"turn/end\"}\n".utf8))
        let drive = try await solo.drive()
        XCTAssertEqual(drive.sessions["s1"]?.title, "写报告")
        let log = try await solo.sessionLog(sessionID: "s1", after: 1)
        XCTAssertEqual(log.events.compactMap { $0["type"] as? String }, ["turn/end"])
        XCTAssertEqual(log.lastSeq, 2)

        // A person's edit keeps the sessions exactly as the sandbox wrote them.
        try await solo.contribute(parentRev: 1, files: ["x.md": ["type": "file", "sha": "s", "size": 1, "exec": false]])
        let second = String(decoding: try await bucket.get(layout.revision(2)) ?? Data(), as: UTF8.self)
        XCTAssertTrue(second.contains(#""sessions":{"s1":{"title":"写报告","log":"session.v4.jsonl.zstd","lastSeq":2,"updatedAt":5,"files":{"session.v4.jsonl.zstd":{"sha":"zz","size":10}}}}"#))
        XCTAssertTrue(second.contains(#""holder":"device""#))
    }

    func testAFileTheSandboxsAgentIsWritingCannotBeChangedHere() async throws {
        let prefix = "swift-\(UUID().uuidString)"
        let solo = try cloud(prefix: prefix)
        let layout = SoloLayout(prefix: prefix)
        let bucket = SoloBucket(bucket: "test-bucket", region: "cn-beijing", credentials: SoloCredentials(accessKeyId: "AK", accessKeySecret: "SK"), endpoint: fakeOSS)
        let revision = #"{"rev":1,"parentRev":0,"holder":"cloud","epoch":1,"createdAt":1,"files":{"a/x.md":{"type":"file","sha":"s1","size":1,"exec":false}},"sessions":{},"attachments":[]}"#
        try await bucket.put(layout.revision(1), Data(revision.utf8), type: "application/json", create: true)
        try await bucket.putJSON(layout.gen(1), ["gen": 1, "at": Date().timeIntervalSince1970 * 1000], create: true)
        try await bucket.putJSON(layout.cloud(1) + "ready.json", ["sshPort": 2222])
        // The sandbox names each lock's owner by dsh's process id: a number.
        try await bucket.putJSON(layout.cloud(1) + "activity.json", ["gen": 1, "running": ["s1"], "locks": ["a/x.md": 4242]])
        do {
            try await solo.contribute(parentRev: 1, files: [:])
            XCTFail("deleted a file the Agent is writing")
        } catch CloudError.refused(code: "lock/held") {}
        do {
            try await solo.renameFolder("a", to: "b")
            XCTFail("renamed a folder while a turn runs")
        } catch CloudError.refused(code: "folder/busy") {}
        // Other files are free.
        try await solo.contribute(parentRev: 1, files: [
            "a/x.md": ["type": "file", "sha": "s1", "size": 1, "exec": false],
            "c.md": ["type": "file", "sha": "s2", "size": 1, "exec": false],
        ])
    }

    func testAWaitEndsWhenTheBucketChanges() async throws {
        let solo = try cloud(prefix: "swift-\(UUID().uuidString)")
        let first = try await solo.waitForEvents(after: 0, waitMs: 1000)
        XCTAssertEqual(first, 1)
        let quiet = try await solo.waitForEvents(after: first, waitMs: 1000)
        XCTAssertEqual(quiet, first)
        async let changed = solo.waitForEvents(after: first, waitMs: 10_000)
        try await Task.sleep(nanoseconds: 500_000_000)
        _ = try await solo.createFolder("新文件夹")
        let after = try await changed
        XCTAssertGreaterThan(after, first)
    }
}
#endif
