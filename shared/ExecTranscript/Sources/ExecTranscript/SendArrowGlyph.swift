#if canImport(UIKit)
import SwiftUI

/// The composer and transcript use the same arrow, independent of button style.
public struct SendArrowGlyph: View {
    public init() {}

    public var body: some View {
        Image(systemName: "arrow.up")
            .font(.body.weight(.semibold))
            .imageScale(.medium)
    }
}
#endif
