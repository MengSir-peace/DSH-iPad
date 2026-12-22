//
//  TemporaryDiagnosticsTests.swift
//  ExcalidrawZTests
//
//  TEMPORARY diagnostics tests. Delete together with TemporaryDiagnostics/.
//

#if DEBUG || TEMP_DIAGNOSTICS

import XCTest
@testable import ExcalidrawZ

final class TemporaryDiagnosticsTests: XCTestCase {
    func testRedactsBearerTokens() {
        let output = DiagnosticRedactor.redact("Authorization: Bearer abcdef1234567890")
        XCTAssertFalse(output.contains("abcdef1234567890"))
        XCTAssertTrue(output.contains("<redacted>"))
    }

    func testRedactsKeyValueSecrets() {
        let output = DiagnosticRedactor.redact("token=supersecretvalue")
        XCTAssertFalse(output.contains("supersecretvalue"))
        XCTAssertTrue(output.contains("token=<redacted>"))
    }

    func testRedactsCollaborationRoom() {
        let output = DiagnosticRedactor.redact("joined #room=abcdef123456")
        XCTAssertFalse(output.contains("abcdef123456"))
    }

    func testRedactsDataURLs() {
        let output = DiagnosticRedactor.redact("data:image/png;base64,AAAAAAAAAAAAAAAA")
        XCTAssertTrue(output.contains("data:<redacted>"))
    }

    func testTruncatesLongMessages() {
        let long = String(repeating: "hello world ", count: 400)
        XCTAssertGreaterThan(long.count, DiagnosticRedactor.maxMessageLength)
        let output = DiagnosticRedactor.redact(long)
        XCTAssertTrue(output.hasSuffix("…<truncated>"))
        XCTAssertLessThan(output.count, long.count)
    }

    func testRecordEncodesExpectedFields() throws {
        let record = DiagnosticLogRecord(
            timestamp: Date(timeIntervalSince1970: 0),
            uptime: 1.5,
            session: "session",
            seq: 7,
            level: "info",
            category: "canvas",
            event: "canvas.file.load.finished",
            message: "done",
            metadata: ["bytes": "10"]
        )
        let data = try JSONEncoder().encode(record)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["level"] as? String, "info")
        XCTAssertEqual(object["category"] as? String, "canvas")
        XCTAssertEqual(object["seq"] as? UInt64, 7)
        XCTAssertEqual((object["metadata"] as? [String: String])?["bytes"], "10")
    }

    // MARK: - Agent diagnostics

}

#endif
