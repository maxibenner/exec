import SwiftUI

@MainActor struct MediaPopupHitTestingTests {
    private struct Item: Identifiable { let id = UUID() }

    // Distinct native views let us identify exactly where AppKit would send a click.
    private struct Target: NSViewRepresentable {
        let view: NSView
        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ view: NSView, context: Context) {}
    }

    func dismissalImmediatelyReleasesPane() throws {
        _ = NSApplication.shared
        let pane = NSView(), card = NSView()
        func root(_ item: Item?) -> some View {
            Target(view: pane).mediaPopup(item: { item }, dismiss: {}) { _, _ in
                Target(view: card).frame(width: 80, height: 80)
            }
            .frame(width: 320, height: 240)
        }
        let host = NSHostingView(rootView: root(Item()))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        let backdropPoint = CGPoint(x: 24, y: 24), cardPoint = CGPoint(x: host.bounds.midX, y: host.bounds.midY)
        try expect(host.hitTest(backdropPoint) != nil && host.hitTest(backdropPoint) !== pane)
        try expect(host.hitTest(cardPoint) === card)

        host.rootView = root(nil)
        host.layoutSubtreeIfNeeded() // First dismissal layout; do not wait for the removal transition.
        try expect(host.hitTest(backdropPoint) === pane)
        try expect(host.hitTest(cardPoint) === pane)
    }
}
