import Observation
import WebKit

/// One top-level WebKit surface per publication. Only the isolated layout world
/// can report geometry. Page scripts have no native message handlers.
@MainActor @Observable public final class InlineSiteSurface: NSObject, WKScriptMessageHandler, WKUIDelegate {
    public private(set) var height: CGFloat?

    @ObservationIgnored var openExternal: (URL) -> Void = { url in
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #else
        UIApplication.shared.open(url)
        #endif
    }

    public func makeWebView() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        // Require a user gesture for popups on both platforms (macOS defaults to allowing them).
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.preferences.inactiveSchedulingPolicy = .none
        let world = WKContentWorld.world(name: "ExecInlineLayout")
        config.userContentController.add(self, contentWorld: world, name: "pageSize")
        config.userContentController.addUserScript(WKUserScript(
            source: Self.measure, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: world
        ))
        #if os(macOS)
        config.preferences.isElementFullscreenEnabled = true
        config.mediaTypesRequiringUserActionForPlayback = []
        let web = TranscriptWebView(frame: .zero, configuration: config)
        web.isInspectable = true
        #else
        config.allowsInlineMediaPlayback = true
        let web = WKWebView(frame: .zero, configuration: config)
        web.scrollView.isScrollEnabled = false
        web.scrollView.scrollsToTop = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        #endif
        web.uiDelegate = self
        web.allowsBackForwardNavigationGestures = true
        return web
    }

    // WebKit handles same-frame navigation. Hand off only new-window web links,
    // including window.open from a click, never forms, downloads or app schemes.
    public func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                        for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard action.targetFrame == nil, !action.shouldPerformDownload,
              action.navigationType == .linkActivated || action.navigationType == .other,
              action.request.httpMethod == "GET", let url = action.request.url,
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              url.host?.isEmpty == false, url.user == nil, url.password == nil else { return nil }
        openExternal(url)
        return nil
    }

    // Keep site consent separate from the OS permission for the app. Older
    // WebKit versions handle geolocation and motion prompts themselves.
    public func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                        initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision {
        .prompt
    }

    @available(macOS 27.0, iOS 27.0, *)
    public func webView(_ webView: WKWebView, requestGeolocationPermissionFor origin: WKSecurityOrigin,
                        initiatedBy frame: WKFrameInfo) async -> WKPermissionDecision {
        .prompt
    }

    public func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let web = message.webView,
              let size = message.body as? [NSNumber], size.count == 2, web.bounds.width > 0 else { return }
        let width = CGFloat(truncating: size[0]), content = CGFloat(truncating: size[1])
        guard width > 0, content > 0 else { return }
        // A phone can lay out a desktop page in more CSS pixels than view points.
        // Don't magnify subpixel rounding of innerWidth on a long page.
        let scale = abs(web.bounds.width - width) <= 1 ? 1 : web.bounds.width / width
        let points = ceil(content * scale)
        if points.isFinite, points > 0, height != points { height = points }
    }

    private static let measure = #"""
    (() => {
      let previous, pending = false;
      const root = document.documentElement;
      const schedule = () => {
        if (pending) return;
        pending = true;
        setTimeout(measure, 16);
      };
      // Without a doctype WebKit stretches even an auto-sized body to the
      // viewport. Override just that UA default during the layout read.
      const quirks = document.compatMode === 'BackCompat' ? new CSSStyleSheet() : null;
      if (quirks) quirks.replaceSync('@layer { :where(html,body) { height:fit-content } }');
      function measure() {
        pending = false;
        const width = innerWidth, viewport = innerHeight, body = document.body;
        if (!width || !viewport) return;
        if (quirks) document.adoptedStyleSheets.push(quirks);
        let bottom;
        try {
          // scrollHeight alone is at least the viewport, so it cannot shrink
          // the row. Use the actual boxes plus any overflow past the viewport.
          bottom = root.getBoundingClientRect().bottom + scrollY;
          if (body) {
            const box = body.getBoundingClientRect();
            const margin = parseFloat(getComputedStyle(body).marginBottom) || 0;
            bottom = Math.max(bottom, box.bottom + scrollY + margin);
          }
          const overflow = document.scrollingElement?.scrollHeight ?? 0;
          if (overflow > viewport) bottom = Math.max(bottom, overflow);
        } finally {
          if (quirks) document.adoptedStyleSheets.pop();
        }
        const height = Math.ceil(bottom);
        if (height <= 0) return;
        const last = previous;
        previous = {width, viewport, height};
        if (last && last.width === width) {
          if (last.height === height) return;
          // Avoid a feedback loop for e.g. a 100vh panel plus a footer.
          // Changing the native frame must not cause another full-page growth.
          const delta = viewport - last.viewport;
          if (delta && Math.abs(viewport - last.height) <= 1 &&
              (height - last.height) / delta >= 1) return;
        }
        webkit.messageHandlers.pageSize.postMessage([width, height]);
      }
      const observer = new ResizeObserver(schedule);
      observer.observe(root);
      if (document.body) observer.observe(document.body);
      addEventListener('resize', schedule);
      addEventListener('load', schedule, true);
      document.fonts.ready.then(schedule);
      measure();
    })();
    """#
}

#if os(macOS)
@MainActor private final class TranscriptWebView: WKWebView {
    override func scrollWheel(with event: NSEvent) {
        // Forward the original gesture (including phase and momentum) even
        // while WebKit is loading or the row is still being remeasured.
        if let transcript = superview?.enclosingScrollView,
           event.scrollingDeltaY != 0 || event.scrollingDeltaX == 0 {
            transcript.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }
}
#endif
