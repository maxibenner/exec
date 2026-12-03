import AppKit
import SwiftUI

enum AppColors {
    // Fixed iMessage blue in sRGB, independent of appearance and system accent.
    static let nativeBlue = NSColor(srgbRed: 0, green: 122.0 / 255.0, blue: 1, alpha: 1)
    static let blue = Color(nsColor: nativeBlue)
    static var nativeSystemAccent: NSColor { .controlAccentColor }
    static var systemAccent: Color { Color(nsColor: nativeSystemAccent) }

    // Match SwiftUI’s plain button when the native surface cannot itself be a Button.
    static let plainButtonPressedOpacity = 0.75

    static let subduedRed = Color.red.opacity(0.22)
    static let unavailableRed = Color.red
}
