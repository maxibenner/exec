#if os(macOS)
import AppKit

public enum TranscriptPalette {
    /// Shared by deleted diff text and failed tool headers.
    public static let removalBackground = NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
            return NSColor(srgbRed: 0xF8 / 255.0, green: 0x51 / 255.0, blue: 0x49 / 255.0, alpha: 0.40)
        }
        return NSColor(srgbRed: 1, green: 0xCE / 255.0, blue: 0xCB / 255.0, alpha: 1)
    }
}
#endif
