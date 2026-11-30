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
        return MarkdownImageLayout.layout(aspectRatios: references.map { reference in
            if case let .asset(id) = reference.source, let ratio = ratios[id] { return ratio }
            // Keep direct image frames stable when the response arrives.
            return MarkdownImageLayout.fallbackAspectRatio
        }, availableWidth: width)
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?, characterIndex charIndex: Int,
                       layoutManager: NSLayoutManager) {
        guard let view = controlView as? LinkedText.TextView else { return }
        for (reference, rect) in imageFrames(in: cellFrame, container: view.textContainer) {
            if rect.intersects(view.visibleRect) { view.displayWorkspaceImage(reference.source) }
            let radius = ChatImageAppearance.cornerRadius
            if let image = view.markdownImage(reference.source) {
                let fitted = NSImage.imageRect(fitting: image.size, in: rect)
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(roundedRect: fitted, xRadius: radius, yRadius: radius).addClip()
                image.draw(in: fitted, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                NSGraphicsContext.restoreGraphicsState()
            } else {
                NSColor.quaternarySystemFill.setFill()
                NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
                drawPlaceholder(for: reference, state: view.directImageState(reference.source), in: rect)
            }
        }
    }

    private func drawPlaceholder(for reference: MarkdownImageReference, state: DirectMarkdownImages.State, in rect: CGRect) {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineBreakMode = .byTruncatingTail
        func draw(_ text: String, y: CGFloat = 0, color: NSColor = .secondaryLabelColor) {
            let box = CGRect(x: rect.minX + 6, y: rect.midY - 7 + y, width: max(0, rect.width - 12), height: 15)
            (text as NSString).draw(in: box, withAttributes: [
                .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: color, .paragraphStyle: style
            ])
        }
        if case .asset = reference.source {
            draw(reference.alt.isEmpty ? "Image" : reference.alt)
        } else {
            switch (reference.source, state) {
            case (.https, .available):
                draw("Load online image", y: -8, color: AppColors.nativeBlue)
                draw("Contacts the image host", y: 8)
            case (.workspace, .available): draw(reference.alt.isEmpty ? "Workspace image" : reference.alt)
            case (_, .loading): draw("Loading image…")
            default: draw("Image unavailable")
            }
        }
    }

    func imageFrames(in cellFrame: CGRect, container: NSTextContainer?) -> [(MarkdownImageReference, CGRect)] {
        zip(references, layout(in: cellFrame.width, container: container).frames).map { reference, frame in
            (reference, frame.offsetBy(dx: cellFrame.minX, dy: cellFrame.minY))
        }
    }

    func reference(at point: CGPoint, in cellFrame: CGRect, container: NSTextContainer?) -> MarkdownImageReference? {
        imageFrames(in: cellFrame, container: container).first(where: { $0.1.contains(point) })?.0
    }

    override func wantsToTrackMouse(for event: NSEvent, in cellFrame: NSRect, of controlView: NSView?,
                                    atCharacterIndex charIndex: Int) -> Bool {
        guard event.type == .leftMouseDown, !event.modifierFlags.contains(.shift),
              let view = controlView as? LinkedText.TextView,
              view.textStorage?.attribute(.link, at: charIndex, effectiveRange: nil) == nil,
              let reference = reference(at: view.convert(event.locationInWindow, from: nil), in: cellFrame,
                                        container: view.textContainer) else { return false }
        return view.canActivateMarkdownImage(reference.source)
    }

    override func trackMouse(with event: NSEvent, in cellFrame: NSRect, of controlView: NSView?,
                             atCharacterIndex charIndex: Int, untilMouseUp flag: Bool) -> Bool {
        guard let view = controlView as? LinkedText.TextView, let window = view.window,
              let hit = reference(at: view.convert(event.locationInWindow, from: nil), in: cellFrame,
                                  container: view.textContainer) else { return false }
        if let up = window.nextEvent(matching: .leftMouseUp, until: .distantFuture, inMode: .eventTracking, dequeue: true),
           let released = reference(at: view.convert(up.locationInWindow, from: nil), in: cellFrame,
                                    container: view.textContainer), hit.source == released.source {
            view.activateMarkdownImage(hit)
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
