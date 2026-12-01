import AppKit
import Network
import WebKit

@MainActor struct VisualWidgetSurfaceTests {
    func interactiveStateSurvivesAppearanceAndReparenting() async throws {
        let widget = VisualWidget(title: "Counter", summary: "A local counter.",
            html: "<button>Increment</button><output>0</output>",
            css: "output { color:var(--exec-label) }",
            javascript: """
                let count = 0;
                document.querySelector('button').onclick = () => {
                  document.querySelector('output').textContent = `${++count} · </script>`;
                };
                """, preferredHeight: 180)
        let fixture = try await WidgetFixture(widget)
        let click = "document.querySelector('button').click(); document.querySelector('output').textContent"
        let first = try await fixture.string(click)
        try expect(first == "1 · </script>")
        let label = "getComputedStyle(document.querySelector('output')).color"
        let light = try await fixture.string(label)
        let colors = try await fixture.bool("""
            ['accent','label','secondary-label','separator','series-1','series-2','series-3','series-4']
              .every(name => CSS.supports('color', getComputedStyle(document.documentElement).getPropertyValue('--exec-' + name).trim()))
            """)
        try expect(colors)
        try expect(fixture.surface.accessibilityLabel() == widget.title)
        try expect(fixture.surface.accessibilityHelp() == widget.summary)

        let slot = NSView(frame: fixture.surface.frame)
        fixture.window.contentView = slot
        slot.addSubview(fixture.surface)
        fixture.window.appearance = NSAppearance(named: .darkAqua)
        try await fixture.waitFor("matchMedia('(prefers-color-scheme:dark)').matches")
        let dark = try await fixture.string(label)
        let second = try await fixture.string(click)
        try expect(light != dark && second == "2 · </script>")
    }

    func opaqueFrameDeniesConnectionsAndSubresources() async throws {
        // The only IP address used is a fresh test-owned listener on IPv4 loopback.
        // CSP violation events distinguish a policy denial from an unreachable URL.
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        var accepted = false
        listener.newConnectionHandler = { connection in
            MainActor.assumeIsolated { accepted = true }
            connection.cancel()
        }
        listener.start(queue: .main)
        defer { listener.cancel() }
        for _ in 0..<200 where listener.port == nil { try await Task.sleep(for: .milliseconds(10)) }
        guard let port = listener.port else { throw CheckFailure(description: "Loopback fixture did not bind") }
        let widget = VisualWidget(title: "Offline", summary: "No resources needed.", html: "<output>Local only</output>", css: "",
            javascript: """
                const target = 'http://127.0.0.1:\(port.rawValue)/fixture';
                document.addEventListener('securitypolicyviolation', e => {
                  if (e.effectiveDirective === 'connect-src') document.body.dataset.connect = 'blocked';
                  if (e.effectiveDirective === 'img-src') document.body.dataset.image = 'blocked';
                });
                fetch(target, {mode:'no-cors',credentials:'omit'}).catch(() => document.body.dataset.fetch = 'rejected');
                const image = new Image(); image.src = target; document.body.append(image);
                const hint = document.createElement('link'); hint.rel = 'preconnect'; hint.href = target; document.head.append(hint);
                document.body.dataset.isolated = String(self !== top && self.origin === 'null' && !('RTCPeerConnection' in self));
                """, preferredHeight: 180)
        let fixture = try await WidgetFixture(widget)
        try await fixture.waitFor("document.body.dataset.connect === 'blocked' && document.body.dataset.image === 'blocked' && document.body.dataset.fetch === 'rejected'")
        let opaque = try await fixture.bool("document.body.dataset.isolated === 'true'")
        // A speculative connection has no DOM completion event.
        try await Task.sleep(for: .milliseconds(250))
        try expect(opaque && !accepted)
        try expect(!fixture.webView.configuration.websiteDataStore.isPersistent)
    }

    func failedWidgetsRetainPlainTextSummary() async throws {
        let widget = VisualWidget(title: "Example", summary: "Change < 2% & stable.", html: "<p>Rendering</p>", css: "",
                                  javascript: "throw new Error('test fixture')", preferredHeight: 180)
        let fixture = try await WidgetFixture(widget)
        let fallback = try await fixture.string("document.body.innerText.trim()")
        try expect(fallback == widget.summary)
        // Exercise the terminal failure callback without killing a WebKit process.
        fixture.surface.webViewWebContentProcessDidTerminate(fixture.webView)
        try expect(fixture.webView.superview == nil)
        try expect(fixture.surface.subviews.contains { ($0 as? NSTextField)?.stringValue == widget.summary && !$0.isHidden })
    }
}

/// Test-only frame observation in an isolated content world. No page-world message
/// handler, reply, production test hook, user events, screen capture, or visible window.
@MainActor private final class WidgetFixture {
    private final class FrameProbe: NSObject, WKScriptMessageHandler {
        var frame: WKFrameInfo?
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            if !message.frameInfo.isMainFrame { frame = message.frameInfo }
        }
    }

    let window: NSWindow
    let surface: VisualWidgetSurface
    let webView: WKWebView
    private let frame: WKFrameInfo
    private let world = WKContentWorld.world(name: "VisualWidgetTest")

    init(_ widget: VisualWidget) async throws {
        _ = NSApplication.shared
        let bounds = NSRect(x: 0, y: 0, width: 360, height: 200)
        window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        surface = VisualWidgetSurface(widget: widget)
        surface.frame = bounds
        window.contentView = surface
        guard let view = surface.subviews.compactMap({ $0 as? WKWebView }).first else {
            throw CheckFailure(description: "No widget web view")
        }
        webView = view
        let probe = FrameProbe()
        let controller = view.configuration.userContentController
        let testWorld = world
        controller.add(probe, contentWorld: testWorld, name: "frame")
        controller.addUserScript(WKUserScript(source: "if (self !== top) webkit.messageHandlers.frame.postMessage(0)",
                                             injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: testWorld))
        defer { controller.removeScriptMessageHandler(forName: "frame", contentWorld: testWorld) }
        for _ in 0..<500 {
            if let loaded = probe.frame, !view.isLoading, !view.isHidden { frame = loaded; return }
            if view.superview == nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw CheckFailure(description: "Isolated widget frame did not finish loading")
    }

    func string(_ expression: String) async throws -> String {
        try await webView.evaluateJavaScript(expression, in: frame, contentWorld: world) as? String ?? ""
    }
    func bool(_ expression: String) async throws -> Bool {
        try await webView.evaluateJavaScript(expression, in: frame, contentWorld: world) as? Bool == true
    }
    func waitFor(_ condition: String) async throws {
        for _ in 0..<100 {
            if try await bool(condition) { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw CheckFailure(description: "Widget did not satisfy: \(condition)")
    }
}
