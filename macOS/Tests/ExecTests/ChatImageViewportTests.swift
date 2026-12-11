import AppKit

@MainActor struct ChatImageViewportTests {
    private let frame = CGRect(x: 0, y: 0, width: 128, height: 64)
    private let full = CGRect(x: 0, y: 0, width: 1, height: 1)

    func anchoredZoomAndBoundedPan() throws {
        _ = NSApplication.shared
        let view = ChatImageViewport.ImageView(frame: frame)
        view.display(fixture(), index: 0)
        func scroll(_ x: Int32, _ y: Int32) {
            let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0)!
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            view.scrollWheel(with: NSEvent(cgEvent: cg)!)
        }
        scroll(64, -32)
        try expect(view.crop == full)
        view.magnify(by: 1, at: CGPoint(x: 32, y: 48))
        try expect(view.crop == CGRect(x: 0.125, y: 0.375, width: 0.5, height: 0.5))
        scroll(16, -16)
        try expect(view.crop == CGRect(x: 0.0625, y: 0.25, width: 0.5, height: 0.5))
        view.magnify(by: 100, at: .zero)
        scroll(-4096, 4096)
        try expect(view.crop == CGRect(x: 0.875, y: 0.875, width: 0.125, height: 0.125))
        scroll(4096, -4096)
        try expect(view.crop.origin == .zero)
        view.magnify(by: -0.99, at: .zero)
        try expect(view.crop == full && view.frame == frame)
    }

    func clippedRenderingAndSelectionReset() throws {
        _ = NSApplication.shared
        let view = ChatImageViewport.ImageView(frame: frame), preview = fixture()
        view.display(preview, index: 0)
        view.magnify(by: 1, at: .zero) // Only the red half of the source should now be visible.
        view.display(preview, index: 0) // Ordinary SwiftUI updates must not reset the crop.
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 128, pixelsHigh: 64,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0), let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
            throw CheckFailure(description: "Missing viewport drawing context")
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.cgContext.clear(frame)
        view.draw(view.bounds)
        NSGraphicsContext.restoreGraphicsState()
        try expect(bitmap.colorAt(x: 0, y: 0)?.alphaComponent == 0)
        guard let right = bitmap.colorAt(x: 110, y: 32)?.usingColorSpace(.deviceRGB) else {
            throw CheckFailure(description: "Missing viewport image pixel")
        }
        try expect(right.alphaComponent > 0.95 && right.redComponent > 0.95 && right.blueComponent < 0.05)
        view.display(preview, index: 1) // Duplicate gallery entries can share one decoded NSImage.
        try expect(view.crop == full)
        view.magnify(by: 1, at: .zero)
        view.display(fixture(), index: 1)
        try expect(view.crop == full && view.frame == frame)
    }

    private func fixture() -> ChatImagePreview {
        let image = NSImage(size: frame.size, flipped: false) { rect in
            NSColor.blue.setFill(); rect.fill()
            NSColor.red.setFill(); CGRect(x: 0, y: 0, width: 64, height: 64).fill()
            return true
        }
        return ChatImagePreview(image: image, label: "Fixture", data: Data(), filename: "Fixture.png")
    }
}
