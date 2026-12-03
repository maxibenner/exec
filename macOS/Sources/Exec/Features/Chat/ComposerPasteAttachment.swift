import AppKit

/// One selectable TextKit character in the composer or transcript; `text` is the unmodified paste.
final class ComposerPasteAttachment: NSTextAttachment {
    let text: String
    private static let horizontalPadding: CGFloat = 7

    @MainActor
    init(text: String, bodyFont: NSFont, foregroundColor: NSColor) {
        self.text = text
        super.init(data: nil, ofType: nil)

        let count = text.count
        let label = "\(count) pasted \(count == 1 ? "character" : "characters")"
        let cell = BadgeCell(textCell: label)
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        cell.attributedStringValue = NSAttributedString(string: label, attributes: [
            .font: NSFont.preferredFont(forTextStyle: .caption1), .foregroundColor: foregroundColor, .paragraphStyle: style
        ])
        cell.setAccessibilityLabel(label)
        cell.setAccessibilityValue(text)

        let size = cell.attributedStringValue.size()
        // Fit on both sides of the body baseline so an adjacent glyph does not grow the line.
        let descent = floor(-bodyFont.descender)
        let height = min(ceil(size.height) + 4, ceil(bodyFont.ascender) + descent)
        bounds = NSRect(x: 0, y: -descent, width: ceil(size.width) + 2 * Self.horizontalPadding, height: height)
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
            NSColor.secondarySystemFill.setFill()
            NSBezierPath(roundedRect: cellFrame, xRadius: radius, yRadius: radius).fill()

            let label = attributedStringValue
            let verticalPadding = max(0, (cellFrame.height - ceil(label.size().height)) / 2)
            let labelRect = cellFrame.insetBy(dx: ComposerPasteAttachment.horizontalPadding, dy: verticalPadding)
            if !labelRect.isEmpty { label.draw(in: labelRect) }
        }
    }
}

extension NSAttributedString.Key {
    static let composerInlinePaste = Self("app.exec.composerInlinePaste")
}

@MainActor extension ComposerDraft {
    init(attributedString: NSAttributedString) {
        let string = attributedString.string as NSString
        var parts: [Part] = []
        attributedString.enumerateAttribute(.attachment, in: NSRange(location: 0, length: string.length)) { value, range, _ in
            if let badge = value as? ComposerPasteAttachment {
                parts.append(contentsOf: repeatElement(.paste(badge.text), count: range.length))
            } else {
                attributedString.enumerateAttribute(.composerInlinePaste, in: range) { pasted, run, _ in
                    let text = string.substring(with: run)
                    parts.append(pasted == nil ? .text(text) : .inlinePaste(text))
                }
            }
        }
        self.init(parts: parts)
    }

    func attributedString(font: NSFont, foregroundColor: NSColor = .labelColor,
                          paragraphStyle: NSParagraphStyle? = nil) -> NSAttributedString {
        let result = NSMutableAttributedString(string: "")
        for part in parts {
            switch part {
            case .text(let text): result.append(NSAttributedString(string: text))
            case .inlinePaste(let text):
                result.append(NSAttributedString(string: text, attributes: [.composerInlinePaste: true]))
            case .paste(let text):
                let badge = ComposerPasteAttachment(text: text, bodyFont: font, foregroundColor: foregroundColor)
                let run = NSMutableAttributedString(attachment: badge)
                // NSTextView resolves this attribute at the hovered glyph, including attachments.
                run.addAttribute(.toolTip, value: text, range: NSRange(location: 0, length: run.length))
                result.append(run)
            }
        }
        let range = NSRange(location: 0, length: result.length)
        result.addAttributes([.font: font, .foregroundColor: foregroundColor], range: range)
        if let paragraphStyle { result.addAttribute(.paragraphStyle, value: paragraphStyle, range: range) }
        return result
    }
}
