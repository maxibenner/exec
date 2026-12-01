import AppKit
import Security
import WebKit

private struct Unavailable: Error {}

@MainActor private final class FrameProbe: NSObject, WKScriptMessageHandler {
    var frame: WKFrameInfo?
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        if !message.frameInfo.isMainFrame, message.frameInfo.request.url == VisualWidgetDocument.frame {
            frame = message.frameInfo
        }
    }
}

@main private enum Inspect {
    // name NUL source, UTF-8. No paths, JSON expansion, argv or environment payloads.
    private static let maxInput = 255 + 1 + 24 * 1024
    private static func input() throws -> (String, String) {
        var data = Data()
        while let chunk = try FileHandle.standardInput.read(upToCount: min(8192, maxInput + 1 - data.count)), !chunk.isEmpty {
            data.append(chunk)
            guard data.count <= maxInput else { throw Unavailable() }
        }
        guard let nul = data.firstIndex(of: 0), (1...255).contains(nul),
              data.count - nul - 1 <= 24 * 1024,
              let name = String(data: data[..<nul], encoding: .utf8),
              let source = String(data: data[(nul + 1)...], encoding: .utf8) else { throw Unavailable() }
        return (name, source)
    }

    // No bridge in the page world, no arbitrary JS, URLs, exception strings or resource contents.
    @MainActor private static let observe = """
        if (self !== top && parent === top && location.href === '\(VisualWidgetDocument.frame.absoluteString)') {
          let errors = 0, csp = 0;
          addEventListener('error', e => { if (e.isTrusted && e instanceof ErrorEvent) ++errors }, true);
          addEventListener('unhandledrejection', e => { if (e.isTrusted) ++errors }, true);
          addEventListener('securitypolicyviolation', e => { if (e.isTrusted) ++csp }, true);
          globalThis.inspectFacts = () => {
            const text = document.body?.innerText ?? '';
            const root = document.scrollingElement ?? document.documentElement;
            return {status:'sampled', text:text.slice(0, 1024).replace(/[\\uD800-\\uDBFF]$/, ''), textTruncated:text.length > 1024,
                    viewportWidth:innerWidth, viewportHeight:innerHeight,
                    scrollWidth:root.scrollWidth, scrollHeight:root.scrollHeight,
                    scriptErrorEvents:errors, cspViolationEvents:csp};
          };
          webkit.messageHandlers.ready.postMessage(0);
        }
        """

    @MainActor private static func render(name: String, source: String) async throws -> Data {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let bounds = NSRect(x: 0, y: 0, width: 640, height: 360)
        // Never order front, activate, capture, or load a file URL.
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        let widget = VisualWidget.document(name: name, source: source, title: name,
                                           summary: "HTML preview fallback", preferredHeight: 360)
        window.appearance = NSAppearance(named: .aqua)
        let surface = VisualWidgetSurface(widget: widget)
        surface.frame = bounds
        window.contentView = surface
        defer { window.contentView = nil }
        guard let view = surface.subviews.compactMap({ $0 as? WKWebView }).first else { throw Unavailable() }
        let world = WKContentWorld.world(name: "ExecHTMLInspection")
        let controller = view.configuration.userContentController
        let probe = FrameProbe()
        controller.add(probe, contentWorld: world, name: "ready")
        controller.addUserScript(WKUserScript(source: observe, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: false, in: world))
        defer { controller.removeScriptMessageHandler(forName: "ready", contentWorld: world) }
        for _ in 0..<400 {
            if view.superview == nil {
                guard probe.frame != nil else { throw Unavailable() }
                return Data(#"{"status":"nativeFallback"}"#.utf8)
            }
            if let frame = probe.frame, !view.isLoading, !view.isHidden {
                // Sample after load, not a claim that animations/async JS have finished.
                try await Task.sleep(for: .milliseconds(150))
                let facts = try await view.evaluateJavaScript("globalThis.inspectFacts()", in: frame, contentWorld: world)
                guard let facts = facts as? [String: Any] else { throw Unavailable() }
                return try JSONSerialization.data(withJSONObject: facts)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Unavailable()
    }

    // A connected UDP socket only selects a peer; no packet is sent without a
    // write. Require EPERM on numeric IPv4 and IPv6 loopback before reading any
    // draft. Fail closed if a host ignores the signed (remote ip) denial rule.
    private static func ipDenied(_ loopback: String) -> Bool {
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV
        hints.ai_socktype = SOCK_DGRAM
        var info: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(loopback, "9", &hints, &info) == 0, let info else { return false }
        defer { freeaddrinfo(info) }
        let address = info.pointee
        let fd = socket(address.ai_family, SOCK_DGRAM, 0)
        guard fd >= 0 else { return errno == EPERM }
        defer { close(fd) }
        return connect(fd, address.ai_addr, address.ai_addrlen) == -1 && errno == EPERM
    }

    @MainActor static func main() async {
        // A killed agent cannot run its Tokio cleanup. Bound this one-shot
        // helper's lifetime even if it is blocked in stdin or a framework call.
        signal(SIGALRM, SIG_DFL)
        alarm(15)
        do {
            guard CommandLine.arguments.count == 1, let task = SecTaskCreateFromSelf(nil),
                  SecTaskCopyValueForEntitlement(task, "com.apple.security.app-sandbox" as CFString, nil) as? Bool == true,
                  ipDenied("127.0.0.1"), ipDenied("::1")
            else { throw Unavailable() }
            let (name, source) = try input()
            let output = try await render(name: name, source: source)
            guard output.count <= 8192 else { throw Unavailable() }
            try FileHandle.standardOutput.write(contentsOf: output)
        } catch { exit(1) } // No guest data or framework diagnostics in tool errors.
    }
}
