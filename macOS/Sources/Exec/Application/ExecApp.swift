import SwiftUI

@main struct ExecApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    private let initiallyHasSavedSessions = AgentService.hasSavedSessions
    private let sidebarVisibility = SidebarVisibilityPreference(preferences: .standard)
    @AppStorage(AppAppearance.preferenceKey) private var appearance = AppAppearance.system
    @State private var startup = ChatStartup()
    @StateObject private var updater = SparkleUpdater()
    @State private var windowGeometry = MainWindowGeometry()
    @State private var hasPresentedMainWindow = false
    @State private var hasStarted = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        startupWindow
            .onChange(of: appearance, initial: true) { _, mode in
                NSApp.appearance = mode.appearance
            }

        Settings {
            if let store = startup.store {
                SettingsView(store: store, canCheckForUpdates: updater.canCheckForUpdates,
                             checkForUpdates: updater.checkForUpdates)
            }
        }
        // Hide the native title on open and reopen, before the detail pane attaches.
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        .defaultSize(width: 800, height: 560)
        .windowResizability(.contentSize)
    }

    private var startupWindow: some Scene {
        // SceneBuilder has no if/else support; erase both branches through its
        // availability wrapper to keep macOS 14 support without duplicating windows.
        if #available(macOS 15.0, *) {
            // Native restoration caused a visible startup resize. Supply our saved
            // geometry during initial placement instead, before the window appears.
            return SceneBuilder.buildOptional(SceneBuilder.buildLimitedAvailability(
                chatWindow.restorationBehavior(.disabled)
                    .defaultLaunchBehavior(hasPresentedMainWindow ? .automatic : .suppressed)
                    .defaultWindowPlacement { content, context in
                        // Configure before ordering onscreen; the view's window
                        // reference can attach after the opening animation starts.
                        windowGeometry.observe(NSApp.windows.first { $0.identifier?.rawValue == "chat" })
                        guard let placement = windowGeometry.placement(
                            minimumContentSize: content.sizeThatFits(.zero),
                            defaultDisplayBounds: context.defaultDisplay.bounds) else { return WindowPlacement() }
                        return WindowPlacement(placement.position, size: placement.size)
                    }
                    .onChange(of: scenePhase, initial: true) { _, _ in
                        guard !hasStarted else { return }
                        hasStarted = true
                        start()
                    }
                    .onChange(of: startup.isReadyForPresentation, initial: true) { _, ready in
                        guard ready, !hasPresentedMainWindow else { return }
                        hasPresentedMainWindow = true
                        // A Service can be the sole reason for launch. Connect it here,
                        // without waiting for the main window's content to mount.
                        if delegate.hasPendingSelection, !startup.showsWelcome, let windows = startup.windows {
                            windows.reopenMainWindow = { openWindow(id: "chat") }
                            delegate.connect(to: windows)
                        } else {
                            openWindow(id: "chat")
                        }
                    }))
        } else {
            return SceneBuilder.buildOptional(SceneBuilder.buildLimitedAvailability(chatWindow))
        }
    }

    private var chatWindow: some Scene {
        Window("", id: "chat") {
            MainWindowContent(startup: startup) { chatContent }
                .background(WindowReference { windowGeometry.observe($0) })
                .task {
                    // macOS 14 lacks suppressed scene launch; retain its existing path.
                    if #unavailable(macOS 15.0), startup.store == nil, startup.error == nil { start() }
                }
                .onChange(of: scenePhase, initial: true) { _, phase in
                    if phase == .active { updater.checkSilentlyIfNeeded() }
                }
                .onChange(of: startup.windows.map(ObjectIdentifier.init), initial: true) { _, _ in
                    if #unavailable(macOS 15.0), delegate.hasPendingSelection, !startup.showsWelcome, startup.windows != nil {
                        NSApp.windows.first { $0.identifier?.rawValue == "chat" }?.orderOut(nil)
                    }
                    delegate.connect(to: startup.windows)
                }
        }
        .defaultSize(width: 980, height: 700)
        .commands {
            if !startup.showsWelcome { SessionCommands(store: startup.store, windows: startup.windows) }
            TranscriptCommands()
            CommandGroup(after: .help) {
                Button("Welcome to Exec…", action: showWelcome)
                    .disabled(startup.store == nil || startup.showsWelcome)
            }
        }
    }

    private var chatContent: some View {
        ChatWindowLayout(initiallyShowsSidebar: sidebarVisibility.isVisible,
                         sidebarRevealRequest: startup.windows?.sidebarRevealRequest ?? 0,
                         onSidebarVisibilityChange: { sidebarVisibility.isVisible = $0 }) {
            sidebarWithFooter {
                if let store = startup.store, let windows = startup.windows {
                    SessionSidebar(store: store, open: { windows.openSession($0) }, delete: {
                        windows.requestSessionDeletion($0.id)
                    })
                    .environment(windows)
                } else {
                    Color.clear
                }
            }
        } detail: {
            if let error = startup.error {
                VStack(spacing: 16) {
                    Text(error).textSelection(.enabled)
                    Button("Try Again", action: start)
                }
                .padding().frame(maxWidth: 480)
            } else if let store = startup.store, let windows = startup.windows {
                ChatView(store: store, windows: windows)
                    .overlay {
                        // Keep the first-frame empty state visible while the
                        // blank runner restores, without remounting ChatView.
                        if !initiallyHasSavedSessions, store.current.isRestoringSession,
                           !store.hasConversation(store.current) {
                            NoSessionsView()
                        }
                    }
            } else if !initiallyHasSavedSessions {
                NoSessionsView()
            } else {
                Color.clear
            }
        }
    }

    private func sidebarWithFooter<Sidebar: View>(@ViewBuilder sidebar: () -> Sidebar) -> some View {
        let showsUpdate = updater.notice.isVisible
        return sidebar().modifier(SidebarUpdateFooter(showsUpdate: showsUpdate) {
            if let store = startup.store, let windows = startup.windows {
                SidebarNewSessionButton(action: windows.newConversation)
                    .disabled(!store.canNavigate)
                    .padding([.top, .horizontal], SidebarLayoutMetrics.edgeInset)
                    .padding(.bottom, showsUpdate ? 0 : SidebarLayoutMetrics.edgeInset)
            }
        } banner: {
            UpdateBadge(canCheckForUpdates: updater.canCheckForUpdates,
                        update: updater.checkForUpdates, dismiss: updater.notice.dismiss)
        })
    }

    private func showWelcome() {
        startup.showsWelcome = true
        openWindow(id: "chat")
    }

    private func start() {
        delegate.shutdownBackend = { await startup.shutdown() }
        startup.start()
    }
}
