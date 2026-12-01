import AppKit
import WebKit

/// Owns one offline renderer for its lifetime. Moving this view between containers
/// doesn't reload its document. Size (including preferredHeight) belongs to the caller.
@MainActor final class VisualWidgetSurface: NSView {
    private enum Phase { case installingRules, expectingShell, expectingFrame, expectingFrameResponse, sealed, failed }
    private var phase = Phase.installingRules
    private let fallback: NSTextField
    private var webView: WKWebView?

    // Only the fixed, content-independent rule list is shared. In particular there
    // is no shared website store, user content controller, or widget scheme handler.
    private static let rules = Task { @MainActor in
        try? await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "Exec-Offline-Visual-v1", encodedContentRuleList: VisualWidgetDocument.resourceRules)
    }

    init(widget: VisualWidget) {
        let title = widget.title.isEmpty ? "Interactive visual" : widget.title
        let summary = widget.summary.isEmpty ? title : widget.summary
        fallback = NSTextField(wrappingLabelWithString: summary)
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(title)
        setAccessibilityHelp(summary)

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.isLockdownModeEnabled = true
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.preferences.isFraudulentWebsiteWarningEnabled = false // No reputation lookups.
        configuration.preferences.isElementFullscreenEnabled = false
        configuration.preferences.inactiveSchedulingPolicy = .suspend
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.allowsAirPlayForMediaPlayback = false
        configuration.setURLSchemeHandler(VisualWidgetDocument(widget: widget, fallback: summary),
                                          forURLScheme: VisualWidgetDocument.scheme)
        let view = LocalWidgetWebView(frame: bounds, configuration: configuration)
        view.autoresizingMask = [.width, .height]
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsLinkPreview = false
        view.underPageBackgroundColor = .textBackgroundColor
        view.setAllMediaPlaybackSuspended(true, completionHandler: nil)
        view.unregisterDraggedTypes()
        view.isHidden = true
        addSubview(view)
        webView = view

        fallback.textColor = .secondaryLabelColor
        fallback.translatesAutoresizingMaskIntoConstraints = false
        addSubview(fallback)
        NSLayoutConstraint.activate([
            fallback.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            fallback.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            fallback.topAnchor.constraint(equalTo: topAnchor, constant: 8)
        ])

        Task { [weak self] in
            let rules = await Self.rules.value
            guard let self, self.phase == .installingRules, let view = self.webView else { return }
            guard let rules else { self.showFallback(); return }
            view.configuration.userContentController.add(rules)
            self.phase = .expectingShell
            view.load(URLRequest(url: VisualWidgetDocument.shell))
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Use init(widget:)") }

    private func showFallback() {
        phase = .failed
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
        webView?.stopLoading()
        webView?.removeFromSuperview()
        webView = nil
        fallback.isHidden = false
    }
}

extension VisualWidgetSurface: WKNavigationDelegate, WKUIDelegate {
    // Two one-shot navigations, both initiated by the host. A popup has no
    // targetFrame. Subsequent links, redirects, reloads and downloads all fail shut.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard action.navigationType == .other, !action.shouldPerformDownload,
              action.sourceFrame.isMainFrame, let target = action.targetFrame,
              action.request.httpMethod == "GET" else { return .cancel }
        switch (phase, target.isMainFrame, action.request.url) {
        case (.expectingShell, true, VisualWidgetDocument.shell): phase = .expectingFrame
        case (.expectingFrame, false, VisualWidgetDocument.frame): phase = .expectingFrameResponse
        default: return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard response.canShowMIMEType, response.response.mimeType == "text/html" else { return .cancel }
        switch (phase, response.isForMainFrame, response.response.url) {
        case (.expectingFrame, true, VisualWidgetDocument.shell): return .allow
        case (.expectingFrameResponse, false, VisualWidgetDocument.frame): phase = .sealed; return .allow
        default: return .cancel
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard phase == .sealed else { showFallback(); return }
        webView.isHidden = false
        fallback.isHidden = true
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { showFallback() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { showFallback() }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { showFallback() }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo) async -> [URL]? { nil }
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame: WKFrameInfo) async {}
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame: WKFrameInfo) async -> Bool { false }
    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame: WKFrameInfo) async -> String? { nil }
    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                 initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision { .deny }
    @available(macOS 27.0, *)
    func webView(_ webView: WKWebView, requestGeolocationPermissionFor origin: WKSecurityOrigin,
                 initiatedBy frame: WKFrameInfo) async -> WKPermissionDecision { .deny }
    func webView(_ webView: WKWebView, respondTo challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        (.cancelAuthenticationChallenge, nil)
    }
    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { download.cancel(nil) }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { download.cancel(nil) }
}

/// Don't expose WebKit's open/download/share menu, or files from native drops or paste.
@MainActor private final class LocalWidgetWebView: WKWebView {
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) { menu.removeAllItems() }
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { [] }
    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { [] }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { false }
    @objc func paste(_ sender: Any?) {}
}
