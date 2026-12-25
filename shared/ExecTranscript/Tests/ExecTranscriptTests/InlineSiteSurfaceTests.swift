#if os(macOS)
import WebKit
import XCTest
@testable import ExecTranscript

final class InlineSiteSurfaceTests: XCTestCase {
    @MainActor func testNewWindowLinks() async throws {
        _ = NSApplication.shared
        let surface = InlineSiteSurface()
        var opened: [URL] = []
        surface.openExternal = { opened.append($0) }
        let web = surface.makeWebView()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = web
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        web.loadHTMLString("""
            <!doctype html><style>body{margin:0} a{display:block;height:40px}</style>
            <a href="https://example.invalid/link" target="_blank">Link</a>
            <a onclick="window.open('http://example.invalid/script')">Button</a>
            <a href="https://user:pass@example.invalid/" target="_blank">Credentials</a>
            <a href="#here">Inline</a>
            <script>
              window.open('https://example.invalid/automatic');
              document.querySelector('a').click();
              document.title = 'Ready';
            </script>
            """, baseURL: URL(string: "https://example.invalid/"))
        func waitUntil(_ condition: () -> Bool) async throws {
            for _ in 0..<200 {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail("Timed out waiting for WebKit")
        }
        try await waitUntil { web.title == "Ready" && !web.isLoading }
        for row in 0..<4 {
            let point = web.convert(CGPoint(x: 20, y: row * 40 + 20), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)))
            }
            if row < 2 { try await waitUntil { opened.count > row } }
        }
        try await waitUntil { web.url?.fragment == "here" }
        XCTAssertEqual(opened.map(\.absoluteString), ["https://example.invalid/link", "http://example.invalid/script"])
    }
}
#endif
