import AppKit
import CryptoKit
import WebKit

// WebKit has no public per-view switches for these transports. Use its feature
// preferences when available; the document independently checks the actual realm.
@MainActor @objc private protocol WebKitFeatureControl {
    @objc(_setEnabled:forFeature:) func setFeatureEnabled(_ enabled: Bool, for feature: NSObject)
}

@MainActor private func disableIllustrationTransports(in preferences: WKPreferences) {
    let list = NSSelectorFromString("_features")
    guard WKPreferences.responds(to: list),
          preferences.responds(to: #selector(WebKitFeatureControl.setFeatureEnabled(_:for:))),
          let features = WKPreferences.perform(list)?.takeUnretainedValue() as? [NSObject] else { return }
    for feature in features where feature.responds(to: NSSelectorFromString("key")) {
        guard let key = feature.value(forKey: "key") as? String,
              key == "PeerConnectionEnabled" || key == "WebTransportEnabled" else { continue }
        (preferences as AnyObject).setFeatureEnabled(false, for: feature)
    }
}

/// Owns the native slot and its geometry. Reparenting alone preserves the guest;
/// an explicit execution pause retires it, so no hidden document keeps running.
@MainActor final class VisualWidgetSurface: NSView {
    private enum Phase { case dormant, installingRules, expectingShell, expectingFrame, expectingFrameResponse, sealed, failed }
    private var phase = Phase.dormant
    private let widget: VisualWidget
    private var rendererTask: Task<Void, Never>?
    // A transcript row adopts the offered height. Fixed viewports (e.g. inspection) do not.
    // Keep only geometry between mounts, never a renderer or a document.
    final class RowFit {
        fileprivate var sample: HeightSample?
        let minimumHeight: CGFloat = 48
        var height: CGFloat? { sample.map { max(minimumHeight, $0.offered) } }
    }
    private let rowFit: RowFit?
    private var navigationFinished = false
    private var webView: WKWebView?
    private let accentColor: @MainActor () -> NSColor
    private var guestFrame: WKFrameInfo?
    private var appliedAccent: String?
    private static let layoutWorld = WKContentWorld.world(name: "VisualWidgetLayout")
    private let liveSources: [VisualWidget.LiveSource]
    // Native inputs only, scoped to this publication/surface. A present entry with
    // nil value is an explicit unavailable delivery, not a missing input.
    private struct Input { let value: String? }
    private var latest: [String: Input] = [:]
    // One feed per publication. Bound the IPC backlog even if the guest blocks;
    // a dashboard wants the newest sample, not an unbounded replay log.
    private var streamQueue: [Input] = []
    private var streamDeliveryPending = false
    // Per guest: data and unavailable notices can be updated; a library insertion
    // cannot be retried, even if its acknowledgement is lost.
    private enum Delivery { case sent, inserting, installed, insertionFailed }
    private var deliveries: [String: Delivery] = [:]
    private enum FirstPaint { case waitingForInputs, decoding, ready }
    private var firstPaint = FirstPaint.ready
    private var allowUnfittedReveal = false

    private static func validLibrary(_ code: String, pin: String?) -> Bool {
        guard code.utf8.count <= 1024 * 1024, !code.utf8.contains(0),
              code.unicodeScalars.contains(where: { !$0.properties.isWhitespace && $0.value != 0xfeff }) else { return false }
        guard let pin else { return true }
        let digest = SHA256.hash(data: Data(code.utf8)).map { String(format: "%02x", $0) }.joined()
        return digest == pin
    }

    /// Push state, not a guest request/reply API. Keep the latest bounded value
    /// for each declared source, including while there is no guest.
    func deliverLiveSource(_ source: VisualWidget.LiveSource, value: String?) {
        guard phase != .failed, let declared = liveSources.first(where: {
            $0.kind == source.kind && $0.name.utf8.elementsEqual(source.name.utf8)
                && $0.source.utf8.elementsEqual(source.source.utf8) && $0.sha256 == source.sha256
        }) else { return }
        let input: String?
        switch declared.kind {
        case .script:
            input = value.flatMap { Self.validLibrary($0, pin: declared.sha256) ? $0 : nil }
        case .text, .stream:
            if let value, value.utf8.count > VisualWidget.LiveSource.maxStreamValueBytes { return }
            input = value
        case .image:
            if let value {
                // The producer validates raster bytes; never pass WebKit a URL to resolve.
                let base64Limit = (2 * 1024 * 1024 + 2) / 3 * 4
                guard let header = ["data:image/png;base64,", "data:image/jpeg;base64,"].first(where: value.hasPrefix),
                      (1...base64Limit).contains(value.utf8.count - header.utf8.count) else { return }
            }
            input = value
        }
        if declared.kind == .stream, phase != .dormant {
            if streamQueue.count == 16 { streamQueue.removeFirst() }
            streamQueue.append(Input(value: input))
        }
        latest[declared.name] = Input(value: input)
        if deliveries[declared.name] == .sent { deliveries[declared.name] = nil }
        flushLiveSourcesIfReady()
    }

    private func flushLiveSourcesIfReady() {
        guard phase == .sealed, navigationFinished, let frame = guestFrame, let webView,
              webView.url == VisualWidgetDocument.shell else { return }
        for source in liveSources where source.kind != .script {
            if source.kind == .stream {
                guard !streamDeliveryPending else { continue }
                // On remount replay the previous sample once; while active,
                // dispatch queued samples in order with at most one IPC in flight.
                let next: Input?
                if !streamQueue.isEmpty { next = streamQueue.removeFirst() }
                else { next = deliveries[source.name] == nil ? latest[source.name] : nil }
                guard let next else { continue }
                streamDeliveryPending = true
                deliveries[source.name] = .sent
                let detail: [String: Any] = ["name": source.name, "kind": "stream", "value": next.value as Any? ?? NSNull()]
                webView.callAsyncJavaScript(VisualWidgetDocument.deliverSource, arguments: ["detail": detail], in: frame, in: .page) { [weak self, weak webView] _ in
                    guard let self, let webView, webView === self.webView else { return }
                    streamDeliveryPending = false
                    flushLiveSourcesIfReady()
                }
                continue
            }
            let name = source.name
            guard deliveries[name] == nil, let input = latest[name] else { continue }
            deliveries[name] = .sent
            let detail: [String: Any] = ["name": name, "kind": source.kind.rawValue, "value": input.value as Any? ?? NSNull()]
            webView.callAsyncJavaScript(VisualWidgetDocument.deliverSource,
                arguments: ["detail": detail], in: frame, in: .page, completionHandler: nil)
        }
        // Declaration order is dependency order. A missing or unacknowledged
        // library blocks dependent code, not unavailable notices or data.
        var predecessorsInstalled = true
        for library in liveSources where library.kind == .script {
            let name = library.name
            if deliveries[name] == .installed { continue }
            let canInsert = predecessorsInstalled
            predecessorsInstalled = false
            guard deliveries[name] == nil, let input = latest[name] else { continue }
            guard let code = input.value else {
                deliveries[name] = .sent
                webView.callAsyncJavaScript(VisualWidgetDocument.deliverLibrary,
                    arguments: ["name": name, "code": NSNull()], in: frame, in: .page, completionHandler: nil)
                continue
            }
            guard canInsert else { continue }
            deliveries[name] = .inserting
            webView.callAsyncJavaScript(VisualWidgetDocument.deliverLibrary,
                arguments: ["name": name, "code": code], in: frame, in: .page) { [weak self, weak webView] result in
                    guard let self, let webView, webView === self.webView else { return }
                    if case .success(let inserted as Bool) = result, inserted {
                        deliveries[name] = .installed
                    } else {
                        deliveries[name] = .insertionFailed
                    }
                    flushLiveSourcesIfReady()
                }
        }
        prepareFirstPaint(in: webView, frame: frame)
    }

    private func prepareFirstPaint(in view: WKWebView, frame: WKFrameInfo) {
        guard firstPaint == .waitingForInputs else { return }
        let images = liveSources.filter { $0.kind == .image }
        guard images.allSatisfy({ deliveries[$0.name] == .sent }) else { return }
        let pixels = images.compactMap { latest[$0.name]?.value }
        if !pixels.isEmpty {
            // A library listener may draw an already-delivered image. Only the
            // installable prefix can run; a failed prerequisite blocks its suffix.
            for library in liveSources where library.kind == .script {
                let state = deliveries[library.name]
                if state == .sent || state == .insertionFailed { break }
                guard state == .installed else { return }
            }
        }
        // Enqueued after the synchronous source/library dispatches in this frame.
        // Take one snapshot of the inputs; periodic updates never restart the wait.
        firstPaint = .decoding
        view.callAsyncJavaScript(VisualWidgetDocument.settleFirstPaint, arguments: ["pixels": pixels],
                                 in: frame, in: Self.layoutWorld) { [weak self, weak view] _ in
            guard let self, let view, view === self.webView else { return }
            firstPaint = .ready // A failed decode/IPC must also reveal the authored fallback.
            revealIfReady()
        }
    }

    private func resolvedAccent() -> String {
        var hex = "#007aff"
        effectiveAppearance.performAsCurrentDrawingAppearance {
            guard let c = accentColor().usingColorSpace(.sRGB) else { return }
            func byte(_ value: CGFloat) -> Int { Int((min(1, max(0, value)) * 255).rounded()) }
            hex = String(format: "#%02x%02x%02x", byte(c.redComponent), byte(c.greenComponent), byte(c.blueComponent))
        }
        return hex
    }

    @objc private func systemColorsDidChange(_ notification: Notification) { updateAccent() }

    private func updateAccent() {
        guard phase == .sealed, let frame = guestFrame, let webView else { return }
        let accent = resolvedAccent()
        guard accent != appliedAccent else { return }
        appliedAccent = accent
        webView.callAsyncJavaScript("document.documentElement.style.setProperty('--exec-native-accent', accent)",
            arguments: ["accent": accent], in: frame, in: Self.layoutWorld, completionHandler: nil)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAccent()
    }

    // A snapshot is valid only for this surface's live, sealed renderer. A load failure
    // or WebContent termination can retire it even while WebKit is snapshotting.
    func inspectionSnapshot(of view: WKWebView) async throws -> NSImage? {
        func ready() -> Bool {
            phase == .sealed && webView === view && view.superview === self && !view.isHidden
                && !view.isLoading && view.url == VisualWidgetDocument.shell
        }
        guard ready() else { return nil }
        let configuration = WKSnapshotConfiguration()
        configuration.rect = view.bounds
        let image = try await view.takeSnapshot(configuration: configuration)
        return ready() ? image : nil
    }

    var onRenderFailure: (() -> Void)?
    var onContentSizeChange: ((CGSize) -> Void)?
    private(set) var measuredContentSize: CGSize?

    // Width is intrinsic metadata. Height becomes a native transcript row, so
    // fit long documents without allowing arbitrary WebKit / AppKit geometry.
    private static let maxMeasuredWidth: CGFloat = 4096
    nonisolated static let maxMeasuredHeight: CGFloat = 32_768
    fileprivate struct HeightSample {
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
    private var lastSample: HeightSample?

    // A resize can overtake a message in flight from WebKit.
    private func isCurrent(_ viewport: CGSize) -> Bool {
        viewport.width > 0 && viewport.height > 0 && abs(viewport.width - bounds.width) <= 1
            && abs(viewport.height - bounds.height) <= 1
    }

    private func revealIfReady() {
        guard navigationFinished, phase == .sealed, firstPaint == .ready, let view = webView, view.isHidden else { return }
        if let rowFit, !allowUnfittedReveal {
            guard let sample = lastSample, isCurrent(sample.viewport),
                  abs(bounds.height - max(rowFit.minimumHeight, sample.offered)) <= 1 else { return }
        }
        view.isHidden = false
        if rowFit != nil, window?.isVisible == true, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            fade.duration = 0.12
            view.layer?.add(fade, forKey: "illustrationEntrance")
        }
    }

    private func receiveMeasurement(_ message: WKScriptMessage) {
        guard phase == .sealed, superview != nil, message.webView === webView, !message.frameInfo.isMainFrame,
              message.frameInfo.request.url == VisualWidgetDocument.frame,
              let metrics = message.body as? [NSNumber], metrics.count == 5,
              metrics.allSatisfy({ CFGetTypeID($0) != CFBooleanGetTypeID() && $0.doubleValue.isFinite }),
              (1...Self.maxMeasuredWidth).contains(metrics[0].doubleValue),
              (1...Self.maxMeasuredHeight).contains(metrics[1].doubleValue) else { return }
        // The layout observer identifies the live, opaque guest without exposing a page-world bridge.
        if guestFrame == nil {
            guestFrame = message.frameInfo
            updateAccent() // The native color may have changed while the document was loading.
            flushLiveSourcesIfReady()
        }
        let viewport = CGSize(width: metrics[2].doubleValue, height: metrics[3].doubleValue)
        guard isCurrent(viewport) else { return }
        // On remount the same vh/% document may report a different raw height at
        // its *fitted* viewport. Keep the prior offer if this layout still matches;
        // never compare DOM revision counters across documents or viewport sizes.
        let restored = rowFit?.sample.flatMap { $0.viewport == viewport ? $0 : nil }
        let sample = HeightSample(viewport: viewport, raw: ceil(metrics[1].doubleValue),
                                  revision: metrics[4].intValue, previous: lastSample ?? restored)
        lastSample = sample
        rowFit?.sample = sample
        let size = CGSize(width: ceil(metrics[0].doubleValue), height: sample.offered)
        if measuredContentSize != size {
            measuredContentSize = size
            onContentSizeChange?(size)
        }
        // The confirmation at the fitted viewport usually offers the *same* size.
        revealIfReady()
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

    init(widget: VisualWidget, rowFit: RowFit? = nil, initiallyActive: Bool = true,
         accentColor: @escaping @MainActor () -> NSColor = { .controlAccentColor }) {
        self.widget = widget
        let sources = VisualWidgetDocument.liveSources(for: widget)
        liveSources = sources.count <= 4 ? sources : []
        self.accentColor = accentColor
        self.rowFit = rowFit
        let title = widget.title.isEmpty ? "Interactive visual" : widget.title
        let summary = widget.summary.isEmpty ? title : widget.summary
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(title)
        setAccessibilityHelp(summary)
        NotificationCenter.default.addObserver(self, selector: #selector(systemColorsDidChange(_:)),
            name: NSColor.systemColorsDidChangeNotification, object: nil)
        setExecutionActive(initiallyActive)
    }

    func setExecutionActive(_ active: Bool) {
        guard phase != .failed else { return }
        if active {
            if phase == .dormant { mountRenderer() }
        } else if phase != .dormant {
            retireRenderer(to: .dormant)
        }
    }

    private func mountRenderer() {
        phase = .installingRules
        firstPaint = rowFit != nil && liveSources.contains { $0.kind == .image } ? .waitingForInputs : .ready
        allowUnfittedReveal = false
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        // Inherit the system's Lockdown setting rather than disabling JIT for every illustration.
        disableIllustrationTransports(in: configuration.preferences)
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.preferences.isFraudulentWebsiteWarningEnabled = false // No reputation lookups.
        configuration.preferences.isElementFullscreenEnabled = false
        configuration.preferences.inactiveSchedulingPolicy = .suspend
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.allowsAirPlayForMediaPlayback = false
        let accent = resolvedAccent()
        appliedAccent = accent
        configuration.setURLSchemeHandler(VisualWidgetDocument(widget: widget, accent: accent),
                                          forURLScheme: VisualWidgetDocument.scheme)
        let observer = SizeObserver()
        observer.surface = self
        configuration.userContentController.add(observer, contentWorld: Self.layoutWorld, name: "contentSize")
        configuration.userContentController.addUserScript(WKUserScript(source: Self.measurementScript(intrinsicWidth: rowFit == nil),
            injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: Self.layoutWorld))
        let view = LocalWidgetWebView(frame: bounds, configuration: configuration)
        view.autoresizingMask = [.width, .height]
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsLinkPreview = false
        view.underPageBackgroundColor = .clear
        // The under-page color covers overscroll; WebKit still paints an opaque page canvas.
        // macOS exposes the canvas switch via KVC. Guard the setter so a future WebKit
        // without it keeps rendering rather than throwing an undefined-key exception.
        if view.responds(to: NSSelectorFromString("_setDrawsBackground:")) {
            view.setValue(false, forKey: "drawsBackground")
        }
        view.setAllMediaPlaybackSuspended(true, completionHandler: nil)
        view.unregisterDraggedTypes()
        view.isHidden = true
        webView = view
        addSubview(view)

        rendererTask = Task { [weak self, weak view] in
            guard !Task.isCancelled else { return }
            let rules = await Self.rules.value
            guard !Task.isCancelled, let self, let view, view === self.webView else { return }
            guard let rules else { self.rendererFailed(); return }
            view.configuration.userContentController.add(rules)
            self.phase = .expectingShell
            view.load(URLRequest(url: VisualWidgetDocument.shell))
        }
    }

    private func retireRenderer(to next: Phase) {
        phase = next
        rendererTask?.cancel()
        rendererTask = nil
        let old = webView
        webView = nil // Invalidate callback identity before touching WebKit.
        guestFrame = nil
        navigationFinished = false
        lastSample = nil // DOM revisions belong to the old document, not the native slot.
        deliveries.removeAll()
        streamQueue.removeAll()
        streamDeliveryPending = false
        old?.navigationDelegate = nil
        old?.uiDelegate = nil
        old?.stopLoading()
        old?.removeFromSuperview()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Use init(widget:)") }

    // Report intrinsic width separately from the height at the actual row width.
    // Restore the live containing block before yielding: no cloned DOM or second render.
    private static func measurementScript(intrinsicWidth: Bool) -> String { """
    (() => {
      if (self === top || parent !== top || location.href !== '\(VisualWidgetDocument.frame.absoluteString)') return;
      const probe = new CSSStyleSheet();
      probe.replaceSync(':where(html) { width: fit-content }');
      // Without a doctype WebKit stretches even an auto-height body/grid to
      // the viewport. Remove just this UA floor during the height probe; any
      // authored height wins, and the containing width never changes.
      const quirks = new CSSStyleSheet();
      quirks.replaceSync('@layer { :where(html,body) { height:fit-content } }');
      let pending = 0, resizing = false, revision = 0, lastMeasure = -Infinity;
      const points = (n, limit) => Math.min(limit, Math.max(1, Math.ceil(n)));
      function measure() {
        clearTimeout(pending);
        pending = 0;
        lastMeasure = performance.now();
        const body = document.body;
        // A local SVG image can still have zero intrinsic size while parsing.
        // Its load is content, not a response to the host applying our height.
        if (!body || !innerWidth || !innerHeight || document.readyState !== 'complete') return;
        const style = getComputedStyle(body), px = key => parseFloat(style[key]) || 0;
        function bounds() {
          const box = body.getBoundingClientRect();
          const width = Math.max(box.width, body.scrollWidth);
          const insets = px('paddingLeft') + px('paddingRight') + px('borderLeftWidth') + px('borderRightWidth');
          return {hasWidth: width > insets,
                  width: points(width + box.left + scrollX + px('marginRight'), \(maxMeasuredWidth))};
        }
        function liveHeight() {
          const box = body.getBoundingClientRect();
          let bottom = box.top + scrollY + body.scrollHeight;
          if (document.scrollingElement === body) {
            // In quirks mode scrollHeight includes the viewport, even for short content.
            const range = document.createRange(); range.selectNodeContents(body);
            bottom = range.getBoundingClientRect().bottom + scrollY;
          }
          return points(Math.max(document.documentElement.getBoundingClientRect().bottom + scrollY,
            Math.max(box.bottom + scrollY, bottom) + px('marginBottom')), \(maxMeasuredHeight));
        }
        const backCompat = document.compatMode === 'BackCompat';
        if (backCompat) document.adoptedStyleSheets.push(quirks);
        let height;
        try { height = liveHeight(); } finally { if (backCompat) document.adoptedStyleSheets.pop(); }
        // Transcript rows always fill the column. Don't reflow a live chart to
        // fit-content and back just to compute metadata the row never uses.
        let width = points(innerWidth, \(maxMeasuredWidth));
        if (\(intrinsicWidth)) {
          document.adoptedStyleSheets.push(probe);
          let size;
          try { size = bounds(); } finally { document.adoptedStyleSheets.pop(); }
          width = size.hasWidth ? size.width : bounds().width;
        }

        webkit.messageHandlers.contentSize.postMessage([width, height, innerWidth, innerHeight, revision]);
      }
      function schedule() {
        // Next task after idle; at most about one layout probe per frame in a
        // burst. Timers, unlike rAF, also deliver in a never-ordered window.
        if (pending) return;
        pending = setTimeout(measure, Math.max(0, 16 - (performance.now() - lastMeasure)));
      }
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
        }, true);
        // WebKit already coalesces viewport resizes for rendering. Measure after
        // the document's resize listeners without adding a timer tick.
        addEventListener('resize', measure);
        new MutationObserver(() => { if (!resizing) ++revision; schedule(); }).observe(document,
          {subtree:true, childList:true, attributes:true, characterData:true});
        addEventListener('load', () => { ++revision; schedule(); }, true);
        for (const event of ['input', 'change', 'transitionend', 'animationend'])
          addEventListener(event, schedule, true);
        measure();
      }, 0);
    })();
    """ }

    private func rendererFailed() {
        retireRenderer(to: .failed)
        latest.removeAll()
        onRenderFailure?()
    }
}

extension VisualWidgetSurface: WKNavigationDelegate, WKUIDelegate {
    // Two one-shot navigations, both initiated by the host. A popup has no
    // targetFrame. Subsequent links, redirects, reloads and downloads all fail shut.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard webView === self.webView, action.navigationType == .other, !action.shouldPerformDownload,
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
        guard webView === self.webView, response.canShowMIMEType, response.response.mimeType == "text/html" else { return .cancel }
        switch (phase, response.isForMainFrame, response.response.url) {
        case (.expectingFrame, true, VisualWidgetDocument.shell): return .allow
        case (.expectingFrameResponse, false, VisualWidgetDocument.frame): phase = .sealed; return .allow
        default: return .cancel
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        guard phase == .sealed else { rendererFailed(); return }
        navigationFinished = true
        flushLiveSourcesIfReady()
        revealIfReady()
        guard webView.isHidden else { return }
        // A missing fit confirmation must not strand an otherwise ready guest.
        // This only relaxes geometry, never the initial image requirement.
        rendererTask = Task { [weak self, weak webView] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self, let webView, webView === self.webView else { return }
            allowUnfittedReveal = true
            revealIfReady() // Waive geometry only, not a pending image delivery.
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        if webView === self.webView { rendererFailed() }
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        if webView === self.webView { rendererFailed() }
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if webView === self.webView { rendererFailed() }
    }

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
        if let scrollView = superview?.enclosingScrollView {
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
