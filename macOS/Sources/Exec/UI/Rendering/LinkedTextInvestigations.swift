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
    /// Both capture and validation use the same rendered UTF-16 range. A compact
    /// paste still occupies one character, but its quote is the original paste.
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

    func investigation(at index: Int) -> InvestigationRecord? {
        investigations.last { NSLocationInRange(index, $0.anchor.range) }
    }

    func investigationMenuItem(at index: Int) -> NSMenuItem? {
        guard let scope = investigationScope,
              let range = selectedRanges.map(\.rangeValue).first(where: { NSLocationInRange(index, $0) }),
              let quote = investigationQuote(in: range) else { return nil }
        let anchor = InvestigationAnchor(messageID: scope.messageID, surface: scope.surface, range: range, quote: quote)
        let item = NSMenuItem(title: "Investigate…", action: #selector(beginInvestigation(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = (scope, anchor)
        return item
    }

    @objc private func beginInvestigation(_ sender: NSMenuItem) {
        guard let (scope, anchor) = sender.representedObject as? (InvestigationScope, InvestigationAnchor),
              scope == investigationScope else { return }
        scope.controller.begin(anchor)
        // The native selection is input, not a saved mark. Once handed off, do
        // not let it obscure the subtler annotation when the sheet closes.
        if scope.controller.isPresented, selectedRange() == anchor.range {
            setSelectedRange(NSRange(location: anchor.range.location, length: 0))
        }
    }
}

/// Paint only the live TextKit layout, between native backgrounds and glyphs.
/// Translucent fills compose in completion order without rewriting attributes,
/// changing selection, or losing inline-code/link styling on overlap.
final class InvestigationLayoutManager: NSLayoutManager {
    var onAccentBackground = false
    var ranges: [NSRange] = [] {
        didSet {
            guard ranges != oldValue, let storage = textStorage else { return }
            for range in Set(oldValue + ranges) where NSMaxRange(range) <= storage.length {
                invalidateDisplay(forCharacterRange: range)
            }
        }
    }

    override func drawBackground(forGlyphRange glyphs: NSRange, at origin: NSPoint) {
        super.drawBackground(forGlyphRange: glyphs, at: origin)
        guard !ranges.isEmpty, glyphs.length > 0, let container = textContainers.first else { return }
        let visible = characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        // A user bubble already has the accent as its background: use a lighter
        // tint of that same accent there so the annotation stays visible.
        let accent = NSColor.controlAccentColor
        let tint = onAccentBackground ? accent.blended(withFraction: 0.65, of: .white) ?? .white : accent
        tint.withAlphaComponent(onAccentBackground ? 0.34 : 0.18).setFill()
        for range in ranges {
            let intersection = NSIntersectionRange(range, visible)
            guard intersection.length > 0 else { continue }
            enumerateEnclosingRects(forGlyphRange: glyphRange(forCharacterRange: intersection, actualCharacterRange: nil),
                                    withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container) { rect, _ in
                rect.offsetBy(dx: origin.x, dy: origin.y).fill(using: .sourceOver)
            }
        }
    }
}
