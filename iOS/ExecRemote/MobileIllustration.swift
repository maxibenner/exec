import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import WebKit

typealias IllustrationImageLoader = @MainActor (_ name: String, _ cacheOnly: Bool) async throws -> String?
/// Validated image bytes, display label, and the tapped image's visible bounds in the source view.
typealias IllustrationImageOpener = @MainActor (Data, String, UIView, CGRect) -> Void

/// The caller keys different publication revisions separately, even for identical HTML.
struct MobileIllustration: View {
    let source: String
    var imageNames: [String] = []
    var loadImage: IllustrationImageLoader = { _, _ in nil }
    var onOpenImage: IllustrationImageOpener? = nil

    var body: some View {
        IllustrationPreview(source: source, imageNames: imageNames, loadImage: loadImage, onOpenImage: onOpenImage)
            .id(imageNames).id(source)
    }
}

/// A source value is data, never a URL to resolve. Bound both encoded and raster sizes
/// and verify the actual container independently of the caller's MIME declaration.
enum IllustrationRaster {
    private static let limit = 2 * 1024 * 1024
    static let maxURLLength = "data:image/jpeg;base64,".utf8.count + 4 * ((limit + 2) / 3)

    static func validatedData(_ url: String) async -> Data? {
        let type: UTType, prefix: String
        if url.hasPrefix("data:image/png;base64,") { type = .png; prefix = "data:image/png;base64," }
        else if url.hasPrefix("data:image/jpeg;base64,") { type = .jpeg; prefix = "data:image/jpeg;base64," }
        else { return nil }
        guard (1...(4 * ((limit + 2) / 3))).contains(url.utf8.count - prefix.utf8.count),
              let data = Data(base64Encoded: String(url.dropFirst(prefix.count))), data.count <= limit,
              let image = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(image) as String? == type.identifier,
              CGImageSourceGetStatus(image) == .statusComplete, CGImageSourceGetCount(image) == 1,
              let props = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              (1...8192).contains(w), (1...8192).contains(h), w * h <= 32_000_000 else { return nil }
        return data
    }

    /// Only literal publication data or an already-delivered value, never a guest-generated raster.
    static func openData(_ url: String, source: String, delivered: [String: String]) async -> Data? {
        guard !url.isEmpty, url.utf8.count <= maxURLLength,
              delivered.values.contains(url) || (url.utf8.count <= source.utf8.count && source.contains(url))
        else { return nil }
        return await validatedData(url)
    }
}

/// A receiver belongs to one sealed, fully authored guest. No guest-to-host source API.
@MainActor @Observable private final class ImageReceiver: Identifiable {
    private(set) var visibility: UUID?
    func setVisible(_ visible: Bool) {
        if visible != (visibility != nil) { visibility = visible ? UUID() : nil }
    }

    init(send: @escaping @MainActor (String, String?) async throws -> Void) { self.send = send }
    let send: @MainActor (String, String?) async throws -> Void
}

private struct IllustrationImages: View {
    let names: [String]
    let load: IllustrationImageLoader
    let receiver: ImageReceiver
    @Environment(\.scenePhase) private var scenePhase
    @State private var delivered: Set<String> = []
    @State private var attempted: Set<String> = []
    @State private var retry = 0
    @State private var reading = false

    private struct Pass: Equatable { let visibility: UUID; let retry: Int }

    var body: some View {
        let pass = scenePhase == .active ? receiver.visibility.map { Pass(visibility: $0, retry: retry) } : nil
        VStack(alignment: .leading) {
            if pass != nil && !reading && attempted != delivered {
                Button("Retry Images") {
                    attempted = delivered
                    retry += 1
                }
                .buttonStyle(.bordered)
            }
        }
        // Bound to this ready receiver's visible lifetime, not WebKit layout or transcript updates.
        .task(id: pass) {
            guard let pass else { return }
            reading = true
            defer { if !Task.isCancelled { reading = false } }
            do {
                // Deliver every cache hit before waiting on any remote read.
                try await read(cacheOnly: true, visibility: pass.visibility)
                try await read(cacheOnly: false, visibility: pass.visibility)
            } catch { /* Cancellation stops the pass without delivering a failure event. */ }
        }
    }

    private func read(cacheOnly: Bool, visibility: UUID) async throws {
        func checkCurrent() throws {
            guard !Task.isCancelled, receiver.visibility == visibility else { throw CancellationError() }
        }
        for name in names where !attempted.contains(name) {
            try checkCurrent()
            if !cacheOnly { attempted.insert(name) }
            let value: String?
            do {
                let raw = try await load(name, cacheOnly)
                try checkCurrent()
                if cacheOnly && raw == nil { continue } // Only a cache miss authorizes a download.
                if let raw, await IllustrationRaster.validatedData(raw) != nil { value = raw } else { value = nil }
            } catch is CancellationError { throw CancellationError() }
            catch { value = nil }
            try checkCurrent()
            attempted.insert(name)
            do {
                try await receiver.send(name, value)
                try checkCurrent()
                if value != nil { delivered.insert(name) }
            } catch is CancellationError { throw CancellationError() }
            catch { /* Leave this name available for an explicit retry. */ }
        }
    }
}

private enum RenderMode {
    case interactive, readOnly

    static var initial: Self {
        // Before 18.4 there is no public open-panel veto. A tap on an ordinary
        // button could activate a file picker, even without an authored file input.
        if #available(iOS 18.4, *) { return .interactive }
        return .readOnly
    }
}

private struct IllustrationPreview: View {
    let source: String
    let imageNames: [String]
    let loadImage: IllustrationImageLoader
    let onOpenImage: IllustrationImageOpener?
    @Environment(\.scenePhase) private var scenePhase
    @State private var receiver: ImageReceiver?
    @State private var rules: WKContentRuleList?
    @State private var mode = RenderMode.initial
    @State private var failed = false
    @State private var height: CGFloat = 96

    // Only the content-independent blocker is shared between publications.
    private static let blocker = Task { @MainActor in
        try? await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "Exec-Mobile-Illustration-v3", encodedContentRuleList: IllustrationDocument.rules)
    }

    var body: some View {
        VStack(alignment: .leading) {
            if failed {
                Label("This illustration couldn’t be displayed offline.", systemImage: "photo")
                    .font(.callout).foregroundStyle(.secondary)
            } else if let rules {
                IllustrationWebView(source: source, rules: rules, mode: mode, height: $height,
                                    onOpenImage: scenePhase == .active ? onOpenImage : nil,
                                    onReady: imageNames.isEmpty ? nil : { receiver = $0 }) {
                    if mode == .interactive { mode = .readOnly } else { failed = true }
                }
                .id(mode).frame(height: height).allowsHitTesting(mode == .interactive)
                if mode == .interactive, let receiver, !imageNames.isEmpty, imageNames.count <= 12,
                   Set(imageNames).count == imageNames.count {
                    IllustrationImages(names: imageNames, load: loadImage, receiver: receiver).id(receiver.id)
                }
            } else {
                ProgressView().accessibilityLabel("Preparing illustration")
            }
        }
        .task {
            guard source.utf8.count <= 256 * 1024,
                  !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { failed = true; return }
            let compiled = await Self.blocker.value
            guard !Task.isCancelled else { return }
            if let compiled { rules = compiled } else { failed = true }
        }
    }
}

/// One-shot in-memory documents. There is no path resolution, file access or proxy.
@MainActor private final class IllustrationDocument: NSObject, WKURLSchemeHandler {
    static let shell = URL(string: "exec-illustration://render/shell")!
    static let frame = URL(string: "exec-illustration://render/frame")!
    static let preview = URL(string: "exec-illustration://render/preview")!
    static let rules = #"""
    [{"trigger":{"url-filter":".*"},"action":{"type":"block"}},
     {"trigger":{"url-filter":"^exec-illustration://render/shell$","resource-type":["document"]},"action":{"type":"ignore-previous-rules"}},
     {"trigger":{"url-filter":"^exec-illustration://render/frame$","resource-type":["document"]},"action":{"type":"ignore-previous-rules"}},
     {"trigger":{"url-filter":"^exec-illustration://render/preview$","resource-type":["document"]},"action":{"type":"ignore-previous-rules"}},
     {"trigger":{"url-filter":"^data:image/png;base64,","resource-type":["image"]},"action":{"type":"ignore-previous-rules"}},
     {"trigger":{"url-filter":"^data:image/jpeg;base64,","resource-type":["image"]},"action":{"type":"ignore-previous-rules"}}]
    """#
    private static let common = "default-src 'none'; base-uri 'none'; form-action 'none'; object-src 'none'; connect-src 'none'; worker-src 'none'; style-src 'unsafe-inline'; webrtc 'block'"
    private static let shellPolicy = common + "; script-src 'none'; frame-src " + frame.absoluteString
    private static let guestPolicy = common + "; script-src 'unsafe-inline'; frame-src 'none'; img-src data:"
    private static let staticPolicy = common + "; script-src 'none'; frame-src 'none'; img-src data:"
    private static let denied = ["camera", "microphone", "display-capture", "geolocation", "payment", "fullscreen",
                                 "autoplay", "picture-in-picture", "clipboard-read", "clipboard-write", "web-share",
                                 "accelerometer", "gyroscope", "magnetometer", "publickey-credentials-get", "publickey-credentials-create"]
    static let theme = """
        @layer exec-defaults {
          :root {color-scheme:light dark; font: 1em/1.4 -apple-system,system-ui,sans-serif; --exec-label:CanvasText;
            --exec-secondary-label:GrayText; --exec-accent:-apple-system-blue; --exec-separator:-apple-system-separator;
            --exec-series-1:-apple-system-blue; --exec-series-2:-apple-system-orange; --exec-series-3:-apple-system-purple; --exec-series-4:-apple-system-green}
          body {margin:0;color:var(--exec-label)} .exec-card {padding:1em;border:1px solid var(--exec-separator);border-radius:8px}
        }
        """
    private static func head(_ policy: String) -> String {
        """
        <!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="\(policy)"><meta http-equiv="x-dns-prefetch-control" content="off">
        """
    }

    private var resources: [URL: (policy: String, data: Data)]

    init(staticSource: String?) {
        if let staticSource {
            resources = [Self.preview: (Self.staticPolicy + "; sandbox", Data("""
                \(Self.head(Self.staticPolicy))<style>\(Self.theme)</style>\(staticSource)
                """.utf8))]
        } else {
            // Neither document contains guest bytes. Both the iframe attribute and
            // response sandbox omit same-origin, forms, popups, downloads and navigation.
            let shell = """
                \(Self.head(Self.shellPolicy))
                <style>html,body,iframe{border:0;margin:0;padding:0;width:100%;height:100%;display:block;background:transparent}body{overflow:hidden}</style>
                <iframe title="Illustration" sandbox="allow-scripts" referrerpolicy="no-referrer"
                  allow="\(Self.denied.map { "\($0) 'none'" }.joined(separator: "; "))" src="\(Self.frame.absoluteString)"></iframe>
                """
            resources = [Self.shell: (Self.shellPolicy, Data(shell.utf8)),
                         Self.frame: (Self.guestPolicy + "; sandbox allow-scripts", Data((Self.head(Self.guestPolicy) + "<body></body>").utf8))]
        }
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard task.request.httpMethod == "GET", let url = task.request.url,
              let resource = resources.removeValue(forKey: url) else { task.didFailWithError(URLError(.resourceUnavailable)); return }
        let headers = ["Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-store",
                       "Content-Security-Policy": resource.policy, "Permissions-Policy": Self.denied.map { "\($0)=()" }.joined(separator: ", "),
                       "X-DNS-Prefetch-Control": "off", "Referrer-Policy": "no-referrer", "X-Content-Type-Options": "nosniff"]
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)
        else { task.didFailWithError(URLError(.cannotParseResponse)); return }
        task.didReceive(response)
        task.didReceive(resource.data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {} // Served synchronously.
}

/// Keep native drops (including Files and Photos) out of WebKit without putting
/// an overlay over canvas gestures, buttons or range controls.
private final class IllustrationSurface: WKWebView {
    weak var receiver: ImageReceiver? { didSet { observeViewport() } }
    private var scrolling: NSKeyValueObservation?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        observeViewport()
    }

    private func observeViewport() {
        scrolling = nil
        // A hosted transcript row can be prepared or retained outside the viewport.
        if receiver != nil, window != nil {
            var ancestor = superview
            while let view = ancestor {
                if let table = view as? UITableView {
                    scrolling = table.observe(\.contentOffset) { [weak self] _, _ in
                        MainActor.assumeIsolated { self?.updateVisibility() }
                    }
                    break
                }
                ancestor = view.superview
            }
        }
        updateVisibility()
    }

    private func updateVisibility() {
        guard let receiver else { return }
        guard window != nil else { receiver.setVisible(false); return }
        var rect = bounds, child: UIView = self
        while let parent = child.superview {
            rect = child.convert(rect, to: parent)
            if parent.clipsToBounds || parent is UIWindow { rect = rect.intersection(parent.bounds) }
            if parent.isHidden || rect.isEmpty { receiver.setVisible(false); return }
            child = parent
        }
        receiver.setVisible(true)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        func disableTransfers(in view: UIView) {
            for interaction in view.interactions {
                if interaction is UIDropInteraction { view.removeInteraction(interaction) }
                if let drag = interaction as? UIDragInteraction { drag.isEnabled = false }
            }
            for child in view.subviews { disableTransfers(in: child) }
        }
        disableTransfers(in: self)
        updateVisibility()
    }
}

private struct IllustrationWebView: UIViewRepresentable {
    let source: String
    let rules: WKContentRuleList
    let mode: RenderMode
    @Binding var height: CGFloat
    let onOpenImage: IllustrationImageOpener?
    let onReady: ((ImageReceiver) -> Void)?
    let onFailure: () -> Void

    private static let layout = WKContentWorld.world(name: "MobileIllustrationLayout")
    private var firstURL: URL { mode == .interactive ? IllustrationDocument.shell : IllustrationDocument.preview }

    func makeCoordinator() -> Coordinator { Coordinator(owner: self) }

    func makeUIView(context: Context) -> WKWebView {
        let interactive = mode == .interactive
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = interactive
        if interactive { config.defaultWebpagePreferences.isLockdownModeEnabled = true }
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.preferences.isFraudulentWebsiteWarningEnabled = false
        config.preferences.isElementFullscreenEnabled = false
        config.preferences.isTextInteractionEnabled = false
        config.dataDetectorTypes = []
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.allowsAirPlayForMediaPlayback = false
        config.allowsPictureInPictureMediaPlayback = false
        if #available(iOS 18.0, *) { config.writingToolsBehavior = .none }
        config.userContentController.add(rules)
        if interactive {
            config.userContentController.add(context.coordinator, contentWorld: Self.layout, name: "height")
            config.userContentController.add(context.coordinator, contentWorld: Self.layout, name: "openImage")
        }
        config.setURLSchemeHandler(IllustrationDocument(staticSource: interactive ? nil : source), forURLScheme: "exec-illustration")

        let view = IllustrationSurface(frame: .zero, configuration: config)
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        view.scrollView.isScrollEnabled = false
        view.isUserInteractionEnabled = interactive
        view.allowsLinkPreview = false
        view.setAllMediaPlaybackSuspended(true, completionHandler: nil)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        context.coordinator.view = view
        if !interactive { context.coordinator.observeStaticSize(of: view) }
        view.load(URLRequest(url: firstURL))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        context.coordinator.owner = self // Refresh callback/scene state without reloading the document.
    }

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.view = nil
        coordinator.sizeObservation = nil
        view.configuration.userContentController.removeScriptMessageHandler(forName: "height", contentWorld: layout)
        view.configuration.userContentController.removeScriptMessageHandler(forName: "openImage", contentWorld: layout)
        view.navigationDelegate = nil
        view.uiDelegate = nil
        view.stopLoading()
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        private enum Phase { case initial, mainResponse, frameAction, frameResponse, sealed, running, failed }
        private var phase = Phase.initial
        fileprivate var owner: IllustrationWebView
        private var deliveredURLs: [String: String] = [:] // At most four validated source values per publication.
        private var opening = false
        private var guest: WKFrameInfo?
        weak var view: WKWebView?
        var sizeObservation: NSKeyValueObservation?

        init(owner: IllustrationWebView) { self.owner = owner }

        private func setHeight(_ h: CGFloat) {
            guard view != nil, h.isFinite else { return }
            let height = max(96, ceil(h))
            if owner.height != height { owner.height = height }
        }

        func observeStaticSize(of view: WKWebView) {
            sizeObservation = view.scrollView.observe(\.contentSize, options: [.new]) { [weak self] _, change in
                guard let h = change.newValue?.height else { return }
                Task { @MainActor [weak self] in self?.setHeight(h) }
            }
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard owner.mode == .interactive, phase == .running, let view, message.webView === view,
                  !message.frameInfo.isMainFrame, message.frameInfo.request.url == IllustrationDocument.frame else { return }
            switch message.name {
            case "height":
                if let h = message.body as? Double { setHeight(h) }
            case "openImage":
                guard !opening, canOpen(in: view), let body = message.body as? [String: Any],
                      let url = body["url"] as? String, let label = body["label"] as? String, label.utf16.count <= 128,
                      let edges = body["edges"] as? [Double], let rect = imageRect(edges, in: view.bounds) else { return }
                let tapBounds = view.bounds
                opening = true
                Task { @MainActor in
                    defer { opening = false }
                    guard let data = await IllustrationRaster.openData(url, source: owner.source, delivered: deliveredURLs),
                          canOpen(in: view), view.bounds == tapBounds else { return }
                    owner.onOpenImage?(data, label.isEmpty ? "Illustration image" : label, view, rect)
                }
            default: break
            }
        }

        // The shell's borderless iframe fills the web view. Its normalized viewport edges
        // map directly to view-local points, regardless of CSS pixel density.
        private func imageRect(_ edges: [Double], in bounds: CGRect) -> CGRect? {
            guard edges.count == 4, edges.allSatisfy({ $0.isFinite && (0...1).contains($0) }),
                  edges[0] < edges[2], edges[1] < edges[3], !bounds.isEmpty,
                  bounds.minX.isFinite, bounds.maxX.isFinite, bounds.minY.isFinite, bounds.maxY.isFinite else { return nil }
            let rect = CGRect(x: bounds.minX + edges[0] * bounds.width, y: bounds.minY + edges[1] * bounds.height,
                              width: (edges[2] - edges[0]) * bounds.width, height: (edges[3] - edges[1]) * bounds.height)
            return rect.isEmpty ? nil : rect
        }

        private func canOpen(in webView: WKWebView) -> Bool {
            guard owner.onOpenImage != nil, phase == .running, view === webView, webView.isUserInteractionEnabled,
                  webView.url == IllustrationDocument.shell, let window = webView.window, !window.isHidden,
                  window.windowScene.map({ $0.activationState == .foregroundActive }) != false else { return false }
            return true
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard webView === view, action.navigationType == .other, !action.shouldPerformDownload,
                  action.sourceFrame.isMainFrame, let target = action.targetFrame, action.request.httpMethod == "GET" else { return .cancel }
            switch (phase, target.isMainFrame, action.request.url) {
            case (.initial, true, owner.firstURL): phase = .mainResponse
            case (.frameAction, false, IllustrationDocument.frame): guest = target; phase = .frameResponse
            default: return .cancel
            }
            return .allow
        }

        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
            guard webView === view, response.canShowMIMEType, response.response.mimeType == "text/html" else { return .cancel }
            switch (phase, response.isForMainFrame, response.response.url) {
            case (.mainResponse, true, owner.firstURL): phase = owner.mode == .interactive ? .frameAction : .sealed
            case (.frameResponse, false, IllustrationDocument.frame): phase = .sealed
            default: return .cancel
            }
            return .allow
        }

        // Lockdown is a public configuration request, not the proof. Probe the pristine
        // page world (not an isolated global) before even sending the source argument.
        private static let safe = """
            self !== top && parent === top && self.origin === 'null' && location.href === '\(IllustrationDocument.frame.absoluteString)' &&
            !('RTCPeerConnection' in self) && !('webkitRTCPeerConnection' in self) && !('WebTransport' in self)
            """
        private static let render = """
            if (!(\(safe))) return false;
            const sheet = new CSSStyleSheet(); sheet.replaceSync(theme);
            document.open(); document.adoptedStyleSheets = [sheet];
            document.write(source); document.close(); return true;
            """

        private static let deliver = """
            if (!(\(safe))) return false;
            for (const img of document.querySelectorAll('img[data-exec-source]')) {
              if (img.getAttribute('data-exec-source') !== detail.name) continue;
              if (detail.value === null) img.removeAttribute('src'); else img.src = detail.value;
            }
            window.dispatchEvent(new CustomEvent('exec-source', {detail}));
            return true;
            """

        // Bubble, never cancel or intercept. The page world cannot call this handler or mint a trusted click.
        private static let observeImageTaps = """
            addEventListener('click', event => {
              if (!event.isTrusted || event.defaultPrevented || event.button !== 0 || event.detail !== 1 ||
                  event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return;
              const img = event.target;
              if (!(img instanceof HTMLImageElement) || !img.complete || !img.naturalWidth || img.isContentEditable ||
                  document.elementFromPoint(event.clientX, event.clientY) !== img ||
                  !img.checkVisibility({checkOpacity:true, checkVisibilityCSS:true})) return;
              const control = 'a,button,input,select,textarea,label,summary,[tabindex],[onclick],[aria-haspopup],' +
                '[role]:not([role="img"]),[usemap],[draggable="true"]';
              if (event.composedPath().some(el => el instanceof Element && (el.onclick || el.matches(control)))) return;
              const url = img.currentSrc;
              if (url.length > \(IllustrationRaster.maxURLLength) ||
                  !(url.startsWith('data:image/png;base64,') || url.startsWith('data:image/jpeg;base64,'))) return;
              const {left, top, right, bottom} = img.getBoundingClientRect();
              const w = window.innerWidth, h = window.innerHeight;
              if (![left, top, right, bottom, w, h].every(Number.isFinite) || w <= 0 || h <= 0) return;
              const edges = [Math.max(0, left) / w, Math.max(0, top) / h,
                             Math.min(w, right) / w, Math.min(h, bottom) / h];
              if (edges[0] >= edges[2] || edges[1] >= edges[3]) return;
              webkit.messageHandlers.openImage.postMessage({url, label:img.alt.slice(0,128), edges});
            }, {passive:true});
            """

        // Measure the actual guest at the proposed row width, not the shell (whose
        // 100%-height iframe just echoes the host's height). Coalesce DOM/resize bursts.
        private static let measure = """
            (() => {
              // Fragments without a doctype otherwise inherit WebKit's viewport-height
              // body floor, preventing a once-tall preview from ever shrinking again.
              const quirks = new CSSStyleSheet();
              quirks.replaceSync('@layer { :where(html,body) { height:fit-content } }');
              let pending = false, previous = -1;
              function measure() {
                pending = false;
                const body = document.body;
                if (!body) return;
                const backCompat = document.compatMode === 'BackCompat';
                if (backCompat) document.adoptedStyleSheets.push(quirks);
                let h;
                try {
                  const rect = body.getBoundingClientRect();
                  let bottom = rect.top + body.scrollHeight;
                  if (document.scrollingElement === body) {
                    const range = document.createRange(); range.selectNodeContents(body);
                    bottom = range.getBoundingClientRect().bottom;
                  }
                  h = Math.ceil(scrollY + Math.max(document.documentElement.getBoundingClientRect().bottom,
                    Math.max(rect.bottom, bottom) + (parseFloat(getComputedStyle(body).marginBottom) || 0)));
                } finally { if (backCompat) document.adoptedStyleSheets.pop(); }
                if (h !== previous) { previous = h; webkit.messageHandlers.height.postMessage(h); }
              }
              function schedule() { if (!pending) { pending = true; setTimeout(measure, 32); } }
              new ResizeObserver(schedule).observe(document.documentElement);
              new MutationObserver(schedule).observe(document, {subtree:true, childList:true, attributes:true, characterData:true});
              addEventListener('resize', schedule); addEventListener('load', schedule, true); measure();
            })()
            """

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard webView === view else { return }
            guard phase == .sealed else { if phase != .running { fail() }; return }
            guard owner.mode == .interactive else { return }
            guard let guest else { fail(); return }
            phase = .running
            Task { @MainActor [self] in
                do {
                    guard try await webView.evaluateJavaScript(Self.safe, in: guest, contentWorld: .page) as? Bool == true,
                          view === webView, phase == .running else { fail(); return }
                    guard try await webView.callAsyncJavaScript(Self.render, arguments: ["source": owner.source, "theme": IllustrationDocument.theme],
                                                                in: guest, contentWorld: .page) as? Bool == true else { fail(); return }
                    guard view === webView, phase == .running else { return }
                    _ = try await webView.evaluateJavaScript(Self.observeImageTaps, in: guest, contentWorld: IllustrationWebView.layout)
                    _ = try await webView.evaluateJavaScript(Self.measure, in: guest, contentWorld: IllustrationWebView.layout)
                    guard let onReady = owner.onReady, view === webView, phase == .running else { return }
                    // document.close() need not have fired load yet. Let even listeners
                    // installed by the authored load handler run before the first cache hit.
                    _ = try await webView.callAsyncJavaScript("""
                        if (document.readyState !== 'complete') await new Promise(done => addEventListener('load', done, {once:true}));
                        return true;
                        """, arguments: [:], in: guest, contentWorld: IllustrationWebView.layout)
                    guard view === webView, phase == .running else { return }
                    let receiver = ImageReceiver { [weak self] name, value in
                        guard let self else { throw CancellationError() }
                        try await send(name: name, value: value)
                    }
                    (webView as? IllustrationSurface)?.receiver = receiver
                    onReady(receiver)
                } catch { fail() }
            }
        }

        private func send(name: String, value: String?) async throws {
            guard !Task.isCancelled, phase == .running, let view, let window = view.window, !window.isHidden,
                  window.windowScene.map({ $0.activationState == .foregroundActive }) != false, view.url == IllustrationDocument.shell,
                  let guest else { throw CancellationError() }
            let detail: [String: Any] = ["kind": "image", "name": name, "value": value as Any? ?? NSNull()]
            guard try await view.callAsyncJavaScript(Self.deliver, arguments: ["detail": detail],
                                                     in: guest, contentWorld: .page) as? Bool == true
            else { throw URLError(.resourceUnavailable) }
            deliveredURLs[name] = value
        }

        private func fail() {
            guard view != nil, phase != .failed else { return }
            phase = .failed
            owner.onFailure()
        }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { fail() }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { fail() }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { fail() }
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }
        func webView(_ webView: WKWebView, contextMenuConfigurationFor elementInfo: WKContextMenuElementInfo) async -> UIContextMenuConfiguration? { nil }
        func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async {}
        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async -> Bool { false }
        func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                     initiatedByFrame frame: WKFrameInfo) async -> String? { nil }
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
