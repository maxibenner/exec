import AppKit
import SwiftUI

/// The presenter owns the fitted frame. Gestures change only which part of the image is drawn in it.
struct ChatImageViewport: NSViewRepresentable {
    let preview: ChatImagePreview
    let index: Int

    func makeNSView(context: Context) -> ImageView { ImageView() }
    func updateNSView(_ view: ImageView, context: Context) { view.display(preview, index: index) }

    final class ImageView: NSView {
        private var image: NSImage?
        private var index: Int?
        // Unit image coordinates (bottom-left origin) keep the crop valid across pane resizes.
        private static let fullImage = CGRect(x: 0, y: 0, width: 1, height: 1)
        private static let maximumZoom: CGFloat = 8
        private(set) var crop = ImageView.fullImage

        func display(_ preview: ChatImagePreview, index: Int) {
            setAccessibilityElement(true)
            setAccessibilityRole(.image)
            setAccessibilityLabel(preview.label)
            guard image !== preview.image || self.index != index else { return }
            image = preview.image
            self.index = index
            crop = Self.fullImage
            needsDisplay = true
        }

        override func draw(_ dirtyRect: NSRect) {
            guard let image, !bounds.isEmpty else { return }
            let radius = min(ChatImageAppearance.cornerRadius, min(bounds.width, bounds.height) / 2)
            NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).addClip()
            let size = image.size
            let source = CGRect(x: crop.minX * size.width, y: crop.minY * size.height,
                                width: crop.width * size.width, height: crop.height * size.height)
            image.draw(in: bounds, from: source, operation: .sourceOver, fraction: 1)
        }

        override func magnify(with event: NSEvent) {
            magnify(by: event.magnification, at: convert(event.locationInWindow, from: nil))
        }

        func magnify(by delta: CGFloat, at point: CGPoint) {
            guard !bounds.isEmpty, delta.isFinite else { return }
            let zoom = min(Self.maximumZoom, max(1, (1 + delta) / crop.width))
            let side = 1 / zoom
            // Keep the source pixel beneath the pinch stationary unless we hit an image edge.
            let x = min(1, max(0, (point.x - bounds.minX) / bounds.width))
            let y = min(1, max(0, (point.y - bounds.minY) / bounds.height))
            setCrop(x: crop.minX + x * (crop.width - side), y: crop.minY + y * (crop.height - side), side: side)
        }

        override func scrollWheel(with event: NSEvent) {
            guard event.hasPreciseScrollingDeltas, !bounds.isEmpty, crop.width < 1 else { return }
            // AppKit deltas already respect natural scrolling. Our drawing coordinates point up.
            setCrop(x: crop.minX - event.scrollingDeltaX * crop.width / bounds.width,
                    y: crop.minY + event.scrollingDeltaY * crop.height / bounds.height, side: crop.width)
        }

        private func setCrop(x: CGFloat, y: CGFloat, side: CGFloat) {
            let next = CGRect(x: min(1 - side, max(0, x)), y: min(1 - side, max(0, y)), width: side, height: side)
            guard next != crop else { return }
            crop = next
            needsDisplay = true
        }
    }
}
