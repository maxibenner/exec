import AppKit

@MainActor enum LinkedTextMenu {
    // Strip the standard editing and Speech groups by their public commands.
    // Leave selection-specific items (Look Up, Translate, links, Search, Share)
    // intact: their localized titles, targets and even availability are AppKit's.
    private static let excluded: Set<Selector> = [
        #selector(NSText.cut(_:)), #selector(NSText.paste(_:)), #selector(NSText.delete(_:)),
        #selector(NSTextView.pasteAsPlainText(_:)), #selector(NSTextView.pasteAsRichText(_:)),
        #selector(NSFontManager.orderFrontFontPanel(_:)), #selector(NSText.underline(_:)),
        #selector(NSText.checkSpelling(_:)), #selector(NSTextView.orderFrontSubstitutionsPanel(_:)),
        #selector(NSResponder.uppercaseWord(_:)), #selector(NSResponder.makeBaseWritingDirectionNatural(_:)),
        #selector(NSTextView.changeLayoutOrientation(_:)),
        #selector(NSTextView.startSpeaking(_:)), #selector(NSTextView.stopSpeaking(_:))
    ]

    static func keepReadingActions(in menu: NSMenu) {
        // Services and other plug-ins can be added *during presentation* without
        // appearing in menu.items. Opt out here, not in a tracking callback.
        menu.allowsContextMenuPlugIns = false
        if #available(macOS 15.2, *) { menu.automaticallyInsertsWritingToolsItems = false }

        func excludes(_ item: NSMenuItem) -> Bool {
            if let action = item.action, excluded.contains(action) { return true }
            guard let submenu = item.submenu else { return false }
            return submenu === NSApp.servicesMenu || submenu.items.contains(where: excludes)
        }
        var afterSeparator = true
        for item in menu.items {
            if item.isSeparatorItem ? afterSeparator : excludes(item) { menu.removeItem(item) }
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
