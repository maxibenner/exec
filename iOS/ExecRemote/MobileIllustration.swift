import SwiftUI
import WebKit

/// A read-only preview. Changing publications discards the previous WebKit realm and its layout.
struct MobileIllustration: View {
    let source: String

    var body: some View {
        IllustrationPreview(source: source).id(source)
    }
}

private struct IllustrationPreview: View {
    let source: String
    @State private var rules: WKContentRuleList?
    @State private var failed = false
    @State private var height: CGFloat = 96

    // Only the content-independent blocker is shared between publications.
    private static let blocker = Task { @MainActor in
        try? await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "Exec-Mobile-Static-Illustration-v1", encodedContentRuleList: IllustrationDocument.rules)
    }

    var body: some View {
        Group {
            if failed {
                Label("This illustration couldn’t be displayed offline.", systemImage: "photo")
                    .font(.callout).foregroundStyle(.secondary)
            } else if let rules {
                // Only the native container scrolls; guest links, file pickers, selection menus
                // and form controls never receive a touch. Bound both the row and backing view.
                ScrollView(.vertical) {
                    StaticWebView(source: source, rules: rules, height: $height, failed: $failed)
                        .frame(height: min(height, 4096)).allowsHitTesting(false)
                    if height > 4096 {
                        Text("Illustration clipped for preview.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .scrollDisabled(height <= 480)
                .frame(height: min(height, 480))
            } else {
                ProgressView().accessibilityLabel("Preparing illustration")
            }
        }
        .task {
            guard source.utf8.count <= 24 * 1024,
                  !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { failed = true; return }
            let compiled = await Self.blocker.value
            guard !Task.isCancelled else { return }
            if let compiled { rules = compiled } else { failed = true }
        }
    }
}

/// The sole URL returns these in-memory bytes once. No path resolution, file access or proxy.
@MainActor private final class IllustrationDocument: NSObject, WKURLSchemeHandler {
    static let url = URL(string: "exec-illustration://render/document")!
    static let rules = #"""
    [{"trigger":{"url-filter":".*"},"action":{"type":"block"}},
     {"trigger":{"url-filter":"^exec-illustration://render/document$","resource-type":["document"]},"action":{"type":"ignore-previous-rules"}}]
    """#
    // sandbox is a response directive (not a meta tag). No sandbox exceptions, including same-origin.
    private static let headers = [
        "Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-store",
        "Content-Security-Policy": "sandbox; default-src 'none'; script-src 'none'; style-src 'unsafe-inline'; frame-src 'none'; form-action 'none'; base-uri 'none'; webrtc 'block'",
        "Permissions-Policy": "camera=(), microphone=(), display-capture=(), geolocation=(), payment=(), fullscreen=(), autoplay=(), clipboard-read=(), clipboard-write=(), web-share=()",
        "X-DNS-Prefetch-Control": "off", "Referrer-Policy": "no-referrer", "X-Content-Type-Options": "nosniff"
    ]
    private var bytes: Data?

    init(source: String) {
        bytes = Data("""
        <!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
        <style>@layer exec-defaults {
          :root {color-scheme:light dark; font: 1em/1.4 -apple-system,system-ui,sans-serif; --exec-label:CanvasText;
            --exec-secondary-label:GrayText; --exec-accent:-apple-system-blue; --exec-separator:-apple-system-separator;
            --exec-series-1:-apple-system-blue; --exec-series-2:-apple-system-orange; --exec-series-3:-apple-system-purple; --exec-series-4:-apple-system-green}
          body {margin:0;color:var(--exec-label)} .exec-card {padding:1em;border:1px solid var(--exec-separator);border-radius:8px}
        }</style>
        \(source)
        """.utf8)
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard task.request.url == Self.url, task.request.httpMethod == "GET", let bytes,
              let response = HTTPURLResponse(url: Self.url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: Self.headers)
        else { task.didFailWithError(URLError(.resourceUnavailable)); return }
        self.bytes = nil
        task.didReceive(response)
        task.didReceive(bytes)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {} // Served synchronously.
}

private struct StaticWebView: UIViewRepresentable {
    let source: String
    let rules: WKContentRuleList
    @Binding var height: CGFloat
    @Binding var failed: Bool

    func makeCoordinator() -> Coordinator { Coordinator(owner: self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.dataDetectorTypes = []
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.userContentController.add(rules)
        config.setURLSchemeHandler(IllustrationDocument(source: source), forURLScheme: "exec-illustration")

        let view = WKWebView(frame: .zero, configuration: config)
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        view.scrollView.isScrollEnabled = false
        view.isUserInteractionEnabled = false
        view.allowsLinkPreview = false
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        context.coordinator.observeSize(of: view)
        view.load(URLRequest(url: IllustrationDocument.url))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {} // Immutable for this source identity.

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.sizeObservation = nil
        view.navigationDelegate = nil
        view.uiDelegate = nil
        view.stopLoading()
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        private enum Phase { case initial, requested, sealed }
        private var phase = Phase.initial
        private let owner: StaticWebView
        var sizeObservation: NSKeyValueObservation?

        init(owner: StaticWebView) { self.owner = owner }

        func observeSize(of view: WKWebView) {
            sizeObservation = view.scrollView.observe(\.contentSize, options: [.new]) { [weak self] _, change in
                guard let h = change.newValue?.height, h.isFinite else { return }
                Task { @MainActor [weak self] in
                    guard let self, sizeObservation != nil else { return }
                    let height = min(4097, max(96, ceil(h)))
                    if owner.height != height { owner.height = height }
                }
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard phase == .initial, action.navigationType == .other, !action.shouldPerformDownload,
                  action.sourceFrame.isMainFrame, action.targetFrame?.isMainFrame == true,
                  action.request.httpMethod == "GET", action.request.url == IllustrationDocument.url else { return .cancel }
            phase = .requested
            return .allow
        }

        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
            guard phase == .requested, response.isForMainFrame, response.canShowMIMEType,
                  response.response.url == IllustrationDocument.url, response.response.mimeType == "text/html" else { return .cancel }
            phase = .sealed
            return .allow
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            if phase != .sealed { owner.failed = true }
        }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { owner.failed = true }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { owner.failed = true }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { owner.failed = true }
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }
        @available(iOS 18.4, *)
        func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                     initiatedByFrame frame: WKFrameInfo) async -> [URL]? { nil }
        func webView(_ webView: WKWebView, requestDeviceOrientationAndMotionPermissionFor origin: WKSecurityOrigin,
                     initiatedByFrame frame: WKFrameInfo) async -> WKPermissionDecision { .deny }
        @available(iOS 27.0, *)
        func webView(_ webView: WKWebView, requestGeolocationPermissionFor origin: WKSecurityOrigin,
                     initiatedBy frame: WKFrameInfo) async -> WKPermissionDecision { .deny }
        func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                     initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision { .deny }
    }
}
