import AppKit
import SwiftUI

@MainActor struct VisualTranscriptTests {
    private let widget = VisualWidget(title: "Trend", summary: "Rising", html: "<button>Inspect</button>",
                                      css: "body{margin:0;padding:0}button{display:block;width:192px;height:72px}", javascript: "", preferredHeight: 220)

    func recycledSlotsAndStaleDismissalsKeepOneOwner() throws {
        _ = NSApplication.shared
        let state = TranscriptState(), id = UUID()
        weak var released: TranscriptVisual?
        try autoreleasepool {
            let visual = state.visual(for: id, widget: widget)
            released = visual
            let row = TranscriptVisualMount.Slot(), replacement = TranscriptVisualMount.Slot()
            let popup = TranscriptVisualMount.Slot(), nextPopup = TranscriptVisualMount.Slot()
            row.bind(visual)
            guard let surface = row.subviews.first as? VisualWidgetSurface else { throw CheckFailure(description: "Missing inline surface") }
            replacement.bind(visual)
            replacement.unbind() // A temporary replacement can also disappear first.
            try expect(surface.superview === row)
            state.showVisual(visual, size: CGSize(width: 192, height: 72))
            let first = state.preview!
            popup.bind(visual, preview: first)
            let remounted = state.visual(for: id, widget: widget)
            try expect(remounted === visual)
            replacement.bind(remounted)
            row.unbind() // Stale inline teardown after its replacement mounted.
            try expect(surface.superview === popup && replacement.subviews.isEmpty)
            state.closePreview(restoringFocus: false)
            try expect(surface.superview === replacement)

            state.showVisual(visual, size: CGSize(width: 192, height: 72))
            let second = state.preview!
            nextPopup.bind(visual, preview: second)
            popup.unbind() // Stale preview teardown after a second expansion.
            first.dismiss()
            try expect(surface.superview === nextPopup && state.preview === second)
            let image = ChatImagePreview(image: NSImage(size: .init(width: 8, height: 8)), label: "Image", data: Data(), filename: "image.png")
            state.showImage(image)
            try expect(state.preview === second && state.imagePreview == nil)
            state.closePreview(restoringFocus: false)
            state.showImage(image)
            state.showVisual(visual, size: CGSize(width: 192, height: 72))
            try expect(state.imagePreview?.filename == image.filename)
            state.closePreview(restoringFocus: false)
            nextPopup.unbind()
            replacement.unbind()
            try expect(surface.superview == nil)
            try expect(TranscriptState().visual(for: id, widget: widget) !== visual)
        }
        try expect(released == nil) // The long-lived transcript state isn't a surface cache.
    }

    private struct Host: View {
        let messages: [Message]
        let state: TranscriptState
        var body: some View {
            TranscriptView(messages: messages, state: state)
                .disabled(state.preview != nil)
                .overlay {
                    if let preview = state.preview { ChatMediaOverlay(preview: preview).id(preview.id) }
                }
        }
    }

    private final class FocusTarget: NSView { override var acceptsFirstResponder: Bool { true } }

    func mountedRowMovesThroughTheOverlayAndRestoresFocus() async throws {
        _ = NSApplication.shared
        let state = TranscriptState()
        let messages = (0..<40).map { index -> Message in
            let call = ToolCall(id: "visual-\(index)", name: "show_visual", arguments: #"{"html":"<button>Inspect</button>"}"#)
            var result = ToolResult(call: call, text: widget.summary)
            result.visual = widget
            result.outcome = "completed"
            return Message(role: .tool, text: result.text, toolResult: result)
        }
        let id = messages.last!.id
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 760, height: 580))
        let host = NSHostingView(rootView: Host(messages: messages, state: state))
        host.frame = root.bounds
        root.addSubview(host)
        let origin = FocusTarget(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
        root.addSubview(origin)
        let window = NSWindow(contentRect: root.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = root
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }

        func views<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
            if let found = view as? T { return [found] }
            return view.subviews.flatMap { views(type, in: $0) }
        }
        func wait(_ description: String, until ready: () -> Bool) async throws {
            for _ in 0..<150 {
                root.layoutSubtreeIfNeeded()
                if ready() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw CheckFailure(description: description)
        }
        func lastSlot() -> NSView? {
            guard let transcript = state.scrollView else { return nil }
            return views(TranscriptVisualMount.Slot.self, in: transcript).first { transcript.rowID(containing: $0) == id }
        }
        try await wait("Last inline widget did not mount at its preferred height") {
            guard let surface = lastSlot()?.subviews.first as? VisualWidgetSurface else { return false }
            return abs(surface.bounds.height - CGFloat(widget.preferredHeight)) <= 1
        }
        let transcript = state.scrollView!, surface = lastSlot()!.subviews[0]
        try expect(transcript.mountedRowCount < messages.count / 2)
        try expect(views(LinkedText.TextView.self, in: transcript).isEmpty) // No raw input/output sections.
        let center = surface.convert(NSPoint(x: surface.bounds.midX, y: surface.bounds.midY), to: root.superview)
        let hit = root.hitTest(center)
        try expect(hit === surface || hit?.isDescendant(of: surface) == true) // Not a covering preview button.
        try expect(window.makeFirstResponder(origin))
        let owner = state.visual(for: id, widget: widget)
        try await wait("Inline widget did not measure its real content") { owner.contentSize == CGSize(width: 192, height: 72) }
        guard let expected = owner.preferredExpandedSize else { throw CheckFailure(description: "Missing precalculated preview size") }
        try expect(expected == CGSize(width: 240, height: 90))
        // A final-frame-only assertion would miss a brief zero/full-window size on open.
        var openingSizes: [CGSize] = []
        surface.postsFrameChangedNotifications = true
        let token = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification,
            object: surface, queue: nil) { _ in MainActor.assumeIsolated { openingSizes.append(surface.frame.size) } }
        defer { NotificationCenter.default.removeObserver(token) }
        state.showVisual(owner, size: expected)
        let preview = state.preview!
        try await wait("Surface did not move to shared preview") {
            surface.window === window && !surface.isDescendant(of: transcript) && surface.bounds.size == expected
        }
        try await Task.sleep(for: .milliseconds(200)) // Includes the WebKit reflow notification.
        guard !openingSizes.isEmpty && openingSizes.allSatisfy({ $0 == expected }) else {
            throw CheckFailure(description: "Unexpected opening frames: \(openingSizes)")
        }
        // Force real row recycling, then remount the source under the open popup.
        transcript.withReaderScroll { transcript.contentView.scroll(to: .zero) }
        transcript.refresh()
        try await wait("Expanded source row did not recycle") { lastSlot() == nil }
        state.jumpToLatest()
        try await wait("Inline placeholder did not remount") { lastSlot() != nil }
        try expect(lastSlot()!.subviews.isEmpty && !surface.isDescendant(of: transcript))

        let control = FocusTarget(frame: origin.bounds)
        surface.addSubview(control)
        try expect(window.makeFirstResponder(control))
        let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false, keyCode: 53)!
        try expect(preview.handleWidgetEscape(escape))
        try await wait("Dismissal did not restore the surface and originating focus") {
            state.preview == nil && surface.superview === lastSlot() && window.firstResponder === origin
        }

        // The same layout clamps each axis, keeping the card chrome inside the window.
        state.showVisual(owner, size: CGSize(width: 4_096, height: 4_096))
        try await wait("Oversized preview was not bounded by the window") {
            !surface.isDescendant(of: transcript) && surface.bounds.width == root.bounds.width - 80 &&
                surface.bounds.height > 300 && surface.bounds.height <= root.bounds.height - 80
        }
        state.closePreview(restoringFocus: false)
    }
}
