//
//  WorkbenchWebPreview.swift
//  ExcalidrawZ
//
//  SVG and HTML drawn by WebKit, locked down the way mail clients and file
//  previewers do it for content they did not write: page scripts off, every
//  http(s)/ftp/ws load blocked by a content rule list, a non-persistent data
//  store, no base URL, link taps swallowed. An SVG is shown through <img>, which
//  by specification never runs scripts or loads anything. A switch shows the source.
//

import SwiftUI
import WebKit

struct WorkbenchWebPreviewView: View {
    let document: WorkbenchWebDocument
    @State private var showsSource = false

    var body: some View {
        VStack(spacing: 0) {
            WorkbenchModeBar(
                showsSource: $showsSource,
                detail: String(localizable: .workbenchWebSandboxNote)
            )
            if showsSource {
                WorkbenchCodeView(text: document.text, truncated: false, language: "xml")
            } else {
                WorkbenchSandboxedWeb(document: document)
            }
        }
    }
}

private struct WorkbenchSandboxedWeb: View {
    let document: WorkbenchWebDocument
    @State private var rules: WKContentRuleList?
    @State private var unavailable = false

    var body: some View {
        if let rules {
            WorkbenchWebView(document: document, rules: rules)
        } else if unavailable {
            // Never render without the network block.
            WorkbenchMessageView(
                systemImage: "exclamationmark.shield",
                title: String(localizable: .workbenchPreviewFailed),
                message: String(localizable: .workbenchWebUnavailable)
            )
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .task {
                    rules = await WorkbenchWebRules.shared()
                    unavailable = rules == nil
                }
        }
    }
}

@MainActor
enum WorkbenchWebRules {
    private static var cached: WKContentRuleList?

    /// One rule per scheme: WebKit's `url-filter` has no alternation.
    private static let json = """
    [{"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}},
     {"trigger":{"url-filter":"^wss?://"},"action":{"type":"block"}},
     {"trigger":{"url-filter":"^ftp://"},"action":{"type":"block"}}]
    """

    static func shared() async -> WKContentRuleList? {
        if let cached { return cached }
        let list = try? await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "WorkbenchBlockNetwork",
            encodedContentRuleList: json
        )
        cached = list
        return list
    }
}

private struct WorkbenchWebView: UIViewRepresentable {
    let document: WorkbenchWebDocument
    let rules: WKContentRuleList

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        let preferences = WKWebpagePreferences()
        preferences.allowsContentJavaScript = false
        configuration.defaultWebpagePreferences = preferences
        configuration.websiteDataStore = .nonPersistent()
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.userContentController.add(rules)
        let web = WKWebView(frame: .zero, configuration: configuration)
        web.navigationDelegate = context.coordinator
        web.allowsLinkPreview = false
        load(document, into: web, coordinator: context.coordinator)
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        load(document, into: web, coordinator: context.coordinator)
    }

    private func load(_ document: WorkbenchWebDocument, into web: WKWebView, coordinator: Coordinator) {
        // A cheap fingerprint: hashing megabytes on every SwiftUI update would not be.
        let token = document.data.count &+ document.data.prefix(2048).hashValue &+ document.data.suffix(2048).hashValue
        guard coordinator.loadedToken != token else { return }
        coordinator.loadedToken = token
        if document.isSVG {
            web.isOpaque = true
            web.backgroundColor = .white
            web.scrollView.backgroundColor = .white
            web.loadHTMLString(Self.svgPage(document.data), baseURL: nil)
        } else {
            web.loadHTMLString(document.text, baseURL: nil)
        }
    }

    /// An SVG on a white page (its strokes are often black), fitted to the view and
    /// pinch-zoomable.
    private static func svgPage(_ svg: Data) -> String {
        """
        <!doctype html><html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1, minimum-scale=0.2, maximum-scale=10">
        <style>html,body{margin:0;height:100%;background:#fff}
        body{display:flex;align-items:center;justify-content:center}
        img{max-width:100%;max-height:100vh}</style></head>
        <body><img src="data:image/svg+xml;base64,\(svg.base64EncodedString())"></body></html>
        """
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var loadedToken: Int?

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            // Only the document itself and in-page anchors; no link leaves the preview.
            if navigationAction.navigationType == .linkActivated, navigationAction.request.url?.scheme != "about" {
                decisionHandler(.cancel)
            } else {
                decisionHandler(.allow)
            }
        }
    }
}
