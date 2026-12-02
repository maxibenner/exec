import AppKit
import SwiftUI
import WebKit

@MainActor struct VisualTranscriptTests {
    private let widget = VisualWidget(title: "Trend", summary: "Rising", html: "<button>Inspect</button>", css: """
        body {margin:0;padding:0} button {display:block;width:432px;height:72px}
        """, javascript: """
        addEventListener('message', e => document.querySelector('button').style.height = e.data ? e.data + 'px' : '');
        """, preferredHeight: 220)

    func recycledInlineSlotsKeepOneOwner() throws {
        _ = NSApplication.shared
        let state = TranscriptState(), id = UUID()
        weak var released: TranscriptVisual?
        try autoreleasepool {
            let visual = state.visual(for: id, widget: widget)
            released = visual
            let row = TranscriptVisualMount.Slot(), replacement = TranscriptVisualMount.Slot()
            row.bind(visual)
            guard let surface = row.subviews.first as? VisualWidgetSurface else { throw CheckFailure(description: "Missing inline surface") }
            replacement.bind(visual)
            try expect(surface.superview === replacement && row.subviews.isEmpty)
            replacement.unbind() // A temporary replacement can also disappear first.
            try expect(surface.superview === row)
            let remounted = state.visual(for: id, widget: widget)
            try expect(remounted === visual)
            replacement.bind(remounted)
            row.unbind() // Stale inline teardown after its replacement mounted.
            try expect(surface.superview === replacement)
            replacement.unbind()
            try expect(surface.superview == nil)
            try expect(TranscriptState().visual(for: id, widget: widget) !== visual)
        }
        try expect(released == nil) // The long-lived transcript state isn't a surface cache.
    }

    private func views<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        if let found = view as? T { return [found] }
        return view.subviews.flatMap { views(type, in: $0) }
    }

    private func wait(in host: NSView, _ description: String, until ready: () -> Bool) async throws {
        for _ in 0..<500 {
            host.layoutSubtreeIfNeeded()
            if ready() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw CheckFailure(description: description)
    }

    func remountedIllustrationStartsFitted() async throws {
        _ = NSApplication.shared
        let state = TranscriptState(), id = UUID()
        let widget = VisualWidget.document(name: "chart.html", source: "<!doctype html><div style='height:50vh'></div>",
                                           title: "Chart", summary: "Viewport chart", preferredHeight: 320)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 400, height: 400), styleMask: .borderless,
                              backing: .buffered, defer: false)
        let host = NSView(frame: window.contentView!.bounds)
        window.contentView = host
        defer { window.contentView = nil }
        weak var previous: TranscriptVisual?
        // Use the same state but dismantle the renderer completely, as on session switch.
        for initial in [320, 160, 160] {
            let visual = state.visual(for: id, widget: widget)
            try expect(previous == nil && visual.inlineHeight == CGFloat(initial))
            previous = visual
            let slot = TranscriptVisualMount.Slot(frame: CGRect(x: 0, y: 0, width: 400, height: initial))
            host.addSubview(slot)
            slot.bind(visual)
            visual.inlineHeightDidChange = { [weak slot, weak visual] in
                guard let visual else { return }
                slot?.setFrameSize(CGSize(width: 400, height: visual.inlineHeight))
            }
            try await wait(in: host, "Remount reapplied viewport-relative height to its own offer") {
                visual.inlineHeight == 160 && views(WKWebView.self, in: slot).first?.isHidden == false
            }
            slot.unbind()
            slot.removeFromSuperview()
        }
    }

    func rowTracksContinuousWidthChanges() async throws {
        _ = NSApplication.shared
        let state = TranscriptState()
        let chart = VisualWidget.document(name: "chart.html", source: """
            <!doctype html><div style="aspect-ratio:2;background:teal"></div><footer style="height:24px">Caption</footer>
            """, title: "Chart", summary: "Captioned chart", preferredHeight: 320)
        var result = ToolResult(call: .init(id: "show", name: "show_file", arguments: "{}"), text: chart.summary, outcome: "completed")
        result.visual = chart
        let view = TranscriptScrollView(state: state)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 400, height: 480), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.contentView = view
        window.orderFront(nil)
        defer { view.detach(); window.orderOut(nil); window.contentView = nil }
        view.update(messages: [.init(role: .tool, text: chart.summary, toolResult: result)], jumpRequest: 0)
        func fitted() -> Bool { state.layout.heights.first == ceil(state.layout.width / 2) + 24 }
        try await wait(in: view, "Initial chart didn't fit its caption") { fitted() }
        for widths in [Array(stride(from: 410, through: 700, by: 10)), Array(stride(from: 690, through: 400, by: -10))] {
            var heights: Set<CGFloat> = []
            for width in widths {
                window.setContentSize(.init(width: width, height: 480))
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(16))
                if let height = state.layout.heights.first { heights.insert(height) }
            }
            // Require intermediate fits, not just the final layout at mouse-up.
            guard heights.count >= 8 else { throw CheckFailure(description: "Only \(heights.count) distinct heights during resize") }
            try await wait(in: view, "Chart didn't settle at the final width") { fitted() }
        }
    }

    func publicationsMountAtContentHeightWithoutNativeActions() async throws {
        _ = NSApplication.shared
        NSApp.finishLaunching()
        let enhancedUI = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApp.accessibilityAttributeValue(enhancedUI)
        NSApp.accessibilitySetValue(true, forAttribute: enhancedUI)
        defer { NSApp.accessibilitySetValue(previous, forAttribute: enhancedUI) }

        func nativeButtonIDs(in element: AnyObject) -> [String] {
            // SwiftUI accessibility nodes implement the selectors without formally
            // conforming to NSAccessibilityProtocol. Guest controls aren't native actions.
            if element is VisualWidgetSurface { return [] }
            if element.accessibilityRole?() == .button { return [element.accessibilityIdentifier?() ?? "unidentified"] }
            return (element.accessibilityChildren?() ?? []).flatMap { nativeButtonIDs(in: $0 as AnyObject) }
        }
        // Neither guest contains a button. A sibling SwiftUI button is a positive control
        // so an empty accessibility tree cannot pass the no-native-actions check.
        let html = VisualWidget.document(name: "chart.html", source: "<!doctype html><div style='height:96px'>Chart</div>",
                                         title: "HTML chart", summary: "A chart", preferredHeight: 320)
        let svg = VisualWidget.svg(name: "chart.svg", source: #"<svg xmlns="http://www.w3.org/2000/svg" width="80" height="96"/>"#,
                                   title: "SVG chart", summary: "A chart", preferredHeight: 320)
        for widget in [html, svg] {
            let state = TranscriptState(), id = UUID()
            state.expanded[id] = false // A previously collapsed pending row keeps its stable ID.
            let call = ToolCall(id: "show", name: "show_file", arguments: "{}")
            var result = ToolResult(call: call, text: widget.summary)
            result.visual = widget
            result.outcome = "completed"
            let message = Message(id: id, role: .tool, text: result.text, toolResult: result)
            guard let output = message.transcriptToolOutput else { throw CheckFailure(description: "Missing publication") }
            let host = NSHostingView(rootView: VStack {
                ToolMessageView(output: output, state: state, message: message)
                Button("Fixture control") {}.accessibilityIdentifier("fixture-control")
            })
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 400), styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = host
            window.orderFront(nil)
            defer { window.orderOut(nil); window.contentView = nil }
            try await wait(in: host, "\(widget.title) did not mount at its measured inline height") {
                guard let surface = views(VisualWidgetSurface.self, in: host).first else { return false }
                return surface.measuredContentSize?.height == 96 && surface.bounds.height == 96
            }
            window.displayIfNeeded()
            try await wait(in: host, "Missing accessibility control for \(widget.title)") {
                nativeButtonIDs(in: host).contains("fixture-control")
            }
            let actions = nativeButtonIDs(in: host).filter { $0 != "fixture-control" }
            guard actions.isEmpty else {
                throw CheckFailure(description: "Unexpected native buttons on \(widget.title): \(actions)")
            }
        }
    }

    func inlineRowRemeasuresAndRecycles() async throws {
        _ = NSApplication.shared
        let state = TranscriptState()
        let call = ToolCall(id: "visual", name: "show_visual", arguments: #"{"html":"<button>Inspect</button>"}"#)
        var result = ToolResult(call: call, text: widget.summary)
        result.visual = widget
        result.outcome = "completed"
        let row = Message(role: .tool, text: result.text, toolResult: result)
        let messages = (0..<80).map { Message(role: .user, text: "Earlier message \($0)") } + [row]
        let host = NSHostingView(rootView: TranscriptView(messages: messages, state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 580), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }

        func lastSlot() -> NSView? {
            guard let transcript = state.scrollView else { return nil }
            return views(TranscriptVisualMount.Slot.self, in: transcript).first { transcript.rowID(containing: $0) == row.id }
        }
        func publicationHeight() -> CGFloat? {
            state.layout.ids.firstIndex(of: row.id).map { state.layout.heights[$0] }
        }
        try await wait(in: host, "Last inline publication did not fill its row at content height") {
            lastSlot()?.subviews.first?.bounds.height == 72 && publicationHeight() == 72
        }
        let transcript = state.scrollView!, surface = lastSlot()!.subviews[0]
        try expect(surface.accessibilityLabel() == widget.title)
        try expect(transcript.mountedRowCount < messages.count / 2)
        let rawSections = views(LinkedText.TextView.self, in: transcript).filter { transcript.rowID(containing: $0) == row.id }
        try expect(rawSections.isEmpty) // No raw input/output sections.
        let center = surface.convert(NSPoint(x: surface.bounds.midX, y: surface.bounds.midY), to: host.superview)
        let hit = host.hitTest(center)
        try expect(hit === surface || hit?.isDescendant(of: surface) == true) // Not a covering preview button.
        guard let web = views(WKWebView.self, in: surface).first else { throw CheckFailure(description: "Missing inline WebKit") }
        func setHeight(_ height: Int) async throws {
            _ = try await web.evaluateJavaScript("frames[0].postMessage(\(height), '*'); true", in: nil, contentWorld: .page)
        }
        // Observe native document geometry, not just the representable's frame.
        transcript.refresh()
        let shortRow = publicationHeight()!
        // A document taller than 4096 must remain reachable by scrolling the transcript.
        try await setHeight(6000)
        try await wait(in: host, "Growing inline HTML did not remeasure and pin the transcript") {
            surface.bounds.height == 6000 && publicationHeight() == shortRow + (6000 - 72) &&
                abs(transcript.contentView.bounds.maxY - transcript.documentView!.bounds.maxY) <= 1
        }
        try await setHeight(0)
        try await wait(in: host, "Shrinking inline HTML left stale row geometry") {
            surface.bounds.height == 72 && publicationHeight() == shortRow
        }
        transcript.withReaderScroll { transcript.contentView.scroll(to: .zero) }
        transcript.refresh()
        try await wait(in: host, "Offscreen visual row did not recycle") { lastSlot() == nil }
        state.jumpToLatest()
        try await wait(in: host, "Recycled row did not remount its measured inline surface") {
            guard let mounted = lastSlot()?.subviews.first as? VisualWidgetSurface else { return false }
            return mounted.measuredContentSize?.height == 72 && mounted.bounds.height == 72
        }
    }
}
