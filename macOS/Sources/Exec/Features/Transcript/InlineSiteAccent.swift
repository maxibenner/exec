import AppKit
import WebKit

/// Shared by the transcript and the one-shot HTML inspector. WebKit accepts
/// AccentColor but may resolve it to blue instead of the user's chosen color.
@MainActor enum InlineSiteAccent {
    static func script(for localURL: URL) -> WKUserScript? {
        guard localURL.scheme == "http", localURL.host == "127.0.0.1", let port = localURL.port,
              let color = NSColor.controlAccentColor.usingColorSpace(.sRGB) else { return nil }
        let rgb = [color.redComponent, color.greenComponent, color.blueComponent]
            .map { String(Int(($0 * 255).rounded())) }.joined(separator: ", ")
        // A preview can navigate off-site. Check inside the isolated world on
        // every document and live update, not just before starting the load.
        let source = """
            if (location.origin === 'http://127.0.0.1:\(port)') {
                document.documentElement?.style.setProperty('--exec-native-accent', 'rgb(\(rgb))');
            }
            """
        return WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient)
    }
}
