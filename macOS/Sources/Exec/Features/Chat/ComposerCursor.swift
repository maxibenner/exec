import AppKit
import SwiftUI

struct ComposerControlBounds: PreferenceKey {
    struct Control {
        let bounds: Anchor<CGRect>
        var showsPointer = false
    }

    static let defaultValue: [Control] = []
    static func reduce(value: inout [Control], nextValue: () -> [Control]) {
        value += nextValue()
    }
}

/// Cursor-only overlay; clicks and text selection pass through to the SwiftUI controls.
struct ComposerCursor: NSViewRepresentable {
    var exclusions: [CGRect]
    var pointerRegions: [CGRect] = []

    func makeNSView(context: Context) -> CursorView { CursorView() }
    func updateNSView(_ view: CursorView, context: Context) {
        if view.exclusions != exclusions {
            view.exclusions = exclusions
            view.updateTrackingAreas()
        }
        view.pointerRegions = pointerRegions
        view.window?.invalidateCursorRects(for: view)
    }

    final class CursorView: NSView {
        var exclusions: [CGRect] = []
        var pointerRegions: [CGRect] = []
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            for area in trackingAreas { removeTrackingArea(area) }
            for rect in ComposerCursor.regions(in: bounds, excluding: exclusions) {
                addTrackingArea(NSTrackingArea(rect: rect,
                    options: [.activeInKeyWindow, .cursorUpdate, .mouseEnteredAndExited, .mouseMoved],
                    owner: self, userInfo: nil))
            }
        }

        // SwiftUI's hosting view can reset the cursor while crossing its padding.
        // Refresh it on movement as well as entry, without intercepting clicks.
        override func cursorUpdate(with event: NSEvent) { updateCursor(for: event) }
        override func mouseEntered(with event: NSEvent) { updateCursor(for: event) }
        override func mouseMoved(with event: NSEvent) { updateCursor(for: event) }

        private func updateCursor(for event: NSEvent) {
            cursor(at: convert(event.locationInWindow, from: nil))?.set()
        }

        func cursor(at point: CGPoint) -> NSCursor? {
            guard bounds.contains(point), !exclusions.contains(where: { $0.contains(point) }) else { return nil }
            return pointerRegions.contains { $0.contains(point) } ? .pointingHand : .iBeam
        }

        override func resetCursorRects() {
            super.resetCursorRects()
            for rect in ComposerCursor.regions(in: bounds, excluding: exclusions + pointerRegions) {
                addCursorRect(rect, cursor: .iBeam)
            }
            for rect in pointerRegions {
                for visible in ComposerCursor.regions(in: rect.intersection(bounds), excluding: exclusions) where !visible.isEmpty {
                    addCursorRect(visible, cursor: .pointingHand)
                }
            }
        }
    }

    static func regions(in bounds: CGRect, excluding exclusions: [CGRect]) -> [CGRect] {
        exclusions.reduce([bounds]) { regions, exclusion in
            regions.flatMap { rect -> [CGRect] in
                let cut = rect.intersection(exclusion)
                guard !cut.isNull, !cut.isEmpty else { return [rect] }
                return [
                    CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: cut.minY - rect.minY),
                    CGRect(x: rect.minX, y: cut.maxY, width: rect.width, height: rect.maxY - cut.maxY),
                    CGRect(x: rect.minX, y: cut.minY, width: cut.minX - rect.minX, height: cut.height),
                    CGRect(x: cut.maxX, y: cut.minY, width: rect.maxX - cut.maxX, height: cut.height)
                ].filter { !$0.isEmpty }
            }
        }
    }
}
