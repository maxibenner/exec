import AppKit
import SwiftUI

@MainActor struct QuitLifecycleTests {
    /// Exercise AppKit itself, not just direct delegate calls. This subprocess
    /// owns no helper, profile, credentials or user windows.
    func commandQuitAwaitsShutdown() async throws {
        for arguments in [[], ["--run-loop"], ["--onboarding"]] {
            let process = Process()
            process.executableURL = Bundle.main.executableURL
            process.arguments = ["--quit-appkit"] + arguments
            process.environment = ["PATH": "/usr/bin:/bin"]
            process.standardInput = FileHandle.nullDevice
            try process.run()
            let status = await Task.detached {
                process.waitUntilExit()
                return process.terminationStatus
            }.value
            guard status == 0 else { throw CheckFailure(description: "Quit probe \(arguments) exited \(status)") }
        }
    }

    static func runAppKitProbe() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let delegate = QuitProbeDelegate()
        app.delegate = delegate
        let menu = NSMenu()
        let item = NSMenuItem()
        let applicationMenu = NSMenu()
        let quit = NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = app
        applicationMenu.addItem(quit)
        item.submenu = applicationMenu
        menu.addItem(item)
        app.mainMenu = menu
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
            FileHandle.standardError.write(Data("FAIL isolated Command-Q: async termination stalled\n".utf8))
            exit(1)
        }
        let requestQuit: @MainActor @Sendable () -> Void = {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil,
                characters: "q", charactersIgnoringModifiers: "q", isARepeat: false, keyCode: 12),
                  menu.performKeyEquivalent(with: event) else { exit(1) }
        }
        var welcome: NSWindow?
        if CommandLine.arguments.contains("--onboarding") {
            let suite = "exec-quit-welcome-\(UUID())"
            let provider = AgentAccounts(api: AgentAPI(transport: FakeAgentTransport()))
            let store = ChatLibrary(provider: provider, preferences: UserDefaults(suiteName: suite)!)
            delegate.tested.store = store
            var quitRequested = false
            let host = WelcomeTestHost(store: store) {
                // AppKit may tear down the sheet during termination, but it must still be attached at Quit.
                if !quitRequested { exit(2) }
            }
            let window = NSWindow(contentViewController: NSHostingController(rootView: host))
            window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
            window.orderFront(nil)
            window.contentView?.layoutSubtreeIfNeeded()
            welcome = window
            Task { @MainActor in
                try await SessionLifecycleTests.wait("welcome sheet before Command-Q") { window.attachedSheet != nil }
                guard window.isVisible, let sheet = window.attachedSheet, sheet.sheetParent === window,
                      !sheet.preventsApplicationTerminationWhenModal else { exit(3) }
                quitRequested = true
                requestQuit()
            }
        } else if CommandLine.arguments.contains("--run-loop") {
            RunLoop.main.perform(inModes: [.default]) { MainActor.assumeIsolated { requestQuit() } }
        } else {
            // This caller must unwind before main-actor cleanup can run.
            DispatchQueue.main.async { requestQuit() }
        }
        withExtendedLifetime((delegate, welcome)) { app.run() }
    }
}

@MainActor private final class QuitProbeDelegate: NSObject, NSApplicationDelegate {
    let tested = AppDelegate()
    private var shutdowns = 0
    private var settled = false

    override init() {
        super.init()
        tested.shutdownBackend = { [self] in
            shutdowns += 1
            NSApplication.shared.terminate(nil) // A repeated request must not restart cleanup.
            try? await Task.sleep(for: .milliseconds(100))
            settled = true
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        tested.applicationShouldTerminate(sender)
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard settled, shutdowns == 1 else {
            FileHandle.standardError.write(Data("FAIL isolated Command-Q: quit before shutdown settled\n".utf8))
            exit(1)
        }
    }
}
