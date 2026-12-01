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

    // Intentionally independent of *every* field in the widget. No host scripts,
    // srcdoc interpolation, message listener, file base URL, or navigation targets.
    private static let shellHTML = """
    \(head(policy: shellPolicy))
    <style>html,body,iframe{border:0;margin:0;width:100%;height:100%;display:block}body{overflow:hidden}</style>
    </head><body><iframe title="Interactive visual" sandbox="allow-scripts" referrerpolicy="no-referrer"
    allow="\(deniedFeatures.map { "\($0) 'none'" }.joined(separator: "; "))" src="\(frame.absoluteString)"></iframe></body></html>
    """

    private let frameHTML: Data

    init(widget: VisualWidget, fallback: String) {
        // Only base64 enters script literals, and only in the opaque guest. Even HTML
        // end tags in CSS/JS are ordinary bytes. CSP and the outer document are fixed.
        func encoded(_ string: String) -> String { Data(string.utf8).base64EncodedString() }
        let text = fallback.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        frameHTML = Data("""
        \(Self.head(policy: Self.framePolicy))
        <style>\(Self.theme)</style></head><body><p>\(text)</p><script>
        (() => {
          // Peer transports are not ordinary URL loads. Require Lockdown WebKit's
          // restricted environment *before* parsing any guest markup or running JS.
          if (self === top || self.origin !== 'null' || 'RTCPeerConnection' in self ||
              'webkitRTCPeerConnection' in self || 'WebTransport' in self) return;
          const decode = s => new TextDecoder().decode(Uint8Array.from(atob(s), c => c.charCodeAt(0)));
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
        })();
        </script></body></html>
        """.utf8)
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard task.request.httpMethod == "GET", let url = task.request.url,
              url == Self.shell || url == Self.frame else {
            task.didFailWithError(URLError(.resourceUnavailable)); return
        }
        let shell = url == Self.shell
        let headers = [
            "Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-store",
            "Content-Security-Policy": shell ? Self.shellPolicy : Self.framePolicy + "; sandbox allow-scripts",
            "Permissions-Policy": Self.deniedFeatures.map { "\($0)=()" }.joined(separator: ", "),
            "Referrer-Policy": "no-referrer", "X-DNS-Prefetch-Control": "off", "X-Content-Type-Options": "nosniff"
        ]
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers) else {
            task.didFailWithError(URLError(.cannotParseResponse)); return
        }
        task.didReceive(response)
        task.didReceive(shell ? Data(Self.shellHTML.utf8) : frameHTML)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {} // No asynchronous tasks to cancel.

    // Semantic macOS colors (control accent like AppColors.systemAccent), rather
    // than a one-time RGB snapshot. WebKit re-resolves these and the accessibility
    // media queries in place when the system settings or enclosing window change.
    private static let theme = """
    :root {
      color-scheme:light dark;
      --exec-accent:-apple-system-control-accent;
      --exec-label:-apple-system-label;
      --exec-secondary-label:-apple-system-secondary-label;
      --exec-separator:-apple-system-separator;
      --exec-series-1:-apple-system-blue; --exec-series-2:-apple-system-orange;
      --exec-series-3:-apple-system-purple; --exec-series-4:-apple-system-green;
      font:13px -apple-system,system-ui,sans-serif; color:var(--exec-label); accent-color:var(--exec-accent);
    }
    *,*::before,*::after { box-sizing:border-box }
    body { margin:0; padding:8px }
    button,input,select,textarea { font:inherit }
    :focus-visible { outline:2px solid var(--exec-accent); outline-offset:2px }
    @media (prefers-contrast:more) { :root { --exec-secondary-label:var(--exec-label); --exec-separator:var(--exec-label) } }
    @media (prefers-reduced-motion:reduce) {
      *,*::before,*::after { animation-duration:0s !important; animation-iteration-count:1 !important;
        transition-duration:0s !important; scroll-behavior:auto !important }
    }
    """
}
