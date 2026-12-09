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
        let highlights = selectionHighlightRects().map { convert($0, to: nil) }
        scope.controller.loupe.offer(in: window, release: release, highlights: highlights) { [weak self, weak window, weak controller = scope.controller] in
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

    func selectionHighlightRects() -> [CGRect] {
        guard let layout = layoutManager, let container = textContainer else { return [] }
        let glyphs = layout.glyphRange(forCharacterRange: selectedRange(), actualCharacterRange: nil)
        let origin = textContainerOrigin
        var rects: [CGRect] = []
        layout.enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: glyphs, in: container) { rect, _ in
            rects.append(rect.offsetBy(dx: origin.x, dy: origin.y))
        }
        return rects
    }
}
