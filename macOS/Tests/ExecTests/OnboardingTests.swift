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

    func requiresConnectionAndCompletion() async throws {
        _ = NSApplication.shared
        let suite = "exec-welcome-\(UUID())"
        let prefs = UserDefaults(suiteName: suite)!
        let transport = FakeAgentTransport()
        let provider = AgentAccounts(api: AgentAPI(transport: transport))
        let store = ChatLibrary(provider: provider, preferences: prefs)
        var finished = false
        let host = WelcomeTestHost(store: store) { finished = true }
        let window = NSWindow(contentViewController: NSHostingController(rootView: host))
        window.isReleasedWhenClosed = false
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        window.orderFront(nil)
        defer {
            window.close(); store.closePresentations()
            prefs.removePersistentDomain(forName: suite)
        }
        try await SessionLifecycleTests.wait("welcome attaches to main window") { window.attachedSheet != nil }
        guard let sheet = window.attachedSheet else { throw CheckFailure(description: "Missing welcome sheet") }
        try expect(window.isVisible && sheet.sheetParent === window)
        sheet.cancelOperation(nil)
        try await Task.sleep(for: .milliseconds(100))
        try expect(window.attachedSheet === sheet && !finished)
        func click(_ x: CGFloat) async throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 27), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)!
                sheet.sendEvent(event)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        let next = sheet.frame.width - 48, previous = next - 72
        for _ in 0..<4 { try await click(next) }
        try expect(!finished) // Without a provider, Next must not reach Done.
        try await transport.reply("/v1/providers", .array([.object([
            "id": .string("openai"), "name": .string("OpenAI"), "connected": .bool(true)
        ])]))
        try await provider.refreshConnections()
        try await Task.sleep(for: .milliseconds(100))
        for x in [next, previous, next, next, next] {
            try await click(x)
            try expect(!finished)
        }
        try await click(next)
        try await SessionLifecycleTests.wait("Done finishes welcome") { finished && window.attachedSheet == nil }
    }
}

struct WelcomeTestHost: View {
    let store: ChatLibrary
    let finished: () -> Void
    @State private var presented = true

    var body: some View {
        Color.clear.frame(width: 720, height: 600)
            .onboardingSheet(store: store, isPresented: $presented)
            .onChange(of: presented) { _, value in if !value { finished() } }
    }
}
