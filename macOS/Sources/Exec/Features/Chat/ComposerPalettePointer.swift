import AppKit
import SwiftUI

struct ComposerPaletteArrow: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            // Let SwiftUI resolve the cursor on the hit-tested row, not the background monitor.
            content.pointerStyle(.default)
        } else {
            content
        }
    }
}

/// Track real pointer motion, not row changes caused by keyboard scrolling.
/// Clicks pass through to their original targets, including outside the palette.
struct ComposerPalettePointer: NSViewRepresentable {
    let rows: [String: CGRect]
    let hover: (String) -> Void
    let dismiss: () -> Void

    func makeNSView(context: Context) -> TrackingView { TrackingView() }
    func updateNSView(_ view: TrackingView, context: Context) {
        view.rows = rows
        view.hover = hover
        view.dismiss = dismiss
    }
    static func dismantleNSView(_ view: TrackingView, coordinator: ()) { view.stop() }

    final class TrackingView: NSView {
        var rows: [String: CGRect] = [:]
        var hover: ((String) -> Void)?
        var dismiss: (() -> Void)?
        private var monitor: Any?

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func resetCursorRects() {
            super.resetCursorRects()
            if #unavailable(macOS 15.0), !visibleRect.isEmpty { addCursorRect(visibleRect, cursor: .arrow) }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard let window else { return }
            var options: NSTrackingArea.Options = [.mouseMoved, .inVisibleRect, .activeInKeyWindow]
            if #unavailable(macOS 15.0) { options.formUnion([.mouseEnteredAndExited, .cursorUpdate]) }
            addTrackingArea(NSTrackingArea(rect: .zero, options: options, owner: self, userInfo: nil))
            NotificationCenter.default.addObserver(self, selector: #selector(resignedKey(_:)),
                                                   name: NSWindow.didResignKeyNotification, object: window)
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
                guard let self, let window = self.window else { return event }
                if event.type == .mouseMoved {
                    self.mouseMoved(with: event)
                } else if event.window !== window || !self.bounds.contains(self.convert(event.locationInWindow, from: nil)) {
                    self.dismiss?()
                }
                return event
            }
        }

        override func cursorUpdate(with event: NSEvent) { _ = track(event) }
        override func mouseEntered(with event: NSEvent) { _ = track(event) }

        override func mouseMoved(with event: NSEvent) {
            guard let point = track(event) else { return }
            if let id = rows.first(where: { $0.value.contains(point) })?.key { hover?(id) }
        }

        private func track(_ event: NSEvent) -> CGPoint? {
            guard let window, event.window === window, window.isKeyWindow, !isHiddenOrHasHiddenAncestor else { return nil }
            let point = convert(event.locationInWindow, from: nil)
            guard visibleRect.contains(point) else { return nil }
            if #unavailable(macOS 15.0) { NSCursor.arrow.set() }
            return point
        }

        @objc private func resignedKey(_ notification: Notification) { dismiss?() }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            for area in trackingAreas { removeTrackingArea(area) }
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        }
    }
}
