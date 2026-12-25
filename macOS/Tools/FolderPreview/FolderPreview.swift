import SwiftUI

@main enum PreviewLauncher {
    @MainActor static func main() {
        guard CommandLine.arguments.contains("--check-folders") else { FolderPreview.main(); return }
        // Checks must run even when another preview owns the foreground window.
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            let suite = "folder-preview-check-\(UUID())"
            let preferences = UserDefaults(suiteName: suite)!
            let demo = PreviewDemo(preferences: preferences)
            do {
                try await demo.load()
                try await demo.checkFolders()
                preferences.removePersistentDomain(forName: suite)
                print("PASS: native outline, drop feedback, folder deletion and session navigation")
                exit(0)
            } catch {
                preferences.removePersistentDomain(forName: suite)
                print(error)
                exit(1)
            }
        }
        app.run()
    }
}

struct FolderPreview: App {
    @State private var demo = PreviewDemo()
    private let title = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Folder Preview"

    var body: some Scene {
        Window(title, id: "chat") {
            Group {
                if demo.ready { PreviewWindow(demo: demo) }
                else if let problem = demo.problem { Text(problem).textSelection(.enabled) }
                else { ProgressView() }
            }
            .task {
                guard !demo.ready else { return }
                do {
                    try await demo.load()
                    #if BLUE_SELECTION_PREVIEW
                    // Leave one session in the last folder for checking collapse motion.
                    let folders = demo.organizer.folders
                    demo.organizer.setExpanded(false, for: folders[0].id)
                    demo.organizer.move(folders[2].sessions[1], to: folders[0].id)
                    demo.organizer.setExpanded(true, for: folders[2].id)
                    #endif
                } catch { demo.problem = error.localizedDescription }
            }
        }
        .defaultSize(width: 980, height: 700)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.presented)
        .commands {
            SessionCommands(store: demo.store, windows: demo.windows)
        }
    }
}

@MainActor @Observable final class PreviewDemo {
    let store: ChatLibrary
    let windows: SessionWindows
    var organizer: Organizer { store.organizer }
    let accounts: AgentAccounts
    let first: UUID
    var ready = false
    var problem: String?

    init(preferences: UserDefaults = .standard) {
        let samples = Samples()
        first = samples.sessions[0].id
        preferences.set(try? JSONEncoder().encode([ChatModel(id: "deepseek/preview", name: "Preview")]), forKey: "chat.modelCatalog")
        accounts = AgentAccounts(api: AgentAPI(transport: PreviewTransport(samples)))
        store = ChatLibrary(provider: accounts, preferences: preferences)
        windows = SessionWindows(library: store)
    }

    func load() async throws {
        try await accounts.refreshConnections()
        try await store.current.loadSession(first)
        try await store.refreshSharedState()
        let tree = store.sidebarTree
        let loose = tree.roots.filter { tree.sessions[$0] != nil }
        let order = organizer.folders.enumerated().flatMap { index, folder in [folder.id] + loose.dropFirst(index).prefix(1) }
        organizer.install(organizer.folders, order: order)
        organizer.setExpanded(true, for: organizer.folders[0].id)
        ready = true
    }
}

private struct PreviewWindow: View {
    let demo: PreviewDemo
    private var store: ChatLibrary { demo.store }
    private var windows: SessionWindows { demo.windows }
    var body: some View {
        ChatWindowLayout(initiallyShowsSidebar: true, sidebarRevealRequest: windows.sidebarRevealRequest) {
            SessionSidebar(store: store, open: windows.openSession, delete: { windows.requestSessionDeletion($0.id) })
                .modifier(SidebarUpdateFooter(showsUpdate: false) {
                    SidebarNewSessionButton(action: windows.newConversation)
                        .disabled(!store.canNavigate)
                        .padding(SidebarLayoutMetrics.edgeInset)
                } banner: { EmptyView() })
        } detail: {
            ChatView(store: store, windows: windows)
        }
        .environment(windows)
    }
}
