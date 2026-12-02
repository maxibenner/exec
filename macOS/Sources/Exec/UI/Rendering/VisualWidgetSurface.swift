import AppKit
import WebKit

/// Owns one offline renderer for its lifetime. Moving this view between containers
/// doesn't reload its document. The host chooses bounds from the reported content size.
@MainActor final class VisualWidgetSurface: NSView {
    private enum Phase { case installingRules, expectingShell, expectingFrame, expectingFrameResponse, sealed, failed }
    private var phase = Phase.installingRules
    private let fallback: NSTextField
    private var webView: WKWebView?
    // A snapshot is valid only for this surface's live, sealed renderer. A load failure
    // or WebContent termination can switch to fallback even while WebKit is snapshotting.
    func inspectionSnapshot(of view: WKWebView) async throws -> NSImage? {
        func ready() -> Bool {
            phase == .sealed && webView === view && view.superview === self && !view.isHidden
                && fallback.isHidden && !view.isLoading && view.url == VisualWidgetDocument.shell
        }
        guard ready() else { return nil }
        let configuration = WKSnapshotConfiguration()
        configuration.rect = view.bounds
        let image = try await view.takeSnapshot(configuration: configuration)
        return ready() ? image : nil
    }

    var onContentSizeChange: ((CGSize) -> Void)?
    private(set) var measuredContentSize: CGSize?

    // Only the inline layout seeds the next popup; never feed expanded geometry
    // back into the next opening when a user quickly closes and reopens it.
    private(set) var inlineContentSize: CGSize?
    private(set) var isInPreview = false
    // Keep the feedback history for each containing block across reparenting.
    // In particular a return from a wider preview is not a new inline resize.
    private struct HeightSample {
        let viewport: CGSize
        let raw, offered: CGFloat
        let contentRevision: Int

        init(viewport: CGSize, raw: CGFloat, revision: Int, previous: Self?) {
            self.viewport = viewport
            self.raw = raw
            contentRevision = revision
            // Applying our own suggestion (possibly clamped by the host) can
            // change vh/% layout. Don't apply that change a second time. An
            // independent DOM edit or width reflow still gets a fresh measure.
            if let last = previous, viewport.width == last.viewport.width,
               raw == last.raw || (revision == last.contentRevision && viewport.height != last.viewport.height &&
                    Self.between(viewport.height, last.viewport.height, last.offered)) {
                offered = last.offered
            } else {
                offered = raw
            }
        }

        private static func between(_ value: CGFloat, _ a: CGFloat, _ b: CGFloat) -> Bool {
            (min(a, b) - 1...max(a, b) + 1).contains(value)
        }
    }
    private var inlineSample: HeightSample?
    private var previewSample: HeightSample?
    private static let layoutWorld = WKContentWorld.world(name: "VisualWidgetLayout")
    private var measuredFrame: WKFrameInfo?
    private var needsSizeDelivery = true
    private var pendingReveal: UUID?
    private static let fadeKey = "widgetPreviewFade"

    func move(to slot: NSView?, expanding: Bool) {
        guard superview !== slot else { return }
        let sameSize = slot?.bounds.size == bounds.size
        isInPreview = expanding
        needsSizeDelivery = true
        let reveal = expanding && webView != nil ? UUID() : nil
        pendingReveal = reveal
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        webView?.layer?.removeAnimation(forKey: Self.fadeKey)
        webView?.alphaValue = reveal == nil ? 1 : 0
        if let slot {
            if !slot.bounds.isEmpty { frame = slot.bounds }
            slot.addSubview(self)
            layoutSubtreeIfNeeded()
        } else {
            removeFromSuperview()
        }
        CATransaction.commit()

        // Equal-size outlets don't produce a resize event. The content might
        // have changed while clamped in the other outlet, so sample it afresh.
        if sameSize, let measuredFrame {
            webView?.evaluateJavaScript("globalThis.scheduleWidgetMeasurement()", in: measuredFrame,
                                        in: Self.layoutWorld, completionHandler: nil)
        }
        guard let reveal else { return }
        // A suspended renderer needn't service JS or animation frames.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(500)) { [weak self] in
            self?.revealHTML(reveal)
        }
        requestRenderedFrame(reveal)
    }

    private func requestRenderedFrame(_ reveal: UUID) {
        guard let webView, !webView.isHidden else { return } // didFinish handles a still-loading surface.
        // Public WebKit has no compositor-presented callback. The fixed shell (not
        // the guest) lays out its iframe at the new size, then gets a paint opportunity.
        webView.callAsyncJavaScript("""
            const frame = document.querySelector('iframe');
            const tick = () => new Promise(resolve => requestAnimationFrame(resolve));
            let matched = false;
            for (let i = 0; i < 8; ++i) {
                await tick();
                const box = frame.getBoundingClientRect();
                const fits = Math.abs(box.width - w) <= 1 && Math.abs(box.height - h) <= 1;
                if (matched && fits) return true;
                matched = fits;
            }
            return false;
            """, arguments: ["w": bounds.width, "h": bounds.height], in: nil, in: .defaultClient) { [weak self] result in
            if case .success(let ready) = result, ready as? Bool == true { self?.revealHTML(reveal) }
        }
    }

    private func revealHTML(_ reveal: UUID) {
        guard reveal == pendingReveal, let webView else { return }
        pendingReveal = nil
        webView.alphaValue = 1
        guard !webView.isHidden, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        // Model opacity is already fully visible. A move can cancel just this
        // presentation animation without leaving a stale animator completion.
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = 0.16
        webView.layer?.add(fade, forKey: Self.fadeKey)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if pendingReveal != nil, webView?.isHidden == false { return nil }
        return super.hitTest(point)
    }

    private func receiveMeasurement(_ message: WKScriptMessage) {
        guard phase == .sealed, superview != nil, message.webView === webView, !message.frameInfo.isMainFrame,
              message.frameInfo.request.url == VisualWidgetDocument.frame,
              let metrics = message.body as? [NSNumber], metrics.count == 6,
              metrics.prefix(3).allSatisfy({ CFGetTypeID($0) != CFBooleanGetTypeID() && (1...4096).contains($0.doubleValue) }),
              metrics.suffix(3).allSatisfy({ CFGetTypeID($0) != CFBooleanGetTypeID() && $0.doubleValue.isFinite })
        else { return }
        let viewport = CGSize(width: metrics[3].doubleValue, height: metrics[4].doubleValue)
        // WebKit can deliver the previous outlet's message after a move or resize.
        guard viewport.width > 0, viewport.height > 0, abs(viewport.width - bounds.width) <= 1,
              abs(viewport.height - bounds.height) <= 1 else { return }
        measuredFrame = message.frameInfo
        let sample = HeightSample(viewport: viewport, raw: ceil(metrics[1].doubleValue),
                                  revision: metrics[5].intValue, previous: isInPreview ? previewSample : inlineSample)
        let size = CGSize(width: ceil(metrics[0].doubleValue), height: sample.offered)
        if isInPreview {
            previewSample = sample
        } else {
            inlineSample = sample
            inlineContentSize = CGSize(width: max(size.width, ceil(metrics[2].doubleValue)), height: size.height)
        }
        guard needsSizeDelivery || measuredContentSize != size else { return }
        needsSizeDelivery = false
        measuredContentSize = size
        onContentSizeChange?(size)
    }

    // WebKit retains its handlers; the isolated world must not keep the surface alive.
    private final class SizeObserver: NSObject, WKScriptMessageHandler {
        weak var surface: VisualWidgetSurface?
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            surface?.receiveMeasurement(message)
        }
    }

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
        let observer = SizeObserver()
        observer.surface = self
        let world = Self.layoutWorld
        configuration.userContentController.add(observer, contentWorld: world, name: "contentSize")
        configuration.userContentController.addUserScript(WKUserScript(source: Self.measurementScript,
            injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: world))
        let view = LocalWidgetWebView(frame: bounds, configuration: configuration)
        view.wantsLayer = true
        view.autoresizingMask = [.width, .height]
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsLinkPreview = false
        view.underPageBackgroundColor = .clear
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

    // Probe intrinsic width only for the Expand estimate. Height always comes
    // from the live layout before this probe, including overflow and wrapping.
    // Restore the live containing block before yielding: no cloned DOM or second render.
    private static let measurementScript = """
    (() => {
      if (self === top || parent !== top || location.href !== '\(VisualWidgetDocument.frame.absoluteString)') return;
      const probe = new CSSStyleSheet();
      probe.replaceSync(':where(html) { width: fit-content }');
      // Without a doctype WebKit stretches even an auto-height body/grid to
      // the viewport. Remove just this UA floor during the height probe; any
      // authored height wins, and the containing width never changes.
      const quirks = new CSSStyleSheet();
      quirks.replaceSync('@layer { :where(html,body) { height:fit-content } }');
      let pending = false, resizing = false, revision = 0;
      const points = n => Math.min(4096, Math.max(1, Math.ceil(n)));
      function measure() {
        pending = false;
        const body = document.body;
        if (!body || !innerWidth || !innerHeight) return;
        const style = getComputedStyle(body), px = key => parseFloat(style[key]) || 0;
        function bounds() {
          const box = body.getBoundingClientRect();
          const width = Math.max(box.width, body.scrollWidth);
          const insets = px('paddingLeft') + px('paddingRight') + px('borderLeftWidth') + px('borderRightWidth');
          return {hasWidth: width > insets,
                  width: points(width + box.left + scrollX + px('marginRight'))};
        }
        // Measure the visible content before shrink-wrapping it. Responsive charts
        // can draw much wider inline than their CSS min-content or fit-content size.
        const range = document.createRange(); range.selectNodeContents(body);
        const box = range.getBoundingClientRect();
        const inlineW = points(box.width + px('paddingLeft') + px('paddingRight'));
        function liveHeight() {
          const box = body.getBoundingClientRect();
          const overflow = document.scrollingElement === body ? range.getBoundingClientRect().bottom + scrollY
            : box.top + scrollY + body.scrollHeight;
          return points(Math.max(document.documentElement.getBoundingClientRect().bottom + scrollY,
            Math.max(box.bottom + scrollY, overflow) + px('marginBottom')));
        }
        const backCompat = document.compatMode === 'BackCompat';
        if (backCompat) document.adoptedStyleSheets.push(quirks);
        let height;
        try { height = liveHeight(); } finally { if (backCompat) document.adoptedStyleSheets.pop(); }
        document.adoptedStyleSheets.push(probe);
        let size;
        try { size = bounds(); } finally { document.adoptedStyleSheets.pop(); }
        // Percentage-only content may have no intrinsic width. Use its actual
        // available width and corresponding height rather than collapsing it.
        if (!size.hasWidth) size = bounds();

        webkit.messageHandlers.contentSize.postMessage([size.width, height, inlineW, innerWidth, innerHeight, revision]);
      }
      function schedule() {
        if (!pending) { pending = true; setTimeout(measure, 100); }
      }
      globalThis.scheduleWidgetMeasurement = schedule; // Private to the isolated layout world.
      // A published document may replace the bootstrap parser's entire tree
      // at DOMContentLoaded. Observe the final body and install window listeners
      // after document.open() has finished clearing the bootstrap listeners.
      setTimeout(() => {
        new ResizeObserver(schedule).observe(document.body);
        // Resize-driven writes (e.g. resizing a canvas) are part of viewport
        // feedback, not an independent edit to the document.
        addEventListener('resize', () => {
          resizing = true;
          setTimeout(() => { resizing = false; }, 0);
          schedule();
        }, true);
        new MutationObserver(() => { if (!resizing) ++revision; schedule(); }).observe(document,
          {subtree:true, childList:true, attributes:true, characterData:true});
        for (const event of ['load', 'input', 'change', 'transitionend', 'animationend'])
          addEventListener(event, schedule, true);
        schedule();
      }, 0);
    })();
    """

    private func showFallback() {
        phase = .failed
        pendingReveal = nil
        // Keep the summary expandable even when WebKit cannot render the widget.
        let width = max(1, bounds.width - 16)
        let fit = fallback.cell?.cellSize(forBounds: CGRect(x: 0, y: 0, width: width, height: 4096)) ?? fallback.fittingSize
        let size = CGSize(width: ceil(min(width, fit.width)) + 16, height: ceil(fit.height) + 16)
        inlineContentSize = size
        measuredContentSize = size
        onContentSizeChange?(size)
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
        if let pendingReveal { requestRenderedFrame(pendingReveal) }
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
    override func scrollWheel(with event: NSEvent) {
        // Forward the original event, including trackpad phase and momentum.
        // The enlarged viewer has its own viewport and keeps WebKit scrolling.
        if let surface = superview as? VisualWidgetSurface, !surface.isInPreview,
           let scrollView = surface.enclosingScrollView {
            scrollView.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) { menu.removeAllItems() }
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { [] }
    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { [] }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { false }
    @objc func paste(_ sender: Any?) {}
}
