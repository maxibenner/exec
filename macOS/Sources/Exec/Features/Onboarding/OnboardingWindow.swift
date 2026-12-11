import SwiftUI

/// A regular, closable window keeps the main window and the app's Quit command available.
@MainActor final class OnboardingWindow: NSObject, NSWindowDelegate {
    private(set) var window: NSWindow?

    func show(store: ChatLibrary) {
        if let window {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let window = NSWindow(contentViewController: NSHostingController(rootView:
            OnboardingView(store: store) { [weak self] in self?.window?.performClose(nil) }))
        window.styleMask = [.titled, .closable]
        window.title = "Welcome to Exec"
        window.tabbingMode = .disallowed
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        window.delegate = self
        self.window = window
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
    }
}
