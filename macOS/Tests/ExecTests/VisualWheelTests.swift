import AppKit
import SwiftUI
import WebKit

@MainActor struct VisualWheelTests {
    func routesInlineEvents() async throws {
        let source = """
            <!doctype html><style>button { display:block; width:100%; height:40000px }</style>
            <button onclick="if (event.isTrusted) parent.postMessage('clicked', '*')">Inspect</button>
            <script>
              addEventListener('scroll', () => parent.postMessage(scrollY, '*'));
              addEventListener('message', e => { if (e.source === parent && e.data === 'probe-scroll') scrollTo(0, 64) });
            </script>
            """
        let widget = VisualWidget.document(name: "wheel.html", source: source, title: "Wheel", summary: "Tall HTML", preferredHeight: 300)
        var result = ToolResult(call: ToolCall(id: "wheel", name: "show_file", arguments: "{}"), text: widget.summary)
        result.visual = widget
        result.outcome = "completed"
        let message = Message(role: .tool, text: result.text, toolResult: result)
        let state = TranscriptState()
        let host = NSHostingView(rootView: TranscriptView(messages: [message], state: state))
        // A borderless fixture accepts the click without a separate desktop activation click.
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 640, height: 480), styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }

        func wait(_ message: String, until ready: () async throws -> Bool) async throws {
            for _ in 0..<250 {
                host.layoutSubtreeIfNeeded()
                if try await ready() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw CheckFailure(description: message)
        }
        func surface(in view: NSView) -> VisualWidgetSurface? {
            (view as? VisualWidgetSurface) ?? view.subviews.lazy.compactMap { surface(in: $0) }.first
        }
        try await wait("Capped show_file row did not load") {
            guard let inline = surface(in: host) else { return false }
            return inline.measuredContentSize?.height == 32_768 && inline.bounds.height == 32_768
        }
        guard let transcript = state.scrollView, let inline = surface(in: transcript),
              let web = inline.subviews.compactMap({ $0 as? WKWebView }).first else { throw CheckFailure(description: "Missing inline WebKit") }
        // Start pinned at the bottom, with both scrollers able to move upwards.
        try await wait("Capped row did not pin the transcript") {
            state.followsLatest && transcript.contentView.bounds.minY > 0 &&
                abs(transcript.contentView.bounds.maxY - transcript.documentView!.bounds.maxY) <= 1
        }
        _ = try await web.evaluateJavaScript("""
            window.clicked = false; window.guestY = 0;
            addEventListener('message', e => {
              if (e.source !== frames[0]) return;
              if (e.data === 'clicked') clicked = true;
              if (typeof e.data === 'number') guestY = e.data;
            }); frames[0].postMessage('probe-scroll', '*'); true
            """, in: nil, contentWorld: .page)
        func guestY() async throws -> Int {
            guard let y = try await web.evaluateJavaScript("guestY", in: nil, contentWorld: .page) as? Int else {
                throw CheckFailure(description: "Missing guest scroll position")
            }
            return y
        }
        func target() throws -> NSPoint {
            let visible = web.visibleRect
            let point = web.convert(NSPoint(x: visible.midX, y: visible.midY), to: nil)
            guard !visible.isEmpty, host.bounds.contains(host.convert(point, from: nil)) else {
                throw CheckFailure(description: "WebKit control is outside the visible test window at \(point)")
            }
            return point
        }
        func mouse(_ type: NSEvent.EventType, at point: NSPoint) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: -1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)!
        }
        func wheel(at point: NSPoint) throws {
            // A bare CG scroll event has no window number. Retype a window-relative event
            // so AppKit dispatches to the test point, regardless of the desktop pointer.
            let cg = mouse(.mouseMoved, at: point).cgEvent!
            cg.type = .scrollWheel
            let delta = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 64, wheel2: 0, wheel3: 0)!
            for field in [CGEventField.scrollWheelEventIsContinuous, .scrollWheelEventDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventPointDeltaAxis1] {
                cg.setIntegerValueField(field, value: delta.getIntegerValueField(field))
            }
            let event = NSEvent(cgEvent: cg)!
            try expect(event.window === window && event.locationInWindow == point && event.scrollingDeltaY == 64)
            NSApp.postEvent(event, atStart: false)
        }

        // Prove the scroll probe works and the guest is not at an edge before posting the native wheel.
        try await wait("Capped inline guest did not report its own scroll") { try await guestY() == 64 }

        let point = try target()
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] { NSApp.postEvent(mouse(type, at: point), atStart: false) }
        try await wait("Inline native click did not reach the guest button") {
            try await web.evaluateJavaScript("clicked", in: nil, contentWorld: .page) as? Bool == true
        }
        // Calibrate against the transcript gutter. Some AppKit versions deliver a
        // locally posted wheel to NSScrollView without synthesizing pixel travel.
        // Upward reader intent must still reach the transcript on every host.
        let bottom = transcript.contentView.bounds.minY
        let gutter = transcript.convert(NSPoint(x: 2, y: transcript.bounds.midY), to: nil)
        try wheel(at: gutter)
        try await wait("Gutter wheel did not release bottom-follow") { !state.followsLatest }
        let gutterMoved = transcript.contentView.bounds.minY < bottom
        state.jumpToLatest()
        try await wait("Transcript did not return to its starting position") {
            state.followsLatest && abs(transcript.contentView.bounds.minY - bottom) <= 1
        }
        let guestStart = try await guestY()
        try wheel(at: target())
        try await wait("Inline wheel did not reach the transcript") {
            !state.followsLatest && (!gutterMoved || transcript.contentView.bounds.minY < bottom)
        }
        let inner = try await guestY()
        try expect(inner == guestStart)
    }
}
