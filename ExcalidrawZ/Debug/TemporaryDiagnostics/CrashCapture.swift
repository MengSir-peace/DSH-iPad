//
//  CrashCapture.swift
//  ExcalidrawZ
//
//  TEMPORARY diagnostics helper (DEBUG, iOS only). Delete together with
//  TemporaryDiagnostics/.
//
//  Records how the previous run died, so a crash shows up in the exported
//  diagnostic log without needing Xcode attached:
//
//  - Fatal signals (Swift runtime traps, bad memory access, abort) and
//    uncaught Objective-C exceptions write the signal/exception and a call
//    stack to a file that was opened at launch.
//  - stderr is redirected to a file, which keeps Swift's "Fatal error: ..."
//    text, the one thing a signal alone cannot tell you.
//  - A marker file lives while the app is active. If the next launch finds
//    the marker but no crash record, the process was killed without a signal
//    (memory pressure or watchdog), which no handler can observe.
//
//  Next launch, the leftovers are written into the diagnostic log under the
//  `Crash` category and cleared.
//
//  The signal handler is not strictly async-signal-safe (it formats strings
//  and asks Foundation for a call stack). That is a deliberate trade for
//  readable output in a debug-only tool.
//

#if DEBUG && os(iOS)

import Foundation
import Logging
import UIKit

enum CrashCapture {
    private static var didStart = false
    private static var stderrTrimTimer: DispatchSourceTimer?
    private static var memorySampleTimer: DispatchSourceTimer?

    static func start() {
        guard !didStart else { return }
        didStart = true

        let directory = crashDirectory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        // Report only when the log is recording; otherwise the report would be
        // dropped, and the leftovers should survive until it is.
        if DiagnosticLogStore.shared.currentStats().isRecording {
            reportPreviousSession()
            resetFile(crashLogURL)
            resetFile(stderrLogURL)
        }

        installCrashFile()
        redirectStderr()
        installHandlers()
        trackActiveMarker()
        DiagnosticTrace.logAndFlush("crash.capture.ready")
    }

    /// Physical memory footprint in MB, the figure jetsam judges. -1 on failure.
    static func footprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return -1 }
        return Int(info.phys_footprint / 1_048_576)
    }

    // MARK: - Files

    private static var crashDirectory: URL {
        DiagnosticLogStore.shared.directory
            .deletingLastPathComponent()
            .appendingPathComponent("TemporaryDiagnosticsCrash", isDirectory: true)
    }

    private static var crashLogURL: URL { crashDirectory.appendingPathComponent("crash.log") }
    private static var stderrLogURL: URL { crashDirectory.appendingPathComponent("stderr.log") }
    private static var markerURL: URL { crashDirectory.appendingPathComponent("running.marker") }

    private static func resetFile(_ url: URL) {
        FileManager.default.createFile(atPath: url.path, contents: nil)
    }

    private static func tail(of url: URL, maxBytes: Int) -> String {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return "" }
        return String(decoding: data.suffix(maxBytes), as: UTF8.self)
    }

    // MARK: - Previous session

    private static func reportPreviousSession() {
        let crash = tail(of: crashLogURL, maxBytes: 24 * 1024)
        let stderr = tail(of: stderrLogURL, maxBytes: 8 * 1024)
        let hadMarker = FileManager.default.fileExists(atPath: markerURL.path)

        let message: String
        if !crash.isEmpty {
            message = "previous session crashed\n\(crash)\n--- stderr tail ---\n\(stderr)"
        } else if hadMarker {
            message = "previous session ended without a signal while active "
                + "(likely memory pressure or a watchdog kill)\n--- stderr tail ---\n\(stderr)"
        } else {
            return
        }
        DiagnosticLogStore.shared.record(
            level: .error,
            category: "Crash",
            event: "previous-session",
            message: message
        )
        DiagnosticLogStore.shared.flushNow()
    }

    // MARK: - Capture

    private static func installCrashFile() {
        gCrashFD = open(crashLogURL.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
    }

    private static func redirectStderr() {
        resetFile(stderrLogURL)
        gStderrFD = open(stderrLogURL.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        guard gStderrFD >= 0 else { return }
        dup2(gStderrFD, STDERR_FILENO)

        // Chatty stderr (system logging) must not grow without bound.
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + 30, repeating: 30)
        timer.setEventHandler {
            if gStderrFD >= 0, lseek(gStderrFD, 0, SEEK_END) > 512 * 1024 {
                _ = ftruncate(gStderrFD, 0)
            }
        }
        timer.resume()
        stderrTrimTimer = timer
    }

    private static func installHandlers() {
        // A stack overflow leaves no stack to run the handler on.
        let altStackSize = 128 * 1024
        let altStack = UnsafeMutableRawPointer.allocate(byteCount: altStackSize, alignment: 16)
        var stack = stack_t(ss_sp: altStack, ss_size: altStackSize, ss_flags: 0)
        sigaltstack(&stack, nil)

        let signals: [Int32] = [SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGABRT, SIGTRAP, SIGSYS]
        for signalNumber in signals {
            var action = sigaction()
            action.__sigaction_u = unsafeBitCast(
                crashSignalHandler as @convention(c) (Int32) -> Void,
                to: __sigaction_u.self
            )
            action.sa_flags = SA_ONSTACK
            sigemptyset(&action.sa_mask)
            sigaction(signalNumber, &action, nil)
        }

        gPreviousExceptionHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler(crashExceptionHandler)
    }

    // MARK: - Active marker

    private static func trackActiveMarker() {
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            FileManager.default.createFile(atPath: CrashCapture.markerURL.path, contents: nil)
            DiagnosticTrace.logAndFlush("app.active")
            startMemorySampling()
        }
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            try? FileManager.default.removeItem(at: CrashCapture.markerURL)
            DiagnosticTrace.logAndFlush("app.background")
            stopMemorySampling()
        }
        center.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            try? FileManager.default.removeItem(at: CrashCapture.markerURL)
        }
        if UIApplication.shared.applicationState == .active {
            FileManager.default.createFile(atPath: markerURL.path, contents: nil)
            startMemorySampling()
        }
    }

    /// One `mem.sample` per minute while the app is active, so an idle
    /// session still shows whether the footprint creeps up.
    private static func startMemorySampling() {
        guard memorySampleTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 60, repeating: 60)
        timer.setEventHandler {
            DiagnosticTrace.log("mem.sample", "mem=\(footprintMB())MB", minInterval: 0)
        }
        timer.resume()
        memorySampleTimer = timer
    }

    private static func stopMemorySampling() {
        memorySampleTimer?.cancel()
        memorySampleTimer = nil
    }
}

// MARK: - Handler state
//
// Globals, because the C handlers cannot capture context. All are touched at
// install time so their lazy initialization has already run when a crash hits.

private var gCrashFD: Int32 = -1
private var gStderrFD: Int32 = -1
private var gHandlingCrash = false
private var gPreviousExceptionHandler: NSUncaughtExceptionHandler?

private func crashWrite(_ text: String) {
    guard gCrashFD >= 0 else { return }
    text.withCString { pointer in
        _ = write(gCrashFD, pointer, strlen(pointer))
    }
}

private func signalName(_ signalNumber: Int32) -> String {
    switch signalNumber {
    case SIGSEGV: return "SIGSEGV"
    case SIGBUS: return "SIGBUS"
    case SIGILL: return "SIGILL"
    case SIGFPE: return "SIGFPE"
    case SIGABRT: return "SIGABRT"
    case SIGTRAP: return "SIGTRAP"
    case SIGSYS: return "SIGSYS"
    default: return "SIG\(signalNumber)"
    }
}

private func crashSignalHandler(_ signalNumber: Int32) {
    if !gHandlingCrash {
        gHandlingCrash = true
        crashWrite("=== SIGNAL \(signalName(signalNumber)) main=\(Thread.isMainThread) mem=\(CrashCapture.footprintMB())MB\n")
        crashWrite(Thread.callStackSymbols.joined(separator: "\n"))
        crashWrite("\n=== END\n")
    }
    // Hand the crash back to the system so it still produces its own report.
    _ = signal(signalNumber, SIG_DFL)
    raise(signalNumber)
}

private func crashExceptionHandler(_ exception: NSException) {
    crashWrite("=== NSEXCEPTION \(exception.name.rawValue): \(exception.reason ?? "nil")\n")
    crashWrite(exception.callStackSymbols.joined(separator: "\n"))
    crashWrite("\n=== END\n")
    gPreviousExceptionHandler?(exception)
}

#endif
