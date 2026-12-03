import AppKit

/// Observes a press without recognizing a gesture: TextKit still owns link opening,
/// dragging and text selection. Only the original link can become dimmed.
final class MarkdownLinkPress: NSGestureRecognizer {
    private var link: NSRange?
    private var dimmed = false

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        guard event.clickCount == 1, event.modifierFlags.intersection([.control, .shift]).isEmpty,
              let range = linkRange(at: event) else { state = .failed; return }
        link = range
        setDimmed(true)
    }

    override func mouseDragged(with event: NSEvent) {
        super.mouseDragged(with: event)
        if let link { setDimmed(linkRange(at: event) == link) }
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        clear()
        state = .failed
    }

    override func reset() {
        clear()
        super.reset()
    }

    @available(macOS 26.0, *)
    override func mouseCancelled(with event: NSEvent) {
        clear()
        super.mouseCancelled(with: event)
    }

    func clear() {
        setDimmed(false)
        link = nil
    }

    private func setDimmed(_ value: Bool) {
        guard dimmed != value else { return }
        dimmed = value
        guard let link, let layout = (view as? NSTextView)?.layoutManager else { return }
        if value {
            let color = AppColors.nativeSystemAccent.withAlphaComponent(AppColors.plainButtonPressedOpacity)
            layout.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: link)
        } else {
            layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: link)
        }
    }

    private func linkRange(at event: NSEvent) -> NSRange? {
        guard let text = view as? NSTextView, let layout = text.layoutManager,
              let container = text.textContainer, let storage = text.textStorage, storage.length > 0 else { return nil }
        let point = text.convert(event.locationInWindow, from: nil)
        guard text.visibleRect.contains(point) else { return nil }
        let location = NSPoint(x: point.x - text.textContainerOrigin.x, y: point.y - text.textContainerOrigin.y)
        let glyph = layout.glyphIndex(for: location, in: container)
        // TextKit returns the nearest glyph even in the empty space past a line.
        guard glyph < layout.numberOfGlyphs,
              layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container).contains(location) else { return nil }
        var range = NSRange()
        guard let url = storage.attribute(.link, at: layout.characterIndexForGlyph(at: glyph), longestEffectiveRange: &range,
                                          in: NSRange(location: 0, length: storage.length)) as? URL,
              MarkdownDocument.allowsLink(url) else { return nil }
        return range
    }
}
