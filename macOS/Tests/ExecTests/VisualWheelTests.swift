import AppKit
import SwiftUI
import WebKit

@MainActor struct VisualWheelTests {
    func routesInlineEvents(verifiedLive: Bool = false) async throws {
        let source = """
            <!doctype html><style>button { display:block; width:100%; height:\(verifiedLive ? 96 : 40_000)px }</style>
            <button onclick="if (event.isTrusted) parent.postMessage('clicked', '*')">Inspect</button>
            <script>
              addEventListener('exec-source', ({detail}) => {
                if (detail.name === 'legend' && detail.value === 'Map legend') document.querySelector('button').style.height = '40000px';
              });
              addEventListener('scroll', () => parent.postMessage(scrollY, '*'));
              addEventListener('message', e => { if (e.source === parent && e.data === 'probe-scroll') scrollTo(0, 64) });
            </script>
            """
        let fixture: SidebarCreationFixture? = verifiedLive ? try await SidebarCreationFixture() : nil
        defer { fixture?.close() }
        let state: TranscriptState, message: Message
        if let fixture {
            state = fixture.windows.presentation(for: fixture.library.current)
            message = LiveIllustrationTests.publication(source: source, sources: [
                .init(name: "legend", kind: .text, source: "legend.txt", refresh: false)
            ]).1
            let id = try fixture.roots[0].decoded(AgentSnapshot.self).id
            try await fixture.transport.responses.reply(AgentAPI.path(id, "/illustration-source"), .object(["value": .string("Map legend")]))
        } else {
            state = TranscriptState()
            let widget = VisualWidget.document(name: "wheel.html", source: source, title: "Wheel", summary: "Tall HTML", preferredHeight: 300)
            var result = ToolResult(call: ToolCall(id: "wheel", name: "show_file", arguments: "{}"), text: widget.summary)
            result.visual = widget
            result.outcome = "completed"
            message = Message(role: .tool, text: result.text, toolResult: result)
        }
        let reads = verifiedLive ? try LiveIllustrationTests.SourceProbe(holding: "legend", state: state) : nil
        defer { reads?.close() }
        let host = NSHostingView(rootView: TranscriptView(messages: [message], state: state))
        // A live guest needs a real key session window. Keep the borderless offline click control.
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 640, height: 480), styleMask: verifiedLive ? [.titled] : .borderless,
                              backing: .buffered, defer: false)
        window.tabbingMode = .disallowed
        fixture?.windows.mainWindow = window
        window.contentView = host
        if verifiedLive {
            window.center()
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        } else { window.orderFront(nil) }
        defer { window.orderOut(nil); window.contentView = nil }

        func wait(_ message: String, until ready: () async throws -> Bool) async throws {
            for _ in 0..<250 {
                host.layoutSubtreeIfNeeded()
                if try await ready() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw CheckFailure(description: "\(message) (app active: \(NSApp.isActive), window key: \(window.isKeyWindow))")
        }
        func surface(in view: NSView) -> VisualWidgetSurface? {
            (view as? VisualWidgetSurface) ?? view.subviews.lazy.compactMap { surface(in: $0) }.first
        }
        func fittedGuest(at height: CGFloat) -> WKWebView? {
            guard let transcript = state.scrollView, let inline = surface(in: transcript),
                  let web = inline.subviews.compactMap({ $0 as? WKWebView }).first, !web.isHiddenOrHasHiddenAncestor, !web.isLoading,
                  inline.measuredContentSize?.height == height, inline.bounds.height == height else { return nil }
            return web
        }
        var originalGuest: WKWebView?
        if let reads {
            // Deliver the synthetic data only after the short chart is on screen. Fitting it
            // to the cap must keep that document, not load another copy at the cached height.
            try await wait("Short map did not display before source delivery") {
                originalGuest = fittedGuest(at: 96)
                return reads.waiting && originalGuest != nil
            }
            reads.finish()
        }
        try await wait("Capped show_file row did not display its fitted guest") { fittedGuest(at: 32_768) != nil }
        guard let transcript = state.scrollView, let web = fittedGuest(at: 32_768) else { throw CheckFailure(description: "Missing fitted inline WebKit") }
        if let originalGuest { try expect(web === originalGuest) }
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
