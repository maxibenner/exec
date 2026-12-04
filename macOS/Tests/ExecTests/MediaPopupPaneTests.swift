import AppKit
import SwiftUI

/// Foreground event lane. No session data, screenshots or external requests.
@MainActor struct MediaPopupPaneTests {
    private struct Editor: NSViewRepresentable {
        let editor: NSTextView
        func makeNSView(context: Context) -> NSTextView { editor }
        func updateNSView(_ view: NSTextView, context: Context) {
            // Match ComposerTextInput: a disabled detail must not offer its editor
            // to SwiftUI when the split view reconciles native focus on reopen.
            view.isEditable = context.environment.isEnabled
            view.isSelectable = context.environment.isEnabled
        }
    }

    func previewStaysInDetail() async throws {
        let state = TranscriptState(), editor = NSTextView()
        var sidebarClicks = 0
        let layout = ChatWindowLayout(initiallyShowsSidebar: true) {
            Button { sidebarClicks += 1 } label: {
                Text("Sidebar action").frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } detail: {
            VStack(spacing: 0) {
                TranscriptView(messages: [], state: state)
                Editor(editor: editor).frame(height: 60)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .transcriptMediaOverlay(state: state)
        }
        let window = NSWindow(contentViewController: NSHostingController(rootView: layout))
        window.toolbar = NSToolbar(identifier: "PaneFixture")
        window.setContentSize(.init(width: 940, height: 600))
        window.center(); window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        defer { window.orderOut(nil); window.contentView = nil }
        try await wait("mounted detail") { state.scrollView?.window === window && window.isKeyWindow }
        try expect(window.makeFirstResponder(editor))

        let image = ChatImagePreview(image: NSImage(size: .init(width: 400, height: 225)), label: "Fixture",
                                     data: Data(), filename: "fixture.png")
        func pane() -> CGRect? { state.scrollView?.cursorExclusionsInWindow.last }
        state.showImage(image)
        try await wait("presented detail") { pane() != nil && window.firstResponder !== editor }
        try await Task.sleep(for: .milliseconds(250))
        guard let bounds = pane() else { throw CheckFailure(description: "Missing preview bounds") }
        try expect(window.attachedSheet == nil && NSApp.modalWindow == nil)
        try expect(bounds.minX >= 195 && bounds.width < window.contentLayoutRect.width - 190)
        try expect(abs(bounds.maxX - window.contentLayoutRect.maxX) <= 1)
        try expect(abs(bounds.maxY - window.contentLayoutRect.maxY) <= 1) // Below the native header/Tools.

        // A click in the sidebar must reach the sidebar, not the backdrop.
        click(window, at: CGPoint(x: bounds.minX / 2, y: window.contentLayoutRect.midY))
        try await wait("sidebar remains interactive") { sidebarClicks == 1 }
        try expect(state.preview != nil)
        click(window, at: .init(x: bounds.minX + 16, y: bounds.minY + 32))
        try await wait("backdrop dismissal") { state.preview == nil && pane() == nil }
        try await wait("preview restores editor") { window.firstResponder === editor }

        state.showImage(image)
        try await wait("reopened preview covers detail and excludes editor focus") {
            pane() == bounds && !editor.isEditable && window.firstResponder !== editor
        }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            let escape = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0,
                                          windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
                                          charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
            NSApp.postEvent(escape, atStart: false)
        }
        try await wait("Escape dismissal") { state.preview == nil && window.firstResponder === editor }
    }

    private func wait(_ description: String, until condition: () -> Bool) async throws {
        for _ in 0..<150 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw CheckFailure(description: "Timed out: \(description)")
    }

    private func click(_ window: NSWindow, at point: CGPoint) {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
            NSApp.postEvent(event, atStart: false)
        }
    }
}
