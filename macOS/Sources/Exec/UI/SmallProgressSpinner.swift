import AppKit

/// The native indeterminate spinner shared by sidebar rows and image tiles.
@MainActor final class SmallProgressSpinner: NSProgressIndicator {
    static let diameter: CGFloat = 16

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        style = .spinning
        controlSize = .small
        isIndeterminate = true
        isDisplayedWhenStopped = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // Loading decorations must not intercept text selection or sidebar clicks.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
