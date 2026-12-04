import AppKit

@MainActor enum LinkedTextMenu {
    // Keep AppKit's localized titles, targets, dynamic submenus and validation.
    // Identify reading actions by selectors/identifiers, never by English titles.
    static func keepReadingActions(in menu: NSMenu) {
        let reading: Set<String> = [
            "copy:", "copyLink:", "selectAll:", "lookUpSelection:", "quickLookWithEvent:",
            "_rvMenuItemAction", "_searchWithGoogleFromMenu:", "_openLinkFromMenu:",
            "_performStandardShareMenuItem:", "orderFrontSharingServicePicker:",
            "toggleQuickLookPreviewPanel:", "startSpeaking:", "stopSpeaking:"
        ]
        func keep(_ item: NSMenuItem) -> Bool {
            if item.menu === NSApp.servicesMenu || item.submenu != nil && item.submenu === NSApp.servicesMenu { return true }
            if item.identifier?.rawValue == "__NSTextViewContextSubmenuIdentifierOpenWith" { return true }
            if let action = item.action, reading.contains(NSStringFromSelector(action)) { return true }
            return item.submenu?.items.contains(where: keep) == true
        }
        var afterSeparator = true
        for item in menu.items {
            if item.isSeparatorItem ? afterSeparator : !keep(item) { menu.removeItem(item) }
            else { afterSeparator = item.isSeparatorItem }
        }
        if let last = menu.items.last, last.isSeparatorItem { menu.removeItem(last) }
    }
}

@MainActor extension NSTextView {
    /// Insertion-point and nearest-glyph APIs alone both claim the blank tail of
    /// a line. Test the glyph box first, then resolve the character inside it
    /// (not necessarily the glyph's first character, e.g. an fi ligature).
    func linkedTextCharacter(at event: NSEvent) -> Int? {
        let point = convert(event.locationInWindow, from: nil)
        guard visibleRect.contains(point), let layout = layoutManager, let container = textContainer,
              let storage = textStorage, storage.length > 0 else { return nil }
        let local = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        let glyph = layout.glyphIndex(for: local, in: container)
        guard glyph < layout.numberOfGlyphs,
              layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container).contains(local) else { return nil }
        let index = layout.characterIndex(for: local, in: container, fractionOfDistanceBetweenInsertionPoints: nil)
        guard index < storage.length else { return nil }
        // A newline's selection rectangle can extend to the far text-container edge.
        let unit = (storage.string as NSString).character(at: index)
        if let scalar = Unicode.Scalar(unit), CharacterSet.newlines.contains(scalar) { return nil }
        return index
    }
}
