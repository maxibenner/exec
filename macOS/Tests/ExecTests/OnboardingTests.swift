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
        let firstLaunch = ChatStartup()
        try expect(!firstLaunch.isReadyForPresentation)
        firstLaunch.presentRestoredLibrary(store)
        try expect(firstLaunch.isReadyForPresentation && firstLaunch.showsWelcome)

        try await transport.reply("/v1/providers", .array([.object([
            "id": .string("openai"), "name": .string("OpenAI"), "connected": .bool(true)
        ])]))
        try await provider.refreshConnections()
        try expect(firstLaunch.showsWelcome) // Connecting must not skip the remaining steps.
        let returningLaunch = ChatStartup()
        returningLaunch.presentRestoredLibrary(store)
        try expect(!returningLaunch.showsWelcome)

        store.showOnboardingOnLaunch = true
        let restored = ChatLibrary(provider: provider, preferences: prefs)
        defer { restored.closePresentations() }
        let replay = ChatStartup()
        replay.presentRestoredLibrary(restored)
        try expect(restored.hasConnectedProvider && replay.showsWelcome)
        try await transport.reply("/v1/providers", .array([]))
        try await provider.refreshConnections()
        try expect(!returningLaunch.showsWelcome)
    }

    func requiresConnectionAndCompletion() async throws {
        _ = NSApplication.shared
        let suite = "exec-welcome-\(UUID())"
        let prefs = UserDefaults(suiteName: suite)!
        let transport = FakeAgentTransport()
        let provider = AgentAccounts(api: AgentAPI(transport: transport))
        let store = ChatLibrary(provider: provider, preferences: prefs)
        store.showOnboardingOnLaunch = true
        let startup = ChatStartup()
        startup.presentRestoredLibrary(store)
        var chatVisible = false
        let root = MainWindowContent(startup: startup) {
            ChatWindowLayout(initiallyShowsSidebar: true) { Text("Sidebar") } detail: { Text("Chat") }
                .onAppear { chatVisible = true }
        }
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApp.accessibilityAttributeValue(enhanced)
        NSApp.accessibilitySetValue(true, forAttribute: enhanced)
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 980, height: 700),
                              styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer {
            NSApp.accessibilitySetValue(previous, forAttribute: enhanced)
            window.close(); store.closePresentations()
            prefs.removePersistentDomain(forName: suite)
        }
        func frame(_ id: String, in node: AnyObject) -> CGRect? {
            if node.accessibilityIdentifier?() == id, let rect = node.accessibilityFrame?() {
                return window.convertFromScreen(rect)
            }
            for child in node.accessibilityChildren?() ?? [] {
                if let rect = frame(id, in: child as AnyObject) { return rect }
            }
            return nil
        }
        func click(_ id: String = "welcome-next") async throws {
            guard let target = frame(id, in: host) else { throw CheckFailure(description: "Missing \(id)") }
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = NSEvent.mouseEvent(with: type, location: CGPoint(x: target.midX, y: target.midY), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)!
                window.sendEvent(event)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        try await SessionLifecycleTests.wait("welcome in the main window") {
            window.titleVisibility == .hidden && window.titlebarAppearsTransparent && frame("welcome-next", in: host) != nil
        }
        try expect(window.attachedSheet == nil && !chatVisible)
        for size in [CGSize(width: 720, height: 480), CGSize(width: 980, height: 700)] {
            window.setContentSize(size)
            try await Task.sleep(for: .milliseconds(100))
            guard let progress = frame("welcome-progress", in: host),
                  let back = frame("welcome-previous", in: host), let next = frame("welcome-next", in: host) else {
                throw CheckFailure(description: "Missing welcome controls")
            }
            try expect(abs(progress.midX - size.width / 2) < 2 && abs(back.midX + next.midX - size.width) < 4)
            try expect(progress.midY > 50 && abs(back.midY - next.midY) < 2)
        }
        for _ in 0..<4 { try await click() }
        try expect(startup.showsWelcome && !chatVisible)
        try await transport.reply("/v1/providers", .array([.object([
            "id": .string("openai"), "name": .string("OpenAI"), "connected": .bool(true)
        ])]))
        try await provider.refreshConnections()
        try await Task.sleep(for: .milliseconds(100))
        for id in ["welcome-next", "welcome-previous", "welcome-next", "welcome-next", "welcome-next"] {
            try await click(id)
            try expect(startup.showsWelcome && !chatVisible && store.showOnboardingOnLaunch)
        }
        let originalFrame = window.frame
        try await click()
        try await SessionLifecycleTests.wait("Done reveals chat") { !startup.showsWelcome && chatVisible }
        try expect(window.frame == originalFrame && window.attachedSheet == nil && window.titleVisibility == .visible)
        let reopened = ChatLibrary(provider: provider, preferences: prefs)
        defer { reopened.closePresentations() }
        try expect(!store.showOnboardingOnLaunch && !reopened.showOnboardingOnLaunch)
    }
}
