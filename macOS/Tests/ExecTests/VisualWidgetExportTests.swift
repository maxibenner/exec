import AppKit
import UniformTypeIdentifiers
import WebKit

@MainActor struct VisualWidgetExportTests {
    func portableFileRunsOriginalWidgetInOpaqueFrame() async throws {
        _ = NSApplication.shared
        let widget = VisualWidget(title: #"../private\Chart: A.js"#, summary: "\"></iframe><p>Not shell content</p>",
            html: "<button>0</button>", css: "button { padding:17px } /* </style> */",
            javascript: """
                const button = document.querySelector('button');
                button.onclick = () => { button.textContent = '1 · </script>'; };
                button.dataset.origin = self.origin;
                button.dataset.peer = typeof self.RTCPeerConnection;
                document.addEventListener('securitypolicyviolation', event => { button.dataset.blocked = event.effectiveDirective; });
                fetch('data:text/plain,local').catch(() => {});
                """, preferredHeight: 180)
        try await checkPortable(widget, expectedFilename: "Chart_ A.html")
    }

    func portableFileRunsPublishedDocumentInOpaqueFrame() async throws {
        let source = """
            <!doctype html><html><head><style>button { padding:17px }</style><script>
              const originAtParse = self.origin, peerAtParse = typeof RTCPeerConnection;
              document.addEventListener('DOMContentLoaded', () => {
                const button = document.querySelector('button'); button.textContent = '0';
                button.dataset.origin = originAtParse; button.dataset.peer = peerAtParse;
                button.onclick = () => { button.textContent = '1 · </' + 'script>'; };
                document.addEventListener('securitypolicyviolation', event => { button.dataset.blocked = event.effectiveDirective; });
                fetch('data:text/plain,local').catch(() => {});
              });
            </script></head><body><button></button></body></html>
            """
        let widget = VisualWidget.document(name: "draft.v2.html", source: source, title: "A different title",
                                           summary: "\"></iframe><p>Not shell content</p>", preferredHeight: 180)
        try await checkPortable(widget, expectedFilename: "draft.v2.html")
    }

    private func checkPortable(_ widget: VisualWidget, expectedFilename: String) async throws {
        _ = NSApplication.shared
        let file = ChatMediaDownloadFile(widget: widget)
        try expect(file.type == .html && file.filename == expectedFilename)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("html")
        defer { try? FileManager.default.removeItem(at: url) }
        try file.write(to: url)
        let source = try String(contentsOf: url, encoding: .utf8)
        try expect(!source.contains("exec-widget://") && !source.contains(widget.summary))
        if let document = widget.authoredDocument {
            try expect(source.contains(Data(document.source.utf8).base64EncodedString()))
        }

        // Ordinary file load: no Exec scheme handler, Lockdown, native bridge or
        // navigation/content rule overrides. Observe only in a test-isolated world.
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 320, height: 200), configuration: config)
        let world = WKContentWorld.world(name: "VisualExportTest")
        let probe = FrameProbe()
        let controller = config.userContentController
        controller.add(probe, contentWorld: world, name: "frame")
        controller.addUserScript(WKUserScript(source: "if (self !== top) webkit.messageHandlers.frame.postMessage(0)",
                                             injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: world))
        defer { controller.removeScriptMessageHandler(forName: "frame", contentWorld: world) }
        view.loadFileURL(url, allowingReadAccessTo: url)
        for _ in 0..<200 where probe.frame == nil { try await Task.sleep(for: .milliseconds(20)) }
        guard let frame = probe.frame else { throw CheckFailure(description: "Portable iframe did not load") }
        let shell = try await view.evaluateJavaScript("document.querySelectorAll('iframe').length === 1 && document.scripts.length === 0 && document.querySelector('iframe').sandbox.value === 'allow-scripts'")
        try expect(shell as? Bool == true)
        let result = try await view.evaluateJavaScript("""
            (() => {
              const b = document.querySelector('button');
              if (!b || b.textContent !== '0' || b.dataset.origin !== 'null' || b.dataset.peer !== 'undefined' ||
                  getComputedStyle(b).paddingTop !== '17px') return false;
              b.click(); return b.textContent === '1 · </script>';
            })()
            """, in: frame, contentWorld: world)
        try expect(result as? Bool == true)
        let blocked = try await view.evaluateJavaScript("document.querySelector('button').dataset.blocked", in: frame, contentWorld: world)
        try expect(blocked as? String == "connect-src")
        try expect(VisualWidgetDocument.portableHTML(widget: widget) == Data(source.utf8))
    }

    private final class FrameProbe: NSObject, WKScriptMessageHandler {
        var frame: WKFrameInfo?
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            if !message.frameInfo.isMainFrame { frame = message.frameInfo }
        }
    }
}
