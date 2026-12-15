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

    var body: some Scene {
        Window("Folder Preview", id: "chat") {
            Group {
                if demo.ready { PreviewWindow(demo: demo) }
                else if let problem = demo.problem { Text(problem).textSelection(.enabled) }
                else { ProgressView() }
            }
            .task {
                guard !demo.ready else { return }
                do { try await demo.load() }
                catch { demo.problem = error.localizedDescription }
            }
        }
        .defaultSize(width: 980, height: 700)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.presented)
        .commands {
            SessionCommands(organizer: demo.organizer, store: demo.store, windows: demo.windows)
            CommandGroup(after: .newItem) {
                Button("Create Folder…") { demo.organizer.newFolder() }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
            }
        }
    }
}

@MainActor @Observable final class PreviewDemo {
    let store: ChatLibrary
    let windows: SessionWindows
    let organizer: Organizer
    let accounts: AgentAccounts
    let first: UUID
    var ready = false
    var problem: String?

    init(preferences: UserDefaults = .standard) {
        let samples = Samples()
        first = samples.sessions[0].id
        organizer = Organizer(samples)
        preferences.set(try? JSONEncoder().encode([ChatModel(id: "deepseek/preview", name: "Preview")]), forKey: "chat.modelCatalog")
        accounts = AgentAccounts(api: AgentAPI(transport: PreviewTransport(samples)))
        store = ChatLibrary(provider: accounts, preferences: preferences)
        windows = SessionWindows(library: store)
        store.deletionNeighbor = { [organizer] library, id in
            organizer.outline(SidebarSessionGroup.snapshot(library)).selectionAfterDeleting(id)
        }
    }

    func load() async throws {
        try await accounts.refreshConnections()
        try await store.current.loadSession(first)
        try await store.refreshSharedState()
        ready = true
    }
}

private struct PreviewWindow: View {
    let demo: PreviewDemo
    private var store: ChatLibrary { demo.store }
    private var windows: SessionWindows { demo.windows }
    private var organizer: Organizer { demo.organizer }
    private var selectedRoot: UUID? {
        guard let id = store.sidebarSelectionID else { return nil }
        return store.sessionList.first(where: { $0.id == id })?.parent?.sessionId ?? id
    }

    var body: some View {
        @Bindable var model = organizer
        ChatWindowLayout(initiallyShowsSidebar: true, sidebarRevealRequest: windows.sidebarRevealRequest) {
            SessionSidebar(store: store, open: windows.openSession, delete: { windows.requestSessionDeletion($0.id) })
                .modifier(SidebarUpdateFooter(showsUpdate: false) {
                    SidebarNewSessionButton(action: windows.newConversation)
                        .disabled(!store.canNavigate)
                        .padding(SidebarLayoutMetrics.edgeInset)
                } banner: { EmptyView() })
                .onChange(of: selectedRoot) { _, id in
                    if let id { organizer.reveal(id) }
                }
                .contentShape(Rectangle())
                .contextMenu { Button("Create Folder…") { organizer.newFolder() } }
        } detail: {
            ChatView(store: store, windows: windows)
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            if let selectedRoot { Destinations(root: selectedRoot) }
                            Divider()
                            Button("Reset Folders") { organizer.reset() }
                        } label: { Label("Move to Folder", systemImage: "folder") }
                        .help("Move to Folder")
                    }
                }
        }
        .sheet(item: $model.editing) { FolderEditor(folder: $0.folder, session: $0.session) }
        .sheet(isPresented: Binding(get: { organizer.moving != nil }, set: { if !$0 { organizer.moving = nil } })) {
            if let root = organizer.moving {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Move to Folder").font(.headline)
                    ScrollView { VStack(alignment: .leading, spacing: 10) { Destinations(root: root) }.frame(maxWidth: .infinity, alignment: .leading) }
                        .buttonStyle(.plain).frame(height: 180)
                    HStack { Spacer(); Button("Cancel") { organizer.moving = nil }.keyboardShortcut(.cancelAction) }
                }.padding(20).frame(width: 300)
            }
        }
        .environment(organizer)
        .environment(windows)
    }
}

private struct Destinations: View {
    @Environment(Organizer.self) var organizer
    let root: UUID

    var body: some View {
        ForEach(organizer.folders) { folder in
            Button(folder.name, systemImage: organizer.membership[root] == folder.id ? "checkmark" : "folder") {
                organizer.move(root, to: folder.id)
            }
        }
        Button("Top Level", systemImage: organizer.membership[root] == nil ? "checkmark" : "tray") {
            organizer.move(root, to: nil)
        }
    }
}
