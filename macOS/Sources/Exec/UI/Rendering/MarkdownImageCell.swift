import AppKit
import ExecTranscript

/// The attachment is a single selectable TextKit character. It reserves the
/// whole image paragraph without splitting text, tables or code into views.
final class MarkdownImageCell: NSTextAttachmentCell {
    let references: [MarkdownImageReference]
    let firstImageIndex: Int

    init(_ references: [MarkdownImageReference], firstImageIndex: Int = 0) {
        self.references = references
        self.firstImageIndex = firstImageIndex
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
        return MarkdownImageLayout.layout(aspectRatios: references.map {
            ratios[$0.source] ?? MarkdownImageLayout.fallbackAspectRatio
        }, availableWidth: width)
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?, characterIndex charIndex: Int,
                       layoutManager: NSLayoutManager) {
        guard let view = controlView as? LinkedText.TextView else { return }
        let radius = ChatImageAppearance.cornerRadius
        for (reference, rect) in imageFrames(in: cellFrame, container: view.textContainer) {
            if let image = view.markdownImage(reference.source) {
                let size = image.size
                let destination: CGRect
                var sourceRect = CGRect.zero
                if case .asset = reference.source {
                    destination = NSImage.imageRect(fitting: size, in: rect)
                } else {
                    // Direct previews stay full-height. If the row caps their width,
                    // draw only the centered slice at the same proportional scale.
                    let width = rect.height * (size.width / size.height)
                    let visibleWidth = min(width, rect.width)
                    destination = CGRect(x: rect.midX - visibleWidth / 2, y: rect.minY,
                                         width: visibleWidth, height: rect.height)
                    if visibleWidth < width {
                        let cropWidth = size.width * (visibleWidth / width)
                        sourceRect = CGRect(x: (size.width - cropWidth) / 2, y: 0, width: cropWidth, height: size.height)
                    }
                }
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(roundedRect: destination, xRadius: radius, yRadius: radius).addClip()
                image.draw(in: destination, from: sourceRect, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                NSGraphicsContext.restoreGraphicsState()
            } else {
                view.displayMarkdownImage(reference.source, in: rect)
                NSColor.quaternarySystemFill.setFill()
                NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
                let state = view.directImageState(reference.source)
                if case .https = reference.source {
                    if case .unavailable = state { drawPlaceholder(for: reference, state: state, in: rect) }
                } else {
                    drawPlaceholder(for: reference, state: state, in: rect)
                }
            }
        }
    }

    private func drawPlaceholder(for reference: MarkdownImageReference, state: DirectMarkdownImages.State, in rect: CGRect) {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineBreakMode = .byTruncatingTail
        let text = switch (reference.source, state) {
        case (.workspace, .unavailable), (.https, .unavailable): "Image unavailable"
        default: reference.alt.isEmpty ? "Image" : reference.alt
        }
        let box = CGRect(x: rect.minX + 6, y: rect.midY - 7, width: max(0, rect.width - 12), height: 15)
        (text as NSString).draw(in: box, withAttributes: [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style
        ])
    }

    func imageFrames(in cellFrame: CGRect, container: NSTextContainer?) -> [(MarkdownImageReference, CGRect)] {
        zip(references, layout(in: cellFrame.width, container: container).frames).map { reference, frame in
            (reference, frame.offsetBy(dx: cellFrame.minX, dy: cellFrame.minY))
        }
    }

    private func referenceOffset(at point: CGPoint, in cellFrame: CGRect, container: NSTextContainer?) -> Int? {
        imageFrames(in: cellFrame, container: container).firstIndex(where: { $0.1.contains(point) })
    }

    func reference(at point: CGPoint, in cellFrame: CGRect, container: NSTextContainer?) -> MarkdownImageReference? {
        referenceOffset(at: point, in: cellFrame, container: container).map { references[$0] }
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
              let hit = referenceOffset(at: view.convert(event.locationInWindow, from: nil), in: cellFrame,
                                        container: view.textContainer) else { return false }
        if let up = window.nextEvent(matching: .leftMouseUp, until: .distantFuture, inMode: .eventTracking, dequeue: true),
           let released = referenceOffset(at: view.convert(up.locationInWindow, from: nil), in: cellFrame,
                                          container: view.textContainer), hit == released {
            let frame = imageFrames(in: cellFrame, container: view.textContainer)[hit].1
            view.activateMarkdownImage(references[hit], index: firstImageIndex + hit,
                                       sourceFrame: window.convertToScreen(view.convert(frame, to: nil)))
        }
        return true
    }
}

/// Both TextKit stacks use the same width-independent attributed document and
/// keep their own layout geometry, including metadata received after mounting.
final class MarkdownTextContainer: NSTextContainer {
    var imageRatios: [MarkdownImageSource: CGFloat] = [:]
}

extension NSImage {
    static func imageRect(fitting size: CGSize, in rect: CGRect) -> CGRect {
        guard size.width > 0, size.height > 0, !rect.isEmpty else { return .zero }
        let scale = min(rect.width / size.width, rect.height / size.height)
        let width = size.width * scale, height = size.height * scale
        return CGRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height)
    }
}
