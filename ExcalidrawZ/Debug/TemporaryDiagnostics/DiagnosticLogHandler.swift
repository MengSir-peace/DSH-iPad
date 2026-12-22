//
//  DiagnosticLogHandler.swift
//  ExcalidrawZ
//
//  TEMPORARY diagnostics helper. Delete together with TemporaryDiagnostics/.
//

#if DEBUG || TEMP_DIAGNOSTICS

import Foundation
import Logging

/// A `swift-log` backend that routes records into `DiagnosticLogStore`.
///
/// It is a `struct` so that `Logger` value semantics (log level / metadata are
/// per-logger) are preserved. The referenced store is shared and thread-safe.
struct DiagnosticLogHandler: LogHandler {
    private let label: String
    private let store: DiagnosticLogStore

    var metadata: Logger.Metadata = [:]
    var logLevel: Logger.Level = .debug
    var metadataProvider: Logger.MetadataProvider?

    init(label: String, store: DiagnosticLogStore, logLevel: Logger.Level) {
        self.label = label
        self.store = store
        self.logLevel = logLevel
    }

    func log(event: LogEvent) {
        store.record(
            level: event.level,
            category: label,
            message: event.message.description,
            metadata: event.metadata
        )

        if store.isConsoleMirrorEnabled {
            let line = "\(Self.label(for: event.level)) \(label) : \(event.message.description)\n"
            FileHandle.standardError.write(Data(line.utf8))
        }
    }

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    private static func label(for level: Logger.Level) -> String {
        switch level {
            case .trace: return "TRACE"
            case .debug: return "DEBUG"
            case .info: return "INFO"
            case .notice: return "NOTICE"
            case .warning: return "WARNING"
            case .error: return "ERROR"
            case .critical: return "CRITICAL"
        }
    }
}

#endif
