import AppKit
import SwiftUI

@MainActor struct OnboardingTests {
    func launchWaitsForProviderStateAndChecksOnlyOnce() async throws {
        let suite = "exec-welcome-launch-\(UUID())"
        let prefs = UserDefaults(suiteName: suite)!
        let transport = FakeAgentTransport()
        let provider = AgentAccounts(api: AgentAPI(transport: transport))
        let store = ChatLibrary(provider: provider, preferences: prefs)
        defer { store.closePresentations(); prefs.removePersistentDomain(forName: suite) }
        var firstLaunch = WelcomeOnLaunch()
        try expect(!firstLaunch.shouldPresent(for: nil))
        try expect(firstLaunch.shouldPresent(for: store))
        try expect(!firstLaunch.shouldPresent(for: store))

        try await transport.reply("/v1/providers", .array([.object([
            "id": .string("openai"), "name": .string("OpenAI"), "connected": .bool(true)
        ])]))
        try await provider.refreshConnections()
        var returningLaunch = WelcomeOnLaunch()
        try expect(!returningLaunch.shouldPresent(for: store))
        try await transport.reply("/v1/providers", .array([]))
        try await provider.refreshConnections()
        try expect(!returningLaunch.shouldPresent(for: store))
    }

    func requiresConnectionButDoesNotBlockClosing() async throws {
        _ = NSApplication.shared
        let suite = "exec-welcome-\(UUID())"
        let prefs = UserDefaults(suiteName: suite)!
        let transport = FakeAgentTransport()
        let provider = AgentAccounts(api: AgentAPI(transport: transport))
        let store = ChatLibrary(provider: provider, preferences: prefs)
        let welcome = OnboardingWindow()
        defer {
            welcome.window?.close(); store.closePresentations()
            prefs.removePersistentDomain(forName: suite)
        }
        welcome.show(store: store)
        guard let first = welcome.window else { throw CheckFailure(description: "Missing welcome window") }
        try expect(!first.isSheet && NSApp.modalWindow == nil)
        first.performClose(nil)
        try expect(welcome.window == nil)

        welcome.show(store: store)
        guard let window = welcome.window else { throw CheckFailure(description: "Cannot reopen welcome") }
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        try await Task.sleep(for: .milliseconds(100))
        func click(_ x: CGFloat) async throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 27), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)!
                window.sendEvent(event)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        let next = window.frame.width - 48, previous = next - 72
        for _ in 0..<3 { try await click(next) }
        try expect(welcome.window === window) // Without a provider, Next must not reach Done.
        try await transport.reply("/v1/providers", .array([.object([
            "id": .string("openai"), "name": .string("OpenAI"), "connected": .bool(true)
        ])]))
        try await provider.refreshConnections()
        try await Task.sleep(for: .milliseconds(100))
        for x in [next, previous, next, next] {
            try await click(x)
            try expect(welcome.window === window)
        }
        try await click(next)
        try await SessionLifecycleTests.wait("Done closes welcome") { welcome.window == nil }
    }
}
