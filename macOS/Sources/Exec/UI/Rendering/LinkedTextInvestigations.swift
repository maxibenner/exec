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
        // The popup now owns the quote. Clear the captured native selection so
        // AppKit doesn't paint its inactive outline in the source transcript.
        guard scope.controller.presentation?.anchor == anchor,
              selectedRanges.contains(where: { $0.rangeValue == anchor.range }),
              investigationQuote(in: anchor.range)?.utf16.elementsEqual(anchor.quote.utf16) == true else { return }
        setSelectedRange(NSRange(location: anchor.range.location, length: 0))
    }
}
