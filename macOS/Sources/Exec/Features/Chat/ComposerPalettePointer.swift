import AppKit
import SwiftUI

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

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard let window else { return }
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .inVisibleRect, .activeInKeyWindow],
                                           owner: self, userInfo: nil))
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

        override func mouseMoved(with event: NSEvent) {
            guard event.window === window else { return }
            let point = convert(event.locationInWindow, from: nil)
            if let id = rows.first(where: { $0.value.contains(point) })?.key { hover?(id) }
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
