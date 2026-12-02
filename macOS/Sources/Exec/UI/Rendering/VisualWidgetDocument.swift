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

    // The in-app shell never incorporates guest data. In the portable shell the
    // only guest document is a quoted, HTML-escaped srcdoc (never a file URL).
    private static func shellHTML(policy: String, frameSource: String) -> String {
        """
        \(head(policy: policy))
        <style>html,body,iframe{border:0;margin:0;padding:0;background:transparent;width:100%;height:100%;display:block}body{overflow:hidden}</style>
        <title>Interactive visual</title></head><body><iframe title="Interactive visual" sandbox="allow-scripts" referrerpolicy="no-referrer"
        allow="\(deniedFeatures.map { "\($0) 'none'" }.joined(separator: "; "))" \(frameSource)></iframe></body></html>
        """
    }

    private static let shellData = Data(shellHTML(policy: shellPolicy, frameSource: "src=\"\(frame.absoluteString)\"").utf8)
    private let frameHTML: Data
    private let frameResponsePolicy: String

    init(widget: VisualWidget, fallback: String) {
        let isSVG = widget.authoredDocument?.format == .svg
        // WebKit's isolated-world layout observer needs timers, even for an
        // image. Keep the opaque sandbox; CSP forbids *all page scripts* for SVG.
        frameResponsePolicy = (isSVG ? Self.svgPolicy : Self.framePolicy) + "; sandbox allow-scripts"
        frameHTML = Data(Self.guestHTML(widget: widget, fallback: fallback, portable: false).utf8)
    }

    static func portableHTML(widget: VisualWidget) -> Data {
        if let file = widget.authoredDocument, file.format == .svg {
            // Export an inert HTML image wrapper, never an executable .svg file.
            return Data(svgHTML(source: file.source, fallback: widget.summary).utf8)
        }
        let title = widget.title.isEmpty ? "Interactive visual" : widget.title
        let guest = guestHTML(widget: widget, fallback: widget.summary.isEmpty ? title : widget.summary, portable: true)
        // srcdoc inherits the parent's CSP: permit inline code, but only the opaque
        // child contains any script. No host listeners, navigation URLs or bridge.
        return Data(shellHTML(policy: framePolicy, frameSource: "srcdoc=\"\(escapeHTML(guest))\"").utf8)
    }

    private static func escapeHTML(_ string: String) -> String {
        string.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    // SVG is always decoded by WebKit's restricted image renderer. Neither XML,
    // foreignObject markup nor URLs from the original become part of this DOM.
    private static func svgHTML(source: String, fallback: String) -> String {
        """
        \(head(policy: svgPolicy))
        <style>html,body{margin:0}img{display:block;max-width:100%;height:auto;pointer-events:none}</style>
        </head><body><img alt="\(escapeHTML(fallback))" draggable="false" src="data:image/svg+xml;base64,\(Data(source.utf8).base64EncodedString())"></body></html>
        """
    }

    private static func guestHTML(widget: VisualWidget, fallback: String, portable: Bool) -> String {
        if let file = widget.authoredDocument, file.format == .svg { return svgHTML(source: file.source, fallback: fallback) }
        // Native rendering requires Lockdown's restricted environment before parsing
        // guest markup. A browser file has no Lockdown/content rules; suppress known
        // peer constructors in this realm in addition to CSP (support varies).
        let transportGuard = portable ? """
            for (const key of ['RTCPeerConnection','webkitRTCPeerConnection','mozRTCPeerConnection','WebTransport']) {
              if (key in self) Object.defineProperty(self, key, {value:undefined, writable:false, configurable:false});
            }
            """ : """
            if ('RTCPeerConnection' in self || 'webkitRTCPeerConnection' in self || 'WebTransport' in self) return;
            """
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
              const theme = document.querySelector('style');
              document.open();
              document.write(source);
              document.head?.prepend(theme);
              document.close();
            }, {once:true});
            """
        } else {
            render = """
            const summary = document.querySelector('p');
            const style = document.createElement('style');
            const showSummary = () => { style.remove(); document.body.replaceChildren(summary); };
            window.addEventListener('error', showSummary);
            window.addEventListener('unhandledrejection', showSummary);
            try {
              style.textContent = decode('\(encoded(widget.css))');
              document.head.append(style);
              document.body.innerHTML = decode('\(encoded(widget.html))');
              const script = document.createElement('script');
              script.textContent = decode('\(encoded(widget.javascript))');
              document.body.append(script);
            } catch { showSummary(); }
            """
        }
        return """
        \(head(policy: framePolicy))
        <style>\(theme)</style></head><body><p>\(escapeHTML(fallback))</p><script>
        (() => {
          if (self === top || self.origin !== 'null') return;
          \(transportGuard)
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

    // Semantic macOS colors (control accent like AppColors.systemAccent), rather
    // than a one-time RGB snapshot. WebKit re-resolves these and the accessibility
    // media queries in place when the system settings or enclosing window change.
    private static let theme = """
    :root {
      color-scheme:light dark;
      --exec-accent:#006adb; --exec-label:CanvasText; --exec-secondary-label:GrayText; --exec-separator:#888;
      --exec-series-1:#2879d0; --exec-series-2:#d87716; --exec-series-3:#a65ad2; --exec-series-4:#278657;
      font:13px -apple-system,system-ui,sans-serif; color:var(--exec-label); accent-color:var(--exec-accent);
    }
    @supports (color:-apple-system-label) and (color:-apple-system-control-accent) { :root {
      --exec-accent:-apple-system-control-accent; --exec-label:-apple-system-label;
      --exec-secondary-label:-apple-system-secondary-label; --exec-separator:-apple-system-separator;
      --exec-series-1:-apple-system-blue; --exec-series-2:-apple-system-orange;
      --exec-series-3:-apple-system-purple; --exec-series-4:-apple-system-green;
    } }
    *,*::before,*::after { box-sizing:border-box }
    :where(html,body) { margin:0; padding:0; background:transparent }
    button,input,select,textarea { font:inherit }
    :focus-visible { outline:2px solid var(--exec-accent); outline-offset:2px }
    @media (prefers-contrast:more) { :root { --exec-secondary-label:var(--exec-label); --exec-separator:var(--exec-label) } }
    @media (prefers-reduced-motion:reduce) {
      *,*::before,*::after { animation-duration:0s !important; animation-iteration-count:1 !important;
        transition-duration:0s !important; scroll-behavior:auto !important }
    }
    """
}
