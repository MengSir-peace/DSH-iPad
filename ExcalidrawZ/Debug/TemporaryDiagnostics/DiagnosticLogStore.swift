//
//  DiagnosticLogStore.swift
//  ExcalidrawZ
//
//  TEMPORARY diagnostics helper. Delete together with TemporaryDiagnostics/.
//
//  Design notes:
//  - Callers only pay a policy check, redaction and a locked array append.
//  - JSON encoding and file IO happen on a private serial queue in batches.
//  - The in-memory buffer is bounded; on overflow records are dropped and counted.
//  - Files rotate by size and old files are pruned by total size / file count.
//

#if DEBUG || TEMP_DIAGNOSTICS

import Foundation
import Logging

struct DiagnosticLogRecord: Codable, Sendable {
    var timestamp: Date
    var uptime: Double
    var session: String
    var seq: UInt64
    var level: String
    var category: String
    var event: String?
    var message: String
    var metadata: [String: String]?
}

struct DiagnosticLogStats: Sendable, Equatable {
    var isRecording = false
    var totalBytes = 0
    var fileCount = 0
    var pendingRecords = 0
    var droppedRecords = 0
    var lastError: String?
    var directoryPath = ""
    var sessionID = ""
}

struct DiagnosticLogConfiguration: Sendable, Equatable {
    var minimumLevel: Logger.Level = .debug
    var allowedCategories: Set<String> = []
    var consoleMirrorEnabled = true
    var maxFileBytes = 5 * 1024 * 1024
    var maxTotalBytes = 30 * 1024 * 1024
    var maxFiles = 12
    var maxBufferRecords = 4_096
    var flushThresholdRecords = 128
    var flushInterval: TimeInterval = 1
}

final class DiagnosticLogStore: @unchecked Sendable {
    static let shared = DiagnosticLogStore()

    private let bufferLock = NSLock()
    private let writeQueue = DispatchQueue(label: "app.excalidrawz.temporary-diagnostics", qos: .utility)

    private var configuration = DiagnosticLogConfiguration()
    private var recordingEnabled = false
    private var pending: [DiagnosticLogRecord] = []
    private var droppedRecords = 0
    private var sequence: UInt64 = 0
    private var sessionID = ""
    private var lastError: String?

    private var timer: DispatchSourceTimer?
    private var flushScheduled = false

    private var currentFileHandle: FileHandle?
    private var currentFileURL: URL?
    private var currentFileBytes = 0

    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private lazy var fileTimestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    /// Called on the private write queue whenever stats change.
    var onStatsChange: (@Sendable (DiagnosticLogStats) -> Void)?

    let directory: URL

    private init() {
        let base = AppDirectories.applicationSupport
        self.directory = base.appendingPathComponent("TemporaryDiagnostics", isDirectory: true)
        prepareDirectory()
    }

    // MARK: - Public control

    func apply(_ configuration: DiagnosticLogConfiguration) {
        bufferLock.lock()
        self.configuration = configuration
        bufferLock.unlock()
    }

    var isConsoleMirrorEnabled: Bool {
        configurationSnapshot().consoleMirrorEnabled
    }

    func startRecording() {
        bufferLock.lock()
        if !recordingEnabled {
            recordingEnabled = true
            sessionID = Self.makeSessionID()
        }
        bufferLock.unlock()
        startTimerIfNeeded()
        publishStats()
    }

    func stopRecording() {
        bufferLock.lock()
        recordingEnabled = false
        bufferLock.unlock()
        writeQueue.async { [weak self] in
            guard let self else { return }
            try? self.flushOnQueue()
            self.closeFileOnQueue()
            self.publishStatsOnQueue()
        }
    }

    func record(
        level: Logger.Level,
        category: String,
        event: String? = nil,
        message: String,
        metadata: Logger.Metadata? = nil
    ) {
        bufferLock.lock()
        guard recordingEnabled else {
            bufferLock.unlock()
            return
        }
        let configuration = self.configuration
        guard level >= configuration.minimumLevel else {
            bufferLock.unlock()
            return
        }
        if !configuration.allowedCategories.isEmpty,
           !configuration.allowedCategories.contains(category) {
            bufferLock.unlock()
            return
        }

        if pending.count >= configuration.maxBufferRecords {
            droppedRecords += 1
            bufferLock.unlock()
            scheduleFlush()
            return
        }

        sequence &+= 1
        let record = DiagnosticLogRecord(
            timestamp: Date(),
            uptime: ProcessInfo.processInfo.systemUptime,
            session: sessionID,
            seq: sequence,
            level: Self.label(for: level),
            category: category,
            event: event,
            message: DiagnosticRedactor.redact(message),
            metadata: Self.redact(metadata)
        )
        pending.append(record)
        let shouldFlush = pending.count >= configuration.flushThresholdRecords
        bufferLock.unlock()

        if shouldFlush {
            scheduleFlush()
        }
    }

    /// Writes the pending buffer now and returns once it is on disk, instead
    /// of waiting for the batch threshold or the timer. For events that may
    /// be followed by a crash, whose last records would otherwise be lost.
    /// Must not be called from the write queue itself.
    func flushNow() {
        writeQueue.sync {
            try? flushOnQueue()
        }
    }

    func currentStats() -> DiagnosticLogStats {
        bufferLock.lock()
        let isRecording = recordingEnabled
        let pendingCount = pending.count
        let dropped = droppedRecords
        let session = sessionID
        let error = lastError
        bufferLock.unlock()

        let (totalBytes, fileCount) = directoryUsage()
        return DiagnosticLogStats(
            isRecording: isRecording,
            totalBytes: totalBytes,
            fileCount: fileCount,
            pendingRecords: pendingCount,
            droppedRecords: dropped,
            lastError: error,
            directoryPath: directory.path,
            sessionID: session
        )
    }

    func exportSnapshot() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            writeQueue.async {
                do {
                    try self.flushOnQueue()
                    let url = try self.mergeFilesForExportOnQueue()
                    continuation.resume(returning: url)
                } catch {
                    self.setLastError(error)
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func clear() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            writeQueue.async {
                self.closeFileOnQueue()
                let files = self.sessionFiles()
                for file in files {
                    try? FileManager.default.removeItem(at: file)
                }
                self.bufferLock.lock()
                self.pending.removeAll(keepingCapacity: true)
                self.droppedRecords = 0
                self.lastError = nil
                self.bufferLock.unlock()
                self.publishStatsOnQueue()
                continuation.resume(returning: ())
            }
        }
    }

    // MARK: - Flush / write (write queue only)

    private func scheduleFlush() {
        bufferLock.lock()
        if flushScheduled {
            bufferLock.unlock()
            return
        }
        flushScheduled = true
        bufferLock.unlock()
        writeQueue.async { [weak self] in
            guard let self else { return }
            self.bufferLock.lock()
            self.flushScheduled = false
            self.bufferLock.unlock()
            try? self.flushOnQueue()
        }
    }

    private func flushOnQueue() throws {
        bufferLock.lock()
        let batch = pending
        pending.removeAll(keepingCapacity: true)
        bufferLock.unlock()

        guard !batch.isEmpty else { return }

        do {
            try ensureFileOpenOnQueue()
            var data = Data()
            for record in batch {
                data.append(try encoder.encode(record))
                data.append(0x0A)
            }
            try writeOnQueue(data)
            setLastError(nil)
        } catch {
            setLastError(error)
            throw error
        }
        publishStatsOnQueue()
    }

    private func writeOnQueue(_ data: Data) throws {
        guard let handle = currentFileHandle else {
            throw CocoaError(.fileNoSuchFile)
        }

        let maxFileBytes = configurationSnapshot().maxFileBytes
        if currentFileBytes > 0, currentFileBytes + data.count > maxFileBytes {
            closeFileOnQueue()
            enforceRetentionOnQueue()
            try ensureFileOpenOnQueue()
            guard let reopened = currentFileHandle else {
                throw CocoaError(.fileNoSuchFile)
            }
            try reopened.write(contentsOf: data)
            currentFileBytes += data.count
            return
        }

        try handle.write(contentsOf: data)
        currentFileBytes += data.count
    }

    private func ensureFileOpenOnQueue() throws {
        guard currentFileHandle == nil else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let stamp = fileTimestampFormatter.string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let url = directory.appendingPathComponent(
            "session-\(stamp)-\(UUID().uuidString.prefix(8)).jsonl"
        )
        if !FileManager.default.fileExists(atPath: url.path) {
            _ = FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: url)
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
        _ = try handle.seek(toOffset: UInt64(size))
        currentFileHandle = handle
        currentFileURL = url
        currentFileBytes = size
    }

    private func closeFileOnQueue() {
        try? currentFileHandle?.close()
        currentFileHandle = nil
        currentFileURL = nil
        currentFileBytes = 0
    }

    private func enforceRetentionOnQueue() {
        let configuration = configurationSnapshot()
        let files = sessionFiles()
        guard files.count > configuration.maxFiles else { return }

        let sorted = files.sorted { lhs, rhs in
            let lhsDate = (try? lhs.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            let rhsDate = (try? rhs.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            return lhsDate < rhsDate
        }

        var total = sorted.reduce(0) { partial, url in
            partial + ((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }

        var index = 0
        while (sorted.count - index) > configuration.maxFiles || total > configuration.maxTotalBytes,
              index < sorted.count {
            let url = sorted[index]
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            try? FileManager.default.removeItem(at: url)
            total -= size
            index += 1
        }
    }

    private func mergeFilesForExportOnQueue() throws -> URL {
        let files = sessionFiles().sorted { lhs, rhs in
            let lhsDate = (try? lhs.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            let rhsDate = (try? rhs.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            return lhsDate < rhsDate
        }

        guard !files.isEmpty else {
            throw DiagnosticLogError.noLogsAvailable
        }

        let exportDirectory = try FileManager.default.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: directory,
            create: true
        )
        let stamp = fileTimestampFormatter.string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let destination = exportDirectory.appendingPathComponent("excalidrawz-diagnostics-\(stamp).jsonl")
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }

        for file in files {
            let data = try Data(contentsOf: file, options: [.mappedIfSafe])
            try output.write(contentsOf: data)
            if data.last != 0x0A {
                try output.write(contentsOf: Data([0x0A]))
            }
        }
        return destination
    }

    // MARK: - Timer

    private func startTimerIfNeeded() {
        guard timer == nil else { return }
        let interval = configurationSnapshot().flushInterval
        let timer = DispatchSource.makeTimerSource(queue: writeQueue)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.bufferLock.lock()
            let enabled = self.recordingEnabled
            self.bufferLock.unlock()
            guard enabled else { return }
            try? self.flushOnQueue()
            self.enforceRetentionOnQueue()
        }
        timer.resume()
        self.timer = timer
    }

    // MARK: - Helpers

    private func prepareDirectory() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableDirectory = directory
        try? mutableDirectory.setResourceValues(values)
    }

    private func configurationSnapshot() -> DiagnosticLogConfiguration {
        bufferLock.lock()
        defer { bufferLock.unlock() }
        return configuration
    }

    private func sessionFiles() -> [URL] {
        (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.creationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ))?.filter { $0.pathExtension == "jsonl" } ?? []
    }

    private func directoryUsage() -> (bytes: Int, count: Int) {
        let files = sessionFiles()
        let total = files.reduce(0) { partial, url in
            partial + ((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return (total, files.count)
    }

    private func publishStats() {
        writeQueue.async { [weak self] in
            self?.publishStatsOnQueue()
        }
    }

    private func publishStatsOnQueue() {
        guard let onStatsChange else { return }
        let stats = currentStats()
        onStatsChange(stats)
    }

    private func setLastError(_ error: Error?) {
        bufferLock.lock()
        lastError = error.map { String(describing: $0) }
        bufferLock.unlock()
    }

    private static func makeSessionID() -> String {
        UUID().uuidString.prefix(8).lowercased() + "-" + String(Int(Date().timeIntervalSince1970))
    }

    private static func label(for level: Logger.Level) -> String {
        switch level {
            case .trace: return "trace"
            case .debug: return "debug"
            case .info: return "info"
            case .notice: return "notice"
            case .warning: return "warning"
            case .error: return "error"
            case .critical: return "critical"
        }
    }

    private static func redact(_ metadata: Logger.Metadata?) -> [String: String]? {
        guard let metadata, !metadata.isEmpty else { return nil }
        var result: [String: String] = [:]
        for (key, value) in metadata {
            result[key] = DiagnosticRedactor.redactMetadataValue(String(describing: value))
        }
        return result
    }
}

enum DiagnosticLogError: LocalizedError {
    case noLogsAvailable

    var errorDescription: String? {
        switch self {
            case .noLogsAvailable:
                return "No diagnostic logs are available to export yet."
        }
    }
}

#endif
