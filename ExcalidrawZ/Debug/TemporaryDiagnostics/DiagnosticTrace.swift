//
//  DiagnosticTrace.swift
//  ExcalidrawZ
//
//  Millisecond-resolution lifecycle events (crash capture ready, active /
//  background, memory samples) for the temporary diagnostics log, to tell a
//  memory kill from a crash. DEBUG only; every call is a no-op otherwise.
//  Events print with a monotonic `t=+<ms>` timestamp and the `[Trace]` prefix.
//

import Foundation

enum DiagnosticTrace {
    /// Monotonic-ms log for one stage. `minInterval` (seconds) rate-limits
    /// noisy stages (per stage name); lifecycle events should pass 0.
    /// Emits to the Xcode console (print) AND the in-app diagnostic
    /// recording (category `Trace`).
    static func log(_ stage: String, _ detail: String = "", minInterval: Double = 0.1) {
        #if DEBUG
        lock.lock()
        let now = ProcessInfo.processInfo.systemUptime * 1000
        if baseMs == nil { baseMs = now }
        if minInterval > 0, let last = lastLogMs[stage], now - last < minInterval * 1000 {
            lock.unlock()
            return
        }
        lastLogMs[stage] = now
        let t = now - (baseMs ?? now)
        lock.unlock()
        let line = "[Trace] t=+\(String(format: "%8.1f", t))ms \(stage) \(detail)"
        print(line)
        DiagnosticLogStore.shared.record(
            level: .debug,
            category: "Trace",
            message: line
        )
        #endif
    }

    /// `log`, then write the pending buffer to disk immediately. Use for
    /// events that may be followed by a crash.
    /// `limit` caps how many times a stage flushes per process, so a stage
    /// that runs per row does not turn into a disk write per row. iOS entries
    /// carry the memory footprint (`mem=`), to tell a memory kill from a crash.
    static func logAndFlush(_ stage: String, _ detail: String = "", limit: Int = .max) {
        #if DEBUG
        lock.lock()
        let count = (flushCounts[stage] ?? 0) + 1
        flushCounts[stage] = count
        lock.unlock()
        guard count <= limit else { return }
        let memory = "mem=\(CrashCapture.footprintMB())MB"
        let annotated = detail.isEmpty ? memory : "\(detail) \(memory)"
        log(stage, annotated, minInterval: 0)
        DiagnosticLogStore.shared.flushNow()
        #endif
    }

    #if DEBUG
    private static let lock = NSLock()
    private static var baseMs: Double?
    private static var lastLogMs: [String: Double] = [:]
    private static var flushCounts: [String: Int] = [:]
    #endif
}
