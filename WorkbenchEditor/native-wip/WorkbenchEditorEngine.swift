//
//  WorkbenchEditorEngine.swift
//  ExcalidrawZ
//
//  工作台的编辑器引擎:打包在 App 里的 VS Code(monaco-vscode-api,见仓库的
//  WorkbenchEditor/),由本机回环地址上的 HTTP 服务提供,放在一个共享的 WKWebView 里。
//  只渲染 VS Code 的编辑区,标签、路径、按钮都是原生的。
//
//  文件走 `wbfs` 消息:VS Code 读写 /remote/<主机>/… 和 /ipad/…,这里转成 SFTP
//  或本机文件操作。编辑器的状态(未保存、当前文件)通过 `wbevent` 回到原生。
//

#if os(iOS)
import SwiftUI
import WebKit
import FlyingFox

@MainActor
final class WorkbenchEditorEngine: NSObject, ObservableObject {
    static let shared = WorkbenchEditorEngine()

    enum State: Equatable {
        case idle
        case loading
        case ready
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    /// Paths (agent form) with unsaved edits.
    @Published private(set) var dirtyPaths: Set<String> = []
    @Published private(set) var activePath: String?

    let webView: WKWebView
    private var server: HTTPServer?
    private var queued: [String] = []
    private var isDark = false

    #if DEBUG
    private static let port: UInt16 = 8496
    #else
    private static let port: UInt16 = 8497
    #endif

    /// The built engine, if this build of the app includes it.
    static var bundleDirectory: URL? {
        guard let folder = Bundle.main.url(forResource: "WorkbenchEditor", withExtension: nil) else { return nil }
        let dist = folder.appendingPathComponent("dist", isDirectory: true)
        return FileManager.default.fileExists(atPath: dist.appendingPathComponent("index.html").path) ? dist : nil
    }

    static var isAvailable: Bool { bundleDirectory != nil }

    private override init() {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        let proxy = WeakMessageProxy(target: self)
        configuration.userContentController.addScriptMessageHandler(proxy, contentWorld: .page, name: "wbfs")
        configuration.userContentController.add(proxy, name: "wbevent")
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        #if DEBUG
        if #available(iOS 16.4, *) { webView.isInspectable = true }
        #endif
    }

    // MARK: - Lifecycle

    func startIfNeeded(dark: Bool) {
        isDark = dark
        switch state {
            case .loading, .ready: return
            case .idle, .failed: break
        }
        guard Self.isAvailable else {
            state = .failed(String(localizable: .workbenchEditorMissing))
            return
        }
        state = .loading
        Task {
            do {
                try await startServer()
                var components = URLComponents(string: "http://127.0.0.1:\(Self.port)/index.html")!
                components.queryItems = [URLQueryItem(name: "theme", value: dark ? "dark" : "light")]
                webView.load(URLRequest(url: components.url!))
            } catch {
                state = .failed(error.localizedDescription)
            }
        }
    }

    private func startServer() async throws {
        guard server == nil else { return }
        let server = HTTPServer(address: try .inet(ip4: "127.0.0.1", port: Self.port), logger: ExcalidrawServerLogger())
        await server.appendRoute(
            "GET /*",
            to: .directory(for: .main, subPath: "WorkbenchEditor/dist", serverPath: "")
        )
        self.server = server
        Task { try? await server.run() }
        try await server.waitUntilListening(timeout: 5)
    }

    func setDark(_ dark: Bool) {
        guard dark != isDark else { return }
        isDark = dark
        call("exz.setTheme(\(dark))")
    }

    // MARK: - Commands

    func open(_ path: String, line: Int? = nil) {
        var options = "{}"
        if let line { options = "{ line: \(line) }" }
        call("exz.open(\(Self.json(path)), \(options))")
        activePath = path
    }

    func preview(_ path: String) {
        call("exz.preview(\(Self.json(path)))")
        activePath = path
    }

    func diff(original: String, modified: String, title: String) {
        call("exz.diff(\(Self.json(original)), \(Self.json(modified)), \(Self.json(title)))")
    }

    func save() {
        call("exz.save()")
    }

    /// A file changed outside the editor (agent write, upload); the editor reloads it.
    func fileChanged(_ path: String) {
        guard state == .ready else { return }
        call("exz.changed(\(Self.json(path)))")
    }

    /// What is selected in the editor, for "发给 Agent".
    func selection() async -> (path: String, startLine: Int, endLine: Int, text: String)? {
        guard state == .ready else { return nil }
        guard let value = try? await webView.callAsyncJavaScript("return exz.selection()", contentWorld: .page),
              let dict = value as? [String: Any],
              let path = dict["path"] as? String else { return nil }
        return (
            path,
            (dict["startLine"] as? Int) ?? 1,
            (dict["endLine"] as? Int) ?? 1,
            (dict["text"] as? String) ?? ""
        )
    }

    private func call(_ script: String) {
        guard state == .ready else {
            queued.append(script)
            return
        }
        webView.evaluateJavaScript(script) { _, error in
            if let error { workbenchEditorLog.warning("editor call failed: \(error.localizedDescription)") }
        }
    }

    private static func json(_ string: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [string])) ?? Data("[\"\"]".utf8)
        let array = String(decoding: data, as: UTF8.self)
        return String(array.dropFirst().dropLast())
    }

    // MARK: - Events from the editor

    fileprivate func handleEvent(_ body: [String: Any]) {
        switch body["event"] as? String {
            case "ready":
                state = .ready
                let pending = queued
                queued = []
                pending.forEach(call)
            case "dirty":
                guard let path = body["path"] as? String else { return }
                if body["dirty"] as? Bool == true { dirtyPaths.insert(path) } else { dirtyPaths.remove(path) }
            case "saved":
                guard let path = body["path"] as? String else { return }
                dirtyPaths.remove(path)
                NotificationCenter.default.post(name: .workbenchEditorDidSave, object: path)
            case "active":
                activePath = body["path"] as? String
            default:
                break
        }
    }

    fileprivate func handleFileRequest(_ body: [String: Any]) async -> (Any?, String?) {
        guard let op = body["op"] as? String, let path = body["path"] as? String else {
            return (nil, "EINVAL: bad request")
        }
        do {
            let result = try await WorkbenchEditorFiles.perform(op, path: path, body: body)
            return (result, nil)
        } catch let error as WorkbenchEditorFiles.FileError {
            return (nil, error.message)
        } catch {
            return (nil, "EUNAVAILABLE: \(RemoteSSHSession.describe(error))")
        }
    }
}

extension Notification.Name {
    /// Object: the saved file's agent path.
    static let workbenchEditorDidSave = Notification.Name("WorkbenchEditorDidSave")
}

import OSLog
let workbenchEditorLog = Logger(subsystem: "com.meng.dshipad", category: "WorkbenchEditor")

/// Keeps WKUserContentController from retaining the engine.
@MainActor
private final class WeakMessageProxy: NSObject, WKScriptMessageHandler, WKScriptMessageHandlerWithReply {
    weak var target: WorkbenchEditorEngine?

    init(target: WorkbenchEditorEngine) {
        self.target = target
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else { return }
        target?.handleEvent(body)
    }

    func userContentController(
        _ controller: WKUserContentController,
        didReceive message: WKScriptMessage,
        replyHandler: @escaping (Any?, String?) -> Void
    ) {
        guard let body = message.body as? [String: Any] else {
            replyHandler(nil, "EINVAL: bad request")
            return
        }
        Task { @MainActor [weak target] in
            guard let target else {
                replyHandler(nil, "EUNAVAILABLE: editor closed")
                return
            }
            let (result, error) = await target.handleFileRequest(body)
            replyHandler(result, error)
        }
    }
}
#endif
