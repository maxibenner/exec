import AppKit
import SwiftUI
import WebKit

/// Same scene and snapshot projection as the native composer probe. No ExecApp,
/// AgentService, updater, restore-from-disk, remote client or tool execution.
@MainActor private final class ArtFixture {
    static let title = "Dating Zünd’s Oak Forest"
    let library: ChatLibrary
    let windows: SessionWindows

    init() async throws {
        let run = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let workspace = run.appendingPathComponent("Museum notes", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let prefs = UserDefaults(suiteName: "local.exec.art-preview.\(UUID())")!
        let model = ChatModel(id: "openai/gpt-5.4", name: "GPT-5.4")
        prefs.register(defaults: ["chat.modelCatalog": try JSONEncoder().encode([model])])
        let transport = FakeAgentTransport()
        let accounts = AgentAccounts(api: AgentAPI(transport: transport), openBrowser: { _ in false })
        try await transport.reply("/v1/providers", .array([.object(["id": .string("openai"), "name": .string("OpenAI"), "connected": .bool(true)])]))
        try await accounts.refreshConnections()
        library = ChatLibrary(provider: accounts, preferences: prefs)
        windows = SessionWindows(library: library)

        let luzern = "https://www.kunstmuseumluzern.ch/en/collection/collection-catalogue-online/?werke-detail=2053"
        let zurich = "https://collection.kunsthaus.ch/multimedia/0/3410-de.pdf"
        let pairs = [
            (Self.title, "I’ve seen Zünd’s Oak Forest dated both 1859 and 1882. Which date belongs on the label?",
             "It depends on the canvas. [Kunstmuseum Luzern](\(luzern)) dates its *Eichwald* from “8. Aug 59,” written on the stretcher. [Kunsthaus Zürich](\(zurich)) dates its larger *Eichenwald* to 1881–1882. If the credit line says “Inv. 437,” use the Zürich date."),
            ("Reading a museum label", "What does an inventory number tell me?", "It identifies an object within one collection. Copy the museum name with the number so someone else can find the same record."),
            ("Notes on an etching", "What should I look for at the edge of this print?", "Look for a shallow rectangular indentation. The plate can leave that mark when the paper passes through the press."),
            ("A landscape bibliography", "How should I organise the references?", "Separate collection entries from exhibition catalogues. Note the object number for each entry and the page number for each catalogue reference."),
            ("Comparing two studies", "How do I keep my observations separate from the catalogue’s?", "Keep two columns: what you can point to in the image, and what the catalogue documents. Put a source next to each entry in the second column.")
        ]
        func id(_ number: Int) -> AgentJSON { .string(String(format: "00000000-0000-4000-8000-%012d", number)) }
        func message(_ number: Int, _ role: String, _ text: String) -> AgentJSON {
            .object(["id": id(number), "role": .string(role), "text": .string(text), "status": .string("completed")])
        }
        let htmlFile = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("oak-forest.html")
        let html = try String(contentsOf: htmlFile, encoding: .utf8)
        let revision: AgentJSON = .string(FilePublication.digest(Data(html.utf8)))
        let summary: AgentJSON = .string("Two collection records for Zünd’s oak forest paintings, with an illustrative landscape key.")
        let name: AgentJSON = .string("oak-forest.html")
        let call: AgentJSON = .object(["id": .string("records"), "name": .string("show_file"), "arguments": .object([
            "path": name, "title": .string("Oak forest collection records"), "summary": summary, "preferred_height": .number(220), "revision": revision])])
        // Completed fixture calls exercise the same collapsed history row as a live turn.
        let reads: [(String, String, String)] = [
            ("lucerne", "lucerne-record.md", "Eichwald, 1859. Kunstmuseum Luzern, M 87x."),
            ("zurich", "zurich-record.md", "Eichenwald, 1881–1882. Kunsthaus Zürich, 437.")
        ]
        let readCalls: [AgentJSON] = reads.map { key, path, _ in .object([
            "id": .string(key), "name": .string("read_file"), "arguments": .object(["path": .string(path)])]) }
        let readResults: [AgentJSON] = reads.enumerated().map { index, record in .object([
            "id": id(210 + index), "role": .string("tool"), "callID": .string(record.0),
            "outcome": .string("completed"), "text": .string(record.2)]) }
        let plan: AgentJSON = .object(["id": id(200), "role": .string("assistant"), "status": .string("completed"), "text": .string(""), "calls": .array(readCalls + [call])])
        let result: AgentJSON = .object(["id": id(201), "role": .string("tool"), "callID": .string("records"), "outcome": .string("completed"), "text": summary,
            "details": .object(["type": .string("html"), "version": .number(1), "name": name, "revision": revision, "source": .string(html)])])
        var catalog: [AgentJSON] = []
        for (i, (title, question, answer)) in pairs.enumerated() {
            var messages = [message(100 + i*2, "user", question), message(101 + i*2, "assistant", answer)]
            if i == 0 { messages += [plan] + readResults + [result] }
            guard case .object(var snapshot) = SidebarCreationFixture.snapshot(workspace: workspace, model: model.id, messages: messages) else { throw ExecError("Invalid fixture snapshot") }
            if i == 0 { snapshot["operation"] = .object(["id": id(300), "kind": .string("turn"), "state": .string("running")]) }
            snapshot["id"] = id(i + 1)
            snapshot["metadata"] = .object(["title": .string(title), "manuallyNamed": .bool(true), "activityAt": .number(1_748_001_600_000 - Double(i)*86_400_000)])
            let item = AgentJSON.object(snapshot)
            catalog.append(item)
            try await transport.reply(AgentAPI.path(item.decoded(AgentSnapshot.self).id), item)
        }
        let studies = AgentSessionFolder(id: UUID(), name: "Landscape Studies",
                                         sessions: try catalog.suffix(2).map { try $0.decoded(AgentSnapshot.self).id })
        var config = AgentLibraryConfiguration(defaultModel: model.id)
        config.folders = [studies]
        try await transport.reply("/v1/library", JSONDecoder().decode(AgentJSON.self, from: JSONEncoder().encode(config)))
        try await transport.reply("/v1/conversations", .array(catalog))
        try library.current.apply(catalog[0].decoded(AgentSnapshot.self))
        try await library.refreshSharedState()
        library.organizer.setExpanded(true, for: studies.id)
        guard library.sidebarSessions.count == 5, library.current.messages.last?.toolResult?.visual?.authoredDocument != nil else { throw ExecError("Fixture projection failed") }
    }
}

@MainActor @Observable private final class ArtScene {
    var fixture: ArtFixture?
    private var started = false
    private var placed = false
    private var backdrop: NSWindow?

    // A temporary, single-display stage; never alter wallpaper or user settings.
    private func stageBackdrop(behind window: NSWindow, on screen: NSScreen) {
        guard let path = ProcessInfo.processInfo.environment["EXEC_PREVIEW_PAINTING"],
              let painting = NSImage(contentsOfFile: path), NSScreen.screens.count == 1 else { return }
        let panel = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true
        panel.hasShadow = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 2)
        let canvas = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        canvas.wantsLayer = true
        canvas.layer?.contents = painting
        canvas.layer?.contentsGravity = .resizeAspectFill
        panel.contentView = canvas
        panel.setFrame(screen.frame, display: true)
        panel.orderFrontRegardless()
        window.level = NSWindow.Level(rawValue: panel.level.rawValue + 1)
        backdrop = panel
        // The stage always gets out of the way, even without a capture client.
        DispatchQueue.main.asyncAfter(deadline: .now() + 90) { NSApp.terminate(nil) }
    }
    func prepare() {
        guard !started else { return }; started = true
        NSApp.setActivationPolicy(.regular)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        Task {
            do { fixture = try await ArtFixture() }
            catch { Self.fail("\(error)") }
        }
    }
    static func fail(_ reason: String) -> Never {
        FileHandle.standardError.write(Data("Art preview: \(reason)\n".utf8)); exit(1)
    }
    private func find<T: NSView>(_ type: T.Type, in root: NSView) -> T? {
        (root as? T) ?? root.subviews.lazy.compactMap { self.find(type, in: $0) }.first
    }
    func place(_ window: NSWindow?) {
        guard let window, !placed else { return }; placed = true
        Task { @MainActor in
            await Task.yield()
            let screen = (window.screen ?? NSScreen.main)!
            let desktop = screen.frame
            window.setFrame(NSRect(x: (desktop.midX - 490).rounded(), y: (desktop.midY - 325).rounded(), width: 980, height: 650), display: true)
            stageBackdrop(behind: window, on: screen)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            // No pixels: the production renderer reveals after the sealed guest
            // has fitted. Check real window-local rectangles, not a second render.
            for _ in 0..<120 {
                try? await Task.sleep(for: .milliseconds(100))
                guard let root = window.contentView, let surface = find(VisualWidgetSurface.self, in: root),
                      let fit = surface.measuredContentSize, let web = find(WKWebView.self, in: surface), !web.isLoading,
                      !web.isHiddenOrHasHiddenAncestor, web.visibleRect == web.bounds,
                      let scroll = web.enclosingScrollView as? TranscriptScrollView ?? find(TranscriptScrollView.self, in: root),
                      let editor = ForkComposerEventWindow.editors(in: root).first, !editor.visibleRect.isEmpty,
                      ForkComposerEventWindow.sidebar(in: root)?.isCollapsed == false,
                      let document = scroll.documentView, let footer = scroll.thinkingIndicatorFrame,
                      let chat = fixture?.library.current,
                      case let .run(badgeID, 2, false)? = TranscriptItem.project(chat.messages, expandedRuns: []).dropLast().last,
                      let badge = document.subviews.first(where: { scroll.rowID(containing: $0) == badgeID }),
                      let firstID = chat.messages.first?.id,
                      let first = scroll.documentView?.subviews.first(where: { scroll.rowID(containing: $0) == firstID }),
                      window.title == ArtFixture.title, window.isKeyWindow else { continue }
                let prompt = first.convert(first.bounds, to: nil), palette = web.convert(web.bounds, to: nil), input = editor.convert(editor.bounds, to: nil)
                let toolRun = badge.convert(badge.bounds, to: nil), reasoning = document.convert(footer, to: nil)
                guard abs(window.frame.midX - desktop.midX) <= 0.5, abs(window.frame.midY - desktop.midY) <= 0.5,
                      toolRun.minY >= palette.maxY, reasoning.maxY <= palette.minY, reasoning.minY > input.maxY,
                      prompt.maxY <= window.contentLayoutRect.maxY + 1, palette.minY > input.maxY,
                      abs(fit.height - palette.height) < 2 else { continue }
                let info: [String: Any] = ["title": window.title, "pid": ProcessInfo.processInfo.processIdentifier,
                    "windowNumber": window.windowNumber, "frame": NSStringFromRect(window.frame), "scale": window.backingScaleFactor,
                    "appearance": window.effectiveAppearance.name.rawValue, "prompt": NSStringFromRect(prompt),
                    "badge": NSStringFromRect(toolRun), "html": NSStringFromRect(palette), "reasoning": NSStringFromRect(reasoning), "composerEditor": NSStringFromRect(input)]
                do { try JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: "ready.json"), options: .atomic) }
                catch { Self.fail("Cannot record window metadata: \(error)") }
                return
            }
            Self.fail("Window did not reach fitted, visible layout")
        }
    }
}

@main struct ExecArtPreview: App {
    @State private var scene = ArtScene()
    @State private var opened = false
    @Environment(\.openWindow) private var openWindow
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        Window("", id: "chat") {
            if let f = scene.fixture {
                ChatWindowLayout(initiallyShowsSidebar: true, sidebarRevealRequest: f.windows.sidebarRevealRequest) {
                    SessionSidebar(store: f.library, open: f.windows.openSession, delete: { f.windows.requestSessionDeletion($0.id) })
                        .modifier(SidebarUpdateFooter(showsUpdate: false) {
                            SidebarNewSessionButton(action: f.windows.newConversation).padding(SidebarLayoutMetrics.edgeInset)
                        } banner: { EmptyView() })
                } detail: { ChatView(store: f.library, windows: f.windows) }
                .environment(f.windows).tint(AppColors.blue).accentColor(AppColors.blue)
                .preferredColorScheme(.dark)
                .background(WindowReference { scene.place($0) })
            }
        }
        .defaultSize(width: 980, height: 650)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(opened ? .automatic : .suppressed)
        .onChange(of: phase, initial: true) { _, _ in scene.prepare() }
        .onChange(of: scene.fixture != nil, initial: true) { _, ready in
            if ready && !opened { opened = true; openWindow(id: "chat") }
        }
    }
}
