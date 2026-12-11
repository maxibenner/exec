import AppKit
import SwiftUI

@MainActor struct OnboardingTests {
    func navigatesWithoutConnectingAndKeepsStartupChoice() async throws {
        _ = NSApplication.shared
        let suite = "exec-welcome-\(UUID())"
        let prefs = UserDefaults(suiteName: suite)!
        let store = ChatLibrary(provider: AgentAccounts(api: AgentAPI(transport: FakeAgentTransport())), preferences: prefs)
        let startup = Binding(get: { prefs.object(forKey: "startup") as? Bool ?? true },
                              set: { prefs.set($0, forKey: "startup") })
        var dismissed = false
        let root = WelcomeHost(store: store, startup: startup) { dismissed = true }
        let window = NSWindow(contentViewController: NSHostingController(rootView: root))
        window.isReleasedWhenClosed = false
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        window.orderFront(nil)
        defer {
            window.close(); store.closePresentations()
            prefs.removePersistentDomain(forName: suite)
        }
        try await SessionLifecycleTests.wait("welcome sheet") { window.attachedSheet != nil }
        guard let sheet = window.attachedSheet else { throw CheckFailure(description: "Missing welcome sheet") }
        // Deliver events to this synthetic sheet only, never the active desktop window.
        func click(_ x: CGFloat) async throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 27), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)!
                sheet.sendEvent(event)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        try await click(32) // Show on startup
        try expect(!startup.wrappedValue)
        let next = sheet.frame.width - 48, previous = next - 72
        for x in [next, previous, next, next] {
            try await click(x)
            try expect(!dismissed)
        }
        try await click(next) // Done on the third page.
        try await SessionLifecycleTests.wait("Done dismisses welcome") { dismissed }
        try expect(!startup.wrappedValue && !store.hasConnectedProvider)
    }
}

private struct WelcomeHost: View {
    let store: ChatLibrary
    let startup: Binding<Bool>
    let didDismiss: () -> Void
    @State private var presented = true

    var body: some View {
        Color.clear.frame(width: 720, height: 600)
            .sheet(isPresented: $presented, onDismiss: didDismiss) {
                OnboardingView(store: store, showOnStartup: startup)
            }
    }
}
