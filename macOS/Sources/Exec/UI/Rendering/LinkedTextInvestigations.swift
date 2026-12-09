import AppKit
import SwiftUI

struct InvestigationScope: Equatable {
    let controller: InvestigationController
    let messageID: UUID
    let surface: String

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.controller === rhs.controller && lhs.messageID == rhs.messageID && lhs.surface == rhs.surface
    }
}

private struct InvestigationScopeKey: EnvironmentKey {
    static let defaultValue: InvestigationScope? = nil
}

extension EnvironmentValues {
    var investigationScope: InvestigationScope? {
        get { self[InvestigationScopeKey.self] }
        set { self[InvestigationScopeKey.self] = newValue }
    }
}

@MainActor extension LinkedText.TextView {
    /// Capture the selection's rendered UTF-16 range and original text. A
    /// compact paste occupies one character, but its quote is the original paste.
    func investigationQuote(in range: NSRange) -> String? {
        guard let storage = textStorage, range.location >= 0, range.length > 0,
              range.location <= storage.length, range.length <= storage.length - range.location else { return nil }
        let plain = storage.string as NSString
        var quote = ""
        var unquotable = false
        storage.enumerateAttribute(.attachment, in: range) { value, run, stop in
            if let badge = value as? ComposerPasteAttachment {
                quote += String(repeating: badge.text, count: run.length)
            } else if let image = (value as? NSTextAttachment)?.attachmentCell as? MarkdownImageCell,
                      image.references.allSatisfy({ !$0.alt.isEmpty }) {
                quote += image.references.map(\.alt).joined(separator: ", ")
            } else if value != nil {
                // No textual representation; don't send a meaningless U+FFFC.
                unquotable = true
                stop.pointee = true
            } else {
                quote += plain.substring(with: run)
            }
        }
        return unquotable || quote.allSatisfy(\.isWhitespace) ? nil : quote
    }

    func offerInvestigation(after event: NSEvent) {
        guard !event.modifierFlags.contains(.control), let window, window.firstResponder === self,
              let scope = investigationScope, scope.controller.canOfferLoupe,
              let anchor = investigationAnchor() else { return }
        let release: NSPoint
        if let up = NSApp.currentEvent, up.type == .leftMouseUp, up.window === window {
            release = up.locationInWindow
        } else {
            release = window.mouseLocationOutsideOfEventStream
        }
        let releaseIndex = characterIndexForInsertion(at: convert(release, from: nil))
        let start = anchor.range.location
        let end = NSMaxRange(anchor.range)
        let backward = releaseIndex <= start || (releaseIndex < end && releaseIndex - start < end - releaseIndex)
        guard let endpoint = loupeEndpoint(in: anchor.range, backward: backward) else { return }
        scope.controller.loupe.offer(in: window, endpoint: convert(endpoint, to: nil)) { [weak self, weak window, weak controller = scope.controller] in
            guard let self, let window, self.window === window, let controller,
                  self.investigationScope?.controller === controller else { return }
            self.investigateSelection(anchor)
        }
    }

    func investigationAnchor() -> InvestigationAnchor? {
        let range = selectedRange()
        guard let scope = investigationScope, let quote = investigationQuote(in: range) else { return nil }
        return InvestigationAnchor(messageID: scope.messageID, surface: scope.surface, range: range, quote: quote)
    }

    func investigateSelection(_ anchor: InvestigationAnchor) {
        guard let scope = investigationScope, let current = investigationAnchor(), current == anchor,
              current.quote.utf16.elementsEqual(anchor.quote.utf16) else { return }
        scope.controller.begin(anchor)
        // The popup now owns the quote; don't leave an inactive highlight behind.
        guard scope.controller.presentation?.anchor == anchor else { return }
        setSelectedRange(NSRange(location: anchor.range.location, length: 0))
    }

    private func loupeEndpoint(in range: NSRange, backward: Bool) -> CGPoint? {
        guard let textStorage, let layout = layoutManager, let container = textContainer else { return nil }
        let text = textStorage.string as NSString
        // Skip whitespace only at the active edge; the investigation still receives the full quote.
        let options: NSString.CompareOptions = backward ? [] : .backwards
        let visible = text.rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.inverted,
                                            options: options, range: range)
        guard visible.location != NSNotFound else { return nil }
        let character = text.rangeOfComposedCharacterSequence(at: visible.location)
        let glyphs = layout.glyphRange(forCharacterRange: character, actualCharacterRange: nil)
        guard glyphs.length > 0 else { return nil }
        let glyph = NSRange(location: glyphs.location, length: 1)
        let line = layout.lineFragmentRect(forGlyphAt: glyph.location, effectiveRange: nil)
        var rect = CGRect.null
        layout.enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container) { bounds, _ in
            rect = rect.union(bounds)
        }
        guard !rect.isNull else { return nil }
        var bidiLevel: UInt8 = 0
        _ = layout.getGlyphs(in: glyph, glyphs: nil, properties: nil, characterIndexes: nil, bidiLevels: &bidiLevel)
        let useLeftEdge = backward != (bidiLevel % 2 == 1)
        return CGPoint(x: (useLeftEdge ? rect.minX : rect.maxX) + textContainerOrigin.x,
                       y: line.minY + textContainerOrigin.y)
    }
}
