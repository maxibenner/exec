#if canImport(UIKit)
import UIKit

@MainActor final class MarkdownImagePart: MarkdownPartView {
    typealias Handler = (TranscriptImageTile, MarkdownImageReference) -> Void
    private(set) var references: [MarkdownImageReference] = []
    private var previews: [UIView] = []
    private var hints: [CGFloat?] = []
    var onLayoutChange: (() -> Void)?

    func update(_ references: [MarkdownImageReference], aspectRatios: [UUID: CGFloat], handler: Handler?) {
        if let first = previews.first, (first is TranscriptImageTile) != (handler != nil) { reset() }
        while previews.count > references.count { removeLast() }
        hints = references.map {
            if case .asset(let id) = $0.source { return aspectRatios[id] }
            return nil
        }
        for (index, reference) in references.enumerated() {
            if index == previews.count {
                let view: UIView = handler == nil ? MarkdownImagePlaceholder() : TranscriptImageTile()
                previews.append(view); addSubview(view)
            }
            if let tile = previews[index] as? TranscriptImageTile, let handler {
                if self.references.indices.contains(index), self.references[index].source != reference.source { tile.reset() }
                tile.invalidateImageLayout = nil
                tile.layoutHint = hints[index]
                handler(tile, reference)
                tile.invalidateImageLayout = { [weak self] in
                    self?.measuredWidth = -1
                    self?.onLayoutChange?()
                }
            } else {
                let alt = reference.alt.trimmingCharacters(in: .whitespacesAndNewlines)
                previews[index].accessibilityLabel = alt.isEmpty ? "Image" : alt
            }
        }
        self.references = references
        measuredWidth = -1
    }

    private func removeLast() {
        let preview = previews.removeLast()
        (preview as? TranscriptImageTile)?.reset()
        preview.removeFromSuperview()
    }
    func reset() {
        while !previews.isEmpty { removeLast() }
        references = []; hints = []; measuredWidth = -1
    }

    override func height(for width: CGFloat) -> CGFloat {
        if measuredWidth != width {
            measuredWidth = width
            let ratios = zip(previews, hints).map { ($0 as? TranscriptImageTile)?.aspectRatio ?? $1 ?? MarkdownImageLayout.fallbackAspectRatio }
            let layout = MarkdownImageLayout.layout(aspectRatios: ratios, availableWidth: width)
            for (preview, frame) in zip(previews, layout.frames) { preview.frame = frame }
            measuredHeight = layout.height
        }
        return measuredHeight
    }
}

@MainActor private final class MarkdownImagePlaceholder: UIView {
    private static let brokenImage = UIImage(systemName: "photo.badge.exclamationmark") ?? UIImage(systemName: "exclamationmark.triangle")
    private let glyph = UIImageView(image: MarkdownImagePlaceholder.brokenImage)

    init() {
        super.init(frame: .zero)
        backgroundColor = .secondarySystemBackground
        layer.cornerRadius = 8; layer.cornerCurve = .continuous; clipsToBounds = true
        glyph.contentMode = .scaleAspectFit
        glyph.tintColor = .secondaryLabel
        glyph.isAccessibilityElement = false
        addSubview(glyph)

        isAccessibilityElement = true
        accessibilityIdentifier = "markdown-image-placeholder"
        accessibilityTraits = .image
        accessibilityValue = "Preview unavailable"
    }
    required init?(coder: NSCoder) { fatalError("Use init()") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = min(28, bounds.width, bounds.height)
        glyph.frame = CGRect(x: bounds.midX - size / 2, y: bounds.midY - size / 2, width: size, height: size)
    }
}
#endif
