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
        // A provider on its own, including one set up before onboarding existed, isn't completion.
        let restored = ChatLibrary(provider: provider, preferences: prefs)
        defer { restored.closePresentations() }
        let interrupted = ChatStartup()
        interrupted.presentRestoredLibrary(restored)
        try expect(restored.hasConnectedProvider && interrupted.showsWelcome)
        try expect(restored.completeOnboarding())
        let returningLaunch = ChatStartup()
        returningLaunch.presentRestoredLibrary(store)
        try expect(!returningLaunch.showsWelcome)
        try await transport.reply("/v1/providers", .array([]))
        try await provider.refreshConnections()
        try expect(!returningLaunch.showsWelcome) // Don't interrupt an already open chat.
        let disconnected = ChatStartup()
        disconnected.presentRestoredLibrary(store)
        try expect(disconnected.showsWelcome && !store.isOnboarded)
    }

    func requiresConnectionAndCompletion() async throws {
        _ = NSApplication.shared
        let suite = "exec-welcome-\(UUID())"
        let prefs = UserDefaults(suiteName: suite)!
        let transport = FakeAgentTransport()
        let provider = AgentAccounts(api: AgentAPI(transport: transport))
        let store = ChatLibrary(provider: provider, preferences: prefs)
        try expect(!store.completeOnboarding())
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
            try expect(progress.maxX < back.minX && back.maxX < next.minX)
            try expect(abs(progress.minX + next.maxX - size.width) < 4)
            try expect(progress.midY > 50 && abs(back.midY - next.midY) < 2)
        }
        for _ in 0..<4 { try await click() }
        try expect(startup.showsWelcome && !chatVisible)
        try await transport.reply("/v1/providers", .array([.object([
            "id": .string("openai"), "name": .string("OpenAI"), "connected": .bool(true)
        ])]))
        try await provider.refreshConnections()
        try await Task.sleep(for: .milliseconds(100))
        var config = AgentLibraryConfiguration()
        var permissions = store.defaultPermissions
        permissions[.editFiles] = .off
        config.defaultDisabledTools = permissions.disabled.sorted()
        config.defaultAskTools = permissions.ask.sorted()
        try await transport.reply("/v1/library", try JSONDecoder().decode(AgentJSON.self, from: JSONEncoder().encode(config)))
        try await click()
        for capability in ToolCapability.allCases {
            try expect(frame("permission-\(capability.rawValue)", in: host) != nil)
        }
        store.setDefaultPermissions(permissions)
        for id in ["welcome-previous", "welcome-next", "welcome-next", "welcome-next"] {
            try await click(id)
            try expect(startup.showsWelcome && !chatVisible && !store.isOnboarded)
        }
        let originalFrame = window.frame
        try await click()
        try await SessionLifecycleTests.wait("Done reveals chat") { !startup.showsWelcome && chatVisible }
        try expect(window.frame == originalFrame && window.attachedSheet == nil && window.titleVisibility == .visible)
        let reopened = ChatLibrary(provider: provider, preferences: prefs)
        defer { reopened.closePresentations() }
        try expect(store.isOnboarded && reopened.isOnboarded)
        try expect(store.defaultPermissions == permissions && store.current.permissions == permissions)
    }
}
