#if canImport(UIKit)
import UIKit

@MainActor final class MarkdownImagePart: MarkdownPartView {
    private var placeholders: [MarkdownImagePlaceholder] = []
    private var ratios: [CGFloat] = []

    func update(_ references: [MarkdownImageReference], aspectRatios: [UUID: CGFloat]) {
        let nextRatios = references.map { reference in
            if case .asset(let id) = reference.source, let ratio = aspectRatios[id] { return ratio }
            return MarkdownImageLayout.fallbackAspectRatio
        }
        if ratios != nextRatios {
            ratios = nextRatios
            measuredWidth = -1
        }
        while placeholders.count > references.count { placeholders.removeLast().removeFromSuperview() }
        while placeholders.count < references.count {
            let placeholder = MarkdownImagePlaceholder()
            addSubview(placeholder); placeholders.append(placeholder)
        }
        for (placeholder, reference) in zip(placeholders, references) {
            let alt = reference.alt.trimmingCharacters(in: .whitespacesAndNewlines)
            placeholder.accessibilityLabel = alt.isEmpty ? "Image" : alt
        }
    }

    override func height(for width: CGFloat) -> CGFloat {
        if measuredWidth != width {
            measuredWidth = width
            let layout = MarkdownImageLayout.layout(aspectRatios: ratios, availableWidth: width)
            for (placeholder, frame) in zip(placeholders, layout.frames) { placeholder.frame = frame }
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
