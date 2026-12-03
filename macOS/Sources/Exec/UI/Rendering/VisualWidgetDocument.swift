import Foundation
import WebKit

/// The scheme has exactly two read-only resources. Neither resource resolves paths,
/// serves app assets, proxies a request, or shares state with another surface.
@MainActor final class VisualWidgetDocument: NSObject, WKURLSchemeHandler {
    static let scheme = "exec-widget"
    static let shell = URL(string: "exec-widget://render/shell")!
    static let frame = URL(string: "exec-widget://render/frame")!

    // Deny URL loads (including non-navigation loads) before either document is parsed.
    // Only the two locally supplied *documents* are exceptions, not the whole scheme.
    static let resourceRules = #"""
    [
      {"trigger":{"url-filter":".*"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^exec-widget://render/shell$","resource-type":["document"]},"action":{"type":"ignore-previous-rules"}},
      {"trigger":{"url-filter":"^exec-widget://render/frame$","resource-type":["document"]},"action":{"type":"ignore-previous-rules"}}
    ]
    """#

    private static let commonPolicy = "default-src 'none'; base-uri 'none'; object-src 'none'; form-action 'none'; connect-src 'none'; worker-src 'none'; style-src 'unsafe-inline'"
    private static let shellPolicy = commonPolicy + "; script-src 'none'; frame-src " + frame.absoluteString
    private static let framePolicy = commonPolicy + "; script-src 'unsafe-inline'; frame-src 'none'; webrtc 'block'"
    private static let svgPolicy = commonPolicy + "; script-src 'none'; frame-src 'none'; img-src data:"
    private static let deniedFeatures = [
        "camera", "microphone", "display-capture", "geolocation", "payment", "fullscreen",
        "clipboard-read", "clipboard-write", "web-share", "autoplay", "picture-in-picture",
        "publickey-credentials-get", "publickey-credentials-create", "screen-wake-lock"
    ]

    // Supply the policy both as response metadata and before any document content.
    // The additional CSP sandbox is header-only; the iframe always has its own sandbox.
    private static func head(policy: String) -> String {
        """
        <!doctype html><html><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="\(policy)">
        <meta http-equiv="x-dns-prefetch-control" content="off"><meta name="color-scheme" content="light dark">
        """
    }

    // The shell never incorporates guest data.
    private static let shellData = Data("""
        \(head(policy: shellPolicy))
        <style>html,body,iframe{border:0;margin:0;padding:0;background:transparent;width:100%;height:100%;display:block}body{overflow:hidden}</style>
        <title>Interactive visual</title></head><body><iframe title="Interactive visual" sandbox="allow-scripts" referrerpolicy="no-referrer"
        allow="\(deniedFeatures.map { "\($0) 'none'" }.joined(separator: "; "))" src="\(frame.absoluteString)"></iframe></body></html>
        """.utf8)
    private let frameHTML: Data
    private let frameResponsePolicy: String

    // Only the verified native projection carries a publication ID. Inspection,
    // decoded snapshots, legacy fragments and standalone SVG stay offline.
    static func liveSources(for widget: VisualWidget) -> [VisualWidget.LiveSource] {
        guard widget.publicationID != nil, let file = widget.authoredDocument, file.format == nil else { return [] }
        return widget.liveSources
    }

    init(widget: VisualWidget, accent: String) {
        let isSVG = widget.authoredDocument?.format == .svg
        let liveImages = Self.liveSources(for: widget).contains { $0.kind == .image }
        let policy = isSVG ? Self.svgPolicy : Self.framePolicy + (liveImages ? "; img-src data:" : "")
        // WebKit's isolated-world layout observer needs timers, even for an
        // image. Keep the opaque sandbox; CSP forbids *all page scripts* for SVG.
        frameResponsePolicy = policy + "; sandbox allow-scripts"
        frameHTML = Data(Self.guestHTML(widget: widget, accent: accent, policy: policy).utf8)
    }

    // SVG is always decoded by WebKit's restricted image renderer. Neither XML,
    // foreignObject markup nor URLs from the original become part of this DOM.
    private static func svgHTML(source: String) -> String {
        // WebKit collapses a failed inline image with empty alt text. A block
        // image paints a broken-image icon instead. Avoid inline baseline space.
        """
        \(head(policy: svgPolicy))
        <style>html,body{margin:0}body{line-height:0}img{display:inline;vertical-align:top;max-width:100%;height:auto;pointer-events:none}</style>
        </head><body><img alt="" draggable="false" src="data:image/svg+xml;base64,\(Data(source.utf8).base64EncodedString())"></body></html>
        """
    }

    // A measurement can also identify the empty bootstrap. Apply the bootstrap's
    // offline-realm check to deliveries too; a guest exposing a direct network transport stays inert.
    private static let requireOfflineGuest = """
        if (self === top || parent !== top || self.origin !== 'null') return;
        if ('RTCPeerConnection' in self || 'webkitRTCPeerConnection' in self || 'WebTransport' in self) return;
        """

    // Called only in the sealed guest's page world. Names, data and script bytes
    // are structured arguments, never interpolated into markup or these functions.
    static let deliverSource = """
        \(requireOfflineGuest)
        if (detail.kind === 'image') {
          for (const img of document.querySelectorAll('img[data-exec-source]')) {
            if (img.getAttribute('data-exec-source') !== detail.name) continue;
            if (detail.value === null) img.removeAttribute('src'); else img.src = detail.value;
          }
        } else if (detail.kind === 'text') {
          for (const pre of document.querySelectorAll('pre[data-exec-source]')) {
            if (pre.getAttribute('data-exec-source') === detail.name) pre.textContent = detail.value ?? '';
          }
        }
        window.dispatchEvent(new CustomEvent('exec-source', {detail}));
        """

    // A one-shot fence in the layout world, after synchronous event listeners
    // (including library listeners) had a chance to choose their own image.
    static let settleFirstPaint = """
        \(requireOfflineGuest)
        const values = new Set(pixels);
        // A canvas/CSS consumer need not leave an <img> in the tree. Join the
        // load of these local bytes, not a guest URL. Let load handlers draw
        // before requesting a decode: a concurrent decode on another Image
        // sharing the raster can interfere with WebKit canvas drawImage().
        await Promise.all(Array.from(values, value => new Promise(done => {
          const probe = new Image();
          probe.onload = probe.onerror = () => setTimeout(done, 0);
          probe.src = value;
        })));
        const targets = Array.from(document.images).filter(img => img.loading !== 'lazy' &&
          values.has(img.currentSrc || img.src));
        await Promise.allSettled(targets.map(img => img.decode()));
        // rAF precedes paint, and can be suspended in a hidden window. Yield
        // through the rendering turn if visible, just the next task otherwise.
        await new Promise(resolve => {
          function finish() {
            document.removeEventListener('visibilitychange', finish);
            setTimeout(resolve, 0);
          }
          if (document.hidden) finish();
          else {
            document.addEventListener('visibilitychange', finish, {once:true});
            requestAnimationFrame(finish);
          }
        });
        """

    static let deliverLibrary = """
        \(requireOfflineGuest)
        let available = false;
        if (code !== null) {
          try {
            const script = document.createElement('script');
            script.textContent = code;
            (document.head || document.documentElement).append(script);
            available = true;
          } catch { /* No safe replay if an insertion failed partway through. */ }
        }
        window.dispatchEvent(new CustomEvent('exec-library', {detail: {name, available}}));
        return available;
        """

    private static func guestHTML(widget: VisualWidget, accent: String, policy: String) -> String {
        if let file = widget.authoredDocument, file.format == .svg { return svgHTML(source: file.source) }
        func encoded(_ string: String) -> String { Data(string.utf8).base64EncodedString() }
        let render: String
        if let file = widget.authoredDocument {
            // Start a fresh HTML parser, not innerHTML (which makes scripts inert).
            // Wait for the bootstrap parser to finish: document.open() inside a
            // parser-inserted script would be ignored. This is the same sandboxed
            // Document/realm with the same CSP, not a navigation to a blob/file.
            render = """
            document.addEventListener('DOMContentLoaded', () => {
              const source = decode('\(encoded(file.source))');
              // Only the trusted bootstrap exists here. Adopt its CSS without
              // writing any tokens ahead of the guest's doctype or head scripts.
              const themeSheet = new CSSStyleSheet();
              themeSheet.replaceSync(document.querySelector('style').textContent);
              document.open();
              document.adoptedStyleSheets = [themeSheet];
              document.write(source);
              document.close();
            }, {once:true});
            """
        } else {
            render = """
            const style = document.createElement('style');
            const clearGuest = () => { style.remove(); document.body.replaceChildren(); };
            window.addEventListener('error', clearGuest);
            window.addEventListener('unhandledrejection', clearGuest);
            try {
              style.textContent = decode('\(encoded(widget.css))');
              document.head.append(style);
              document.body.innerHTML = decode('\(encoded(widget.html))');
              const script = document.createElement('script');
              script.textContent = decode('\(encoded(widget.javascript))');
              document.body.append(script);
            } catch { clearGuest(); }
            """
        }
        return """
        \(head(policy: policy))
        <style>:where(:root) { --exec-native-accent:\(accent) }
        \(theme)</style></head><body><script data-exec-bootstrap>
        (() => {
          \(requireOfflineGuest)
          const decode = s => new TextDecoder().decode(Uint8Array.from(atob(s), c => c.charCodeAt(0)));
          \(render)
        })();
        </script></body></html>
        """
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard task.request.httpMethod == "GET", let url = task.request.url,
              url == Self.shell || url == Self.frame else {
            task.didFailWithError(URLError(.resourceUnavailable)); return
        }
        let shell = url == Self.shell
        let headers = [
            "Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-store",
            "Content-Security-Policy": shell ? Self.shellPolicy : frameResponsePolicy,
            "Permissions-Policy": Self.deniedFeatures.map { "\($0)=()" }.joined(separator: ", "),
            "Referrer-Policy": "no-referrer", "X-DNS-Prefetch-Control": "off", "X-Content-Type-Options": "nosniff"
        ]
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers) else {
            task.didFailWithError(URLError(.cannotParseResponse)); return
        }
        task.didReceive(response)
        task.didReceive(shell ? Self.shellData : frameHTML)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {} // No asynchronous tasks to cancel.

    // Seed first paint from AppKit. Mounted surfaces update the private variable in
    // place; authored overrides of the public --exec-accent still win normally.
    private static let theme = """
    @layer exec-defaults {
      :where(:root) {
        color-scheme:light dark;
        --exec-accent:var(--exec-native-accent); --exec-label:CanvasText; --exec-secondary-label:GrayText; --exec-separator:#888;
        --exec-series-1:#2879d0; --exec-series-2:#d87716; --exec-series-3:#a65ad2; --exec-series-4:#278657;
        font:13px/1.4 -apple-system,system-ui,sans-serif; color:var(--exec-label); accent-color:var(--exec-accent);
        /* Inherited by inline SVG; explicit SVG paint (including fill="none") still wins. */
        fill:currentColor;
      }
      @supports (color:-apple-system-label) { :where(:root) {
        --exec-label:-apple-system-label;
        --exec-secondary-label:-apple-system-secondary-label; --exec-separator:-apple-system-separator;
        --exec-series-1:-apple-system-blue; --exec-series-2:-apple-system-orange;
        --exec-series-3:-apple-system-purple; --exec-series-4:-apple-system-green;
      } }
      *,*::before,*::after { box-sizing:border-box }
      :where(html,body) { margin:0; padding:0; background:transparent }
      :where(h1,h2,h3,h4,h5,h6) { margin:0 0 .4em; font-weight:600; line-height:1.2 }
      :where(h1) { font-size:1.6em }
      :where(h2) { font-size:1.35em }
      :where(h3) { font-size:1.15em }
      :where(h4,h5,h6) { font-size:1em }
      :where(table) { border-collapse:collapse; font:inherit; color:inherit; font-variant-numeric:tabular-nums }
      :where(th,td) { text-align:start; padding:.35em .65em; border-bottom:1px solid var(--exec-separator) }
      :where(th) { font-weight:600 }
      :where(caption,figcaption) { text-align:start; font-size:.92em; color:var(--exec-secondary-label) }
      :where(caption) { padding-block-end:.4em }
      /* Keep the native bezel, checked/disabled states and keyboard handling. */
      :where(button,input,select,textarea) { font:inherit }
      :where(button,input[type=button],input[type=submit],input[type=reset]) {
        min-block-size:1.8em; padding-inline:.75em; font-weight:500;
      }
      :where(.exec-card) {
        padding:1em; border:1px solid var(--exec-separator); border-radius:8px;
        background:color-mix(in srgb,var(--exec-label) 4%,transparent);
      }
      :where(:focus-visible) { outline:2px solid var(--exec-accent); outline-offset:2px }
      @media (prefers-contrast:more) { :where(:root) { --exec-secondary-label:var(--exec-label); --exec-separator:var(--exec-label) } }
      @media (prefers-reduced-motion:reduce) {
        *,*::before,*::after { animation-duration:0s !important; animation-iteration-count:1 !important;
          transition-duration:0s !important; scroll-behavior:auto !important }
      }
    }
    """
}
