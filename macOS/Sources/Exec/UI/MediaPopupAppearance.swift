import SwiftUI

/// Shared card treatment for the pairing QR code and enlarged image previews.
enum MediaPopupAppearance {
    static let actionGap: CGFloat = 12
    static var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 20) }

    @ViewBuilder static var background: some View {
        if #available(macOS 26.0, *) {
            Color.clear.glassEffect(.regular, in: shape)
        } else {
            shape.fill(.regularMaterial)
        }
    }
}
