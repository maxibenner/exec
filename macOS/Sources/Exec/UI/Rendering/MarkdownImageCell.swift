import AppKit
import ExecTranscript

/// The attachment is a single selectable TextKit character. It reserves the
/// whole image paragraph without splitting text, tables or code into views.
final class MarkdownImageCell: NSTextAttachmentCell {
    let references: [MarkdownImageReference]

    init(_ references: [MarkdownImageReference]) {
        self.references = references
        super.init(textCell: references.map(\.alt).joined(separator: ", "))
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func cellFrame(for textContainer: NSTextContainer, proposedLineFragment lineFrag: NSRect,
                            glyphPosition position: NSPoint, characterIndex charIndex: Int) -> NSRect {
        let width = max(1, lineFrag.maxX - position.x - textContainer.lineFragmentPadding)
        let result = layout(in: width, container: textContainer)
        return CGRect(x: 0, y: 0, width: width, height: result.height)
    }

    private nonisolated func layout(in width: CGFloat, container: NSTextContainer?) -> (frames: [CGRect], height: CGFloat) {
        let ratios = (container as? MarkdownTextContainer)?.imageRatios ?? [:]
        return MarkdownImageLayout.layout(aspectRatios: references.map { ratios[$0.id] ?? MarkdownImageLayout.fallbackAspectRatio },
                                          availableWidth: width)
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?, characterIndex charIndex: Int,
                       layoutManager: NSLayoutManager) {
        guard let view = controlView as? LinkedText.TextView else { return }
        for (reference, frame) in zip(references, layout(in: cellFrame.width, container: view.textContainer).frames) {
            let rect = frame.offsetBy(dx: cellFrame.minX, dy: cellFrame.minY)
            let outline = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
            NSColor.quaternarySystemFill.setFill()
            outline.fill()
            if let image = view.markdownImage(reference.id) {
                let fitted = NSImage.imageRect(fitting: image.size, in: rect)
                NSGraphicsContext.saveGraphicsState()
                outline.addClip()
                image.draw(in: fitted, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                NSGraphicsContext.restoreGraphicsState()
            } else {
                let font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
                let label = reference.alt.isEmpty ? "Image" : reference.alt
                let style = NSMutableParagraphStyle()
                style.alignment = .center
                style.lineBreakMode = .byTruncatingTail
                (label as NSString).draw(in: rect.insetBy(dx: 6, dy: 0).offsetBy(dx: 0, dy: (rect.height - 14) / 2),
                    withAttributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style])
            }
        }
    }

    func reference(at point: CGPoint, in cellFrame: CGRect, container: NSTextContainer?) -> MarkdownImageReference? {
        let relative = CGPoint(x: point.x - cellFrame.minX, y: point.y - cellFrame.minY)
        let frames = layout(in: cellFrame.width, container: container).frames
        return frames.firstIndex(where: { $0.contains(relative) }).map { references[$0] }
    }

    override func wantsToTrackMouse(for event: NSEvent, in cellFrame: NSRect, of controlView: NSView?,
                                    atCharacterIndex charIndex: Int) -> Bool {
        guard event.type == .leftMouseDown, !event.modifierFlags.contains(.shift),
              let view = controlView as? LinkedText.TextView,
              let reference = reference(at: view.convert(event.locationInWindow, from: nil), in: cellFrame,
                                        container: view.textContainer) else { return false }
        return view.markdownImage(reference.id) != nil
    }

    override func trackMouse(with event: NSEvent, in cellFrame: NSRect, of controlView: NSView?,
                             atCharacterIndex charIndex: Int, untilMouseUp flag: Bool) -> Bool {
        guard let view = controlView as? LinkedText.TextView, let window = view.window,
              let hit = reference(at: view.convert(event.locationInWindow, from: nil), in: cellFrame,
                                  container: view.textContainer) else { return false }
        if let up = window.nextEvent(matching: .leftMouseUp, until: .distantFuture, inMode: .eventTracking, dequeue: true),
           let released = reference(at: view.convert(up.locationInWindow, from: nil), in: cellFrame,
                                    container: view.textContainer), hit.id == released.id {
            view.showMarkdownImage(hit)
        }
        return true
    }
}

/// Both TextKit stacks use the same width-independent attributed document and
/// keep their own layout geometry, including metadata received after mounting.
final class MarkdownTextContainer: NSTextContainer {
    var imageRatios: [UUID: CGFloat] = [:]
}

extension NSImage {
    static func imageRect(fitting size: CGSize, in rect: CGRect) -> CGRect {
        guard size.width > 0, size.height > 0, !rect.isEmpty else { return .zero }
        let scale = min(rect.width / size.width, rect.height / size.height)
        let width = size.width * scale, height = size.height * scale
        return CGRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height)
    }
}
