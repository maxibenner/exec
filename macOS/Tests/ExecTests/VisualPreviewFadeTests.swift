import AppKit
import WebKit

@MainActor struct VisualPreviewFadeTests {
    func reparentRevealsOnlyTheCurrentHTML() async throws {
        _ = NSApplication.shared
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 420))
        let window = NSWindow(contentRect: root.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        let row = TranscriptVisualMount.Slot(frame: NSRect(x: 0, y: 0, width: 160, height: 80))
        let panel = NSView(frame: NSRect(x: 0, y: 100, width: 540, height: 310))
        let slot = TranscriptVisualMount.Slot(frame: NSRect(x: 0, y: 50, width: 540, height: 260))
        let cancel = NSButton(title: "Cancel", target: nil, action: nil)
        cancel.frame.origin = NSPoint(x: 20, y: 5)
        cancel.sizeToFit()
        panel.addSubview(slot)
        panel.addSubview(cancel)
        root.addSubview(row)
        root.addSubview(panel)
        window.contentView = root
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }

        let widget = VisualWidget(title: "Test", summary: "Summary", html: "<input>", css: "", javascript: "", preferredHeight: 180)
        let visual = TranscriptVisual(widget: widget), state = TranscriptState()
        row.bind(visual)
        guard let surface = row.subviews.first as? VisualWidgetSurface,
              let web = surface.subviews.compactMap({ $0 as? WKWebView }).first else { throw CheckFailure(description: "Missing renderer") }
        func expand() {
            state.showVisual(visual, size: slot.bounds.size)
            slot.bind(visual, preview: state.preview, size: slot.bounds.size)
        }
        func dismiss() { state.closePreview(restoringFocus: false) }
        func wait(_ message: String, until ready: () -> Bool) async throws {
            for _ in 0..<500 {
                if ready() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw CheckFailure(description: message)
        }
        func shell(_ source: String) async throws -> Any? {
            try await web.evaluateJavaScript(source, in: nil, contentWorld: .defaultClient)
        }
        try await wait("Synthetic document did not load") { !web.isHidden && !web.isLoading }
        // Observe actual host-world frames, not a guest message or a pixel capture.
        _ = try await shell("""
            window.widths = []; window.tick = requestAnimationFrame.bind(window);
            window.requestAnimationFrame = callback => tick(time => { widths.push(innerWidth); callback(time) }); true
            """)
        expand()
        try expect(web.alphaValue == 0 && !web.isHidden && surface.frame == slot.bounds)
        try expect(panel.alphaValue == 1 && surface.hitTest(NSPoint(x: 10, y: 10)) == nil)
        let buttonCenter = cancel.convert(NSPoint(x: cancel.bounds.midX, y: cancel.bounds.midY), to: root.superview)
        try expect(root.hitTest(buttonCenter) === cancel)
        try await wait("Expanded HTML stayed transparent") { web.alphaValue == 1 }
        let fade = web.layer?.animation(forKey: "widgetPreviewFade") as? CABasicAnimation
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            try expect(fade == nil)
        } else {
            try expect(fade?.keyPath == "opacity" && fade?.fromValue as? NSNumber == 0 && fade?.toValue as? NSNumber == 1)
        }
        dismiss() // Dismiss even if the presentation fade is still running.
        try expect(web.alphaValue == 1 && web.layer?.animation(forKey: "widgetPreviewFade") == nil)
        let widths = try await shell("widths") as? [Int]
        guard widths?.suffix(2) == [540, 540] else {
            throw CheckFailure(description: "Expected two target-size shell frames; got \(String(describing: widths))")
        }

        // Hold the old owner's second frame, then deliver it after a close and reopen.
        // Withhold the new owner's frames altogether to exercise the bounded escape.
        _ = try await shell("""
            window.resumeFrame = null; window.n = 0;
            window.requestAnimationFrame = cb => ++n === 1 ? tick(cb) : (resumeFrame = cb, 0); true
            """)
        expand()
        for _ in 0..<50 {
            if try await shell("resumeFrame !== null") as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let held = try await shell("window.requestAnimationFrame = () => 0; resumeFrame !== null") as? Bool
        try expect(held == true && web.alphaValue == 0)
        dismiss()
        try expect(web.alphaValue == 1 && surface.superview === row)
        expand()
        _ = try await shell("resumeFrame(0); true")
        try await Task.sleep(for: .milliseconds(40))
        try expect(web.alphaValue == 0 && surface.superview === slot)
        try await wait("Suspended renderer was never revealed") { web.alphaValue == 1 }

        dismiss()
        expand()
        surface.webViewWebContentProcessDidTerminate(web)
        try expect(web.superview == nil && surface.subviews.contains { $0 is NSTextField && !$0.isHidden })
        dismiss()
        // A dismissed, as-yet unmeasured slot must not later steal the inline surface.
        let delayed = TranscriptVisualMount.Slot()
        state.showVisual(visual, size: slot.bounds.size)
        delayed.bind(visual, preview: state.preview, size: slot.bounds.size)
        dismiss()
        delayed.setFrameSize(slot.bounds.size)
        delayed.layoutSubtreeIfNeeded()
        try expect(delayed.subviews.isEmpty && surface.superview === row && surface.alphaValue == 1)
    }
}
