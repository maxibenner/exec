import CoreGraphics

/// Shared geometry for managed images in a transcript paragraph.
public enum MarkdownImageLayout {
    public static let previewHeight: CGFloat = 160
    public static let spacing: CGFloat = 8
    public static let fallbackAspectRatio: CGFloat = 4.0 / 3.0

    /// Frames have a fixed height; clients aspect-fit the image inside each frame.
    /// Invalid ratios use the fallback ratio. An unusable width yields an empty layout.
    public static func layout(aspectRatios: [CGFloat], availableWidth: CGFloat) -> (frames: [CGRect], height: CGFloat) {
        guard availableWidth.isFinite, availableWidth > 0, !aspectRatios.isEmpty else { return ([], 0) }
        var frames: [CGRect] = []
        frames.reserveCapacity(aspectRatios.count)
        var rowEnd: CGFloat = 0
        var y: CGFloat = 0
        for ratio in aspectRatios {
            let ratio = ratio.isFinite && ratio > 0 ? ratio : fallbackAspectRatio
            let width = min(availableWidth, previewHeight * ratio)
            var x: CGFloat = 0
            if rowEnd > 0 {
                let next = rowEnd + spacing
                // Keep the gap and wrap full-width frames even if rounding erases a small sum.
                if next > rowEnd, next < availableWidth, width < availableWidth, next + width <= availableWidth {
                    x = next
                } else {
                    y += previewHeight + spacing
                }
            }
            frames.append(CGRect(x: x, y: y, width: width, height: previewHeight))
            rowEnd = x + width
        }
        return (frames, y + previewHeight)
    }
}
