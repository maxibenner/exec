import AppKit

/// One TextKit character in the editor; `text` is the unmodified paste, not the badge label.
final class ComposerPasteAttachment: NSTextAttachment {
    let text: String
    private static let horizontalPadding: CGFloat = 5

    @MainActor
    init(text: String) {
        self.text = text
        super.init(data: nil, ofType: nil)

        let count = text.count
        let label = "\(count) pasted \(count == 1 ? "character" : "characters")"
        let font = NSFont.preferredFont(forTextStyle: .caption1)
        let cell = BadgeCell(textCell: label)
        cell.font = font
        cell.lineBreakMode = .byTruncatingTail
        cell.setAccessibilityLabel(label)

        let size = cell.attributedStringValue.size()
        bounds = NSRect(x: 0, y: floor(font.descender) - 1,
                        width: ceil(size.width) + 2 * Self.horizontalPadding, height: ceil(size.height) + 2)
        attachmentCell = cell
    }

    // Composer badges live in text storage and its undo history, not in archived documents.
    required init?(coder: NSCoder) { nil }

    private final class BadgeCell: NSTextAttachmentCell {
        private nonisolated var naturalFrame: NSRect { attachment?.bounds ?? .zero }

        override var cellSize: NSSize { naturalFrame.size }
        override func cellBaselineOffset() -> NSPoint { naturalFrame.origin }

        override func cellFrame(for textContainer: NSTextContainer, proposedLineFragment lineFrag: NSRect,
                                glyphPosition position: NSPoint, characterIndex charIndex: Int) -> NSRect {
            // Wrap as a unit; only truncate when the badge wouldn't fit even on a fresh line.
            let width = max(1, lineFrag.width - 2 * textContainer.lineFragmentPadding)
            var frame = naturalFrame
            frame.size.width = min(frame.width, width)
            return frame
        }

        override func draw(withFrame cellFrame: NSRect, in controlView: NSView?) {
            guard !cellFrame.isEmpty else { return }
            let radius = min(5, cellFrame.width / 2, cellFrame.height / 2)
            NSColor.tertiarySystemFill.setFill()
            NSBezierPath(roundedRect: cellFrame, xRadius: radius, yRadius: radius).fill()

            let labelRect = cellFrame.insetBy(dx: ComposerPasteAttachment.horizontalPadding, dy: 1)
            if !labelRect.isEmpty { attributedStringValue.draw(in: labelRect) }
        }
    }
}

@MainActor extension ComposerDraft {
    init(attributedString: NSAttributedString) {
        let string = attributedString.string as NSString
        var parts: [Part] = []
        attributedString.enumerateAttribute(.attachment, in: NSRange(location: 0, length: string.length)) { value, range, _ in
            if let badge = value as? ComposerPasteAttachment {
                parts.append(contentsOf: repeatElement(.paste(badge.text), count: range.length))
            } else {
                parts.append(.text(string.substring(with: range)))
            }
        }
        self.init(parts: parts)
    }

    func attributedString(font: NSFont) -> NSAttributedString {
        let result = NSMutableAttributedString(string: "")
        for part in parts {
            switch part {
            case .text(let text): result.append(NSAttributedString(string: text))
            case .paste(let text): result.append(NSAttributedString(attachment: ComposerPasteAttachment(text: text)))
            }
        }
        result.addAttributes([.font: font, .foregroundColor: NSColor.labelColor],
                             range: NSRange(location: 0, length: result.length))
        return result
    }
}
