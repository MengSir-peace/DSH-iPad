//
//  TemporaryDiagnostics.swift
//  ExcalidrawZ
//
//  TEMPORARY performance diagnostics. This whole directory is meant to be
//  deleted once the investigation is finished; see TEMPORARY_DIAGNOSTICS.md at
//  the repository root for the checklist.
//

#if DEBUG || TEMP_DIAGNOSTICS

import Foundation
import SwiftUI
import Combine
import Logging

enum DiagnosticMinimumLevel: Int, CaseIterable, Identifiable, Sendable {
    case debug = 0
    case info
    case notice
    case warning
    case error

    var id: Int { rawValue }

    var title: String {
        switch self {
            case .debug: return "Debug"
            case .info: return "Info"
            case .notice: return "Notice"
            case .warning: return "Warning"
            case .error: return "Error"
        }
    }

    var loggerLevel: Logger.Level {
        switch self {
            case .debug: return .debug
            case .info: return .info
            case .notice: return .notice
            case .warning: return .warning
            case .error: return .error
        }
    }
}

/// Owns user preferences and published state for the temporary diagnostics UI.
final class TemporaryDiagnosticsController: ObservableObject {
    static let shared = TemporaryDiagnosticsController()

    private enum Keys {
        static let isRecording = "TemporaryDiagnostics.isRecording"
        static let consoleMirror = "TemporaryDiagnostics.consoleMirror"
        static let consoleVerbose = "TemporaryDiagnostics.consoleVerbose"
        static let minimumLevel = "TemporaryDiagnostics.minimumLevel"
    }

    @Published private(set) var stats = DiagnosticLogStats()
    @Published private(set) var isRecording = false
    @Published private(set) var isExporting = false
    @Published private(set) var isClearing = false
    @Published private(set) var lastExportURL: URL?
    @Published var errorMessage: String?

    @Published var consoleMirrorEnabled: Bool {
        didSet {
            UserDefaults.standard.set(consoleMirrorEnabled, forKey: Keys.consoleMirror)
            applyConfiguration()
        }
    }

    @Published var consoleVerboseEnabled: Bool {
        didSet {
            UserDefaults.standard.set(consoleVerboseEnabled, forKey: Keys.consoleVerbose)
        }
    }

    @Published var minimumLevel: DiagnosticMinimumLevel {
        didSet {
            UserDefaults.standard.set(minimumLevel.rawValue, forKey: Keys.minimumLevel)
            applyConfiguration()
        }
    }

    private init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Keys.consoleMirror) == nil {
            consoleMirrorEnabled = true
        } else {
            consoleMirrorEnabled = defaults.bool(forKey: Keys.consoleMirror)
        }
        consoleVerboseEnabled = defaults.bool(forKey: Keys.consoleVerbose)
        minimumLevel = DiagnosticMinimumLevel(rawValue: defaults.integer(forKey: Keys.minimumLevel)) ?? .debug

        DiagnosticLogStore.shared.onStatsChange = { [weak self] stats in
            Task { @MainActor in
                self?.stats = stats
            }
        }
    }

    /// Called from the logging bootstrap on the main actor.
    func activate() {
        applyConfiguration()
        stats = DiagnosticLogStore.shared.currentStats()
        if UserDefaults.standard.bool(forKey: Keys.isRecording) {
            setRecording(true)
        }
        #if DEBUG && os(iOS)
        CrashCapture.start()
        #endif
    }

    func setRecording(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: Keys.isRecording)
        isRecording = enabled
        if enabled {
            DiagnosticLogStore.shared.startRecording()
        } else {
            DiagnosticLogStore.shared.stopRecording()
        }
        refreshStats()
    }

    func toggleRecording() {
        setRecording(!isRecording)
    }

    func refreshStats() {
        stats = DiagnosticLogStore.shared.currentStats()
    }

    func export() {
        guard !isExporting, !isClearing else { return }
        isExporting = true
        Task { @MainActor in
            do {
                let url = try await DiagnosticLogStore.shared.exportSnapshot()
                lastExportURL = url
                errorMessage = nil
            } catch {
                errorMessage = String(describing: error)
            }
            isExporting = false
            refreshStats()
        }
    }

    func clear() {
        guard !isClearing, !isExporting else { return }
        isClearing = true
        Task { @MainActor in
            do {
                try await DiagnosticLogStore.shared.clear()
                lastExportURL = nil
                errorMessage = nil
            } catch {
                errorMessage = String(describing: error)
            }
            isClearing = false
            refreshStats()
        }
    }

    private func applyConfiguration() {
        var configuration = DiagnosticLogConfiguration()
        configuration.minimumLevel = minimumLevel.loggerLevel
        configuration.consoleMirrorEnabled = consoleMirrorEnabled
        DiagnosticLogStore.shared.apply(configuration)
    }

    static func makeHandler(label: String) -> DiagnosticLogHandler {
        DiagnosticLogHandler(label: label, store: .shared, logLevel: .debug)
    }

    /// Levels that the Web console bridge forwards to native.
    ///
    /// By default only `warn` / `error` cross the bridge (matching what native
    /// actually records today). Verbose mode forwards everything.
    static var consoleForwardingLevels: [String] {
        if UserDefaults.standard.bool(forKey: Keys.consoleVerbose) {
            return ["log", "debug", "info", "warn", "error"]
        }
        return ["warn", "error"]
    }
}

enum TemporaryDiagnosticsBootstrap {
    @MainActor
    static func install() {
        LoggingSystem.bootstrap { label in
            TemporaryDiagnosticsController.makeHandler(label: label)
        }
        TemporaryDiagnosticsController.shared.activate()
    }
}

extension DiagnosticLogStore {
    /// Records a lightweight structured performance event.
    func event(_ name: String, category: String = "performance", metrics: [String: String] = [:]) {
        let metadata = metrics.isEmpty
            ? nil
            : metrics.mapValues { Logger.MetadataValue.string($0) }
        record(level: .info, category: category, event: name, message: name, metadata: metadata)
    }

    /// Records a correlated agent event. `correlation` carries run/turn/tool ids;
    /// `metrics` carries bounded structural summaries. `preview` is optional
    /// free text and must already be consent-gated by the caller.
    func agentEvent(
        _ name: String,
        level: Logger.Level = .info,
        correlation: [String: String] = [:],
        metrics: [String: String] = [:],
        preview: String? = nil
    ) {
        var combined = correlation
        for (key, value) in metrics { combined[key] = value }
        let metadata = combined.isEmpty
            ? nil
            : combined.mapValues { Logger.MetadataValue.string($0) }
        let message: String
        if let preview, !preview.isEmpty {
            message = "\(name)\n\(preview)"
        } else {
            message = name
        }
        record(level: level, category: "agent", event: name, message: message, metadata: metadata)
    }
}

#endif
