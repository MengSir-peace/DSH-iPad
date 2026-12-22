//
//  DiagnosticRedactor.swift
//  ExcalidrawZ
//
//  TEMPORARY diagnostics helper. Delete together with TemporaryDiagnostics/.
//

#if DEBUG || TEMP_DIAGNOSTICS

import Foundation

/// Best-effort redaction for values that must not be persisted in diagnostic logs.
///
/// This is intentionally conservative: it removes obvious credentials and large
/// opaque payloads (base64/data URLs) before a message is buffered. Truncation is
/// **not** a substitute for redaction, so both are applied.
enum DiagnosticRedactor {
    static let maxMessageLength = 4_000
    static let maxMetadataValueLength = 500

    private static let rules: [(NSRegularExpression, String)] = {
        let definitions: [(String, String)] = [
            // Authorization headers and bearer tokens.
            (#"(?i)\bbearer\s+[A-Za-z0-9\-._~+/]{8,}=*"#, "Bearer <redacted>"),
            // key=value / key: "value" style secrets.
            (
                #"(?i)\b(token|password|passwd|secret|api[_-]?key|access[_-]?key|authorization|refresh[_-]?token)(\s*["']?\s*[:=]\s*["']?)([^\s"',}\]]+)"#,
                "$1$2<redacted>"
            ),
            // Collaboration room identifiers.
            (#"(?i)(#?room=)[A-Za-z0-9_\-]+"#, "$1<redacted>"),
            // URL query strings (may contain tokens / signed parameters).
            (#"(https?://[^\s"'?]+)\?[^\s"']*"#, "$1?<redacted>"),
            // data: URLs and base64 payloads.
            (#"data:[A-Za-z0-9.+-]+/[A-Za-z0-9.+-]+;base64,[A-Za-z0-9+/=]+"#, "data:<redacted>"),
            (#"[A-Za-z0-9+/]{128,}={0,2}"#, "<redacted-base64>"),
        ]

        return definitions.compactMap { pattern, replacement in
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            return (regex, replacement)
        }
    }()

    static func redact(_ input: String) -> String {
        guard !input.isEmpty else { return input }

        var output = input
        for (regex, replacement) in rules {
            let range = NSRange(output.startIndex..<output.endIndex, in: output)
            output = regex.stringByReplacingMatches(
                in: output,
                options: [],
                range: range,
                withTemplate: replacement
            )
        }

        if output.count > maxMessageLength {
            let end = output.index(output.startIndex, offsetBy: maxMessageLength)
            output = String(output[output.startIndex..<end]) + "…<truncated>"
        }
        return output
    }

    static func redactMetadataValue(_ input: String) -> String {
        let redacted = redact(input)
        guard redacted.count > maxMetadataValueLength else { return redacted }
        let end = redacted.index(redacted.startIndex, offsetBy: maxMetadataValueLength)
        return String(redacted[redacted.startIndex..<end]) + "…"
    }
}

#endif
