import AppKit

@MainActor struct FinderServiceTests {
    private func ask(_ service: FinderService, _ urls: [URL]) throws -> NSString? {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try expect(board.writeObjects(urls as [NSURL]))
        var error: NSString?
        service.askExec(board, userData: nil, error: &error)
        return error
    }

    func startupSelection() async throws {
        let fixture = try await SidebarCreationFixture()
        defer { fixture.close() }
        let library = fixture.library, original = library.current
        original.draft = "Keep this draft"
        let history = library.sessionList.map(\.id)
        var mainOpens = 0
        fixture.windows.reopenMainWindow = { mainOpens += 1 }
        let files = ["a movie.mov", "notes\n2.txt"].map { fixture.workspace.appendingPathComponent($0) }
        for file in files { try Data().write(to: file) }
        let service = FinderService()
        let accepted = try ask(service, files)
        try expect(accepted == nil)
        let duplicate = try ask(service, [fixture.workspace])
        try expect(duplicate != nil)
        service.windows = fixture.windows
        try await fixture.waitForCreation()
        let workspace = await fixture.transport.requestedWorkspace
        try expect(workspace?.string == fixture.workspace.path)
        let temporary = await fixture.transport.requestedTemporary
        try expect(temporary && library.current === original && library.pendingNewConversation == nil)
        guard let current = library.quickSessions.first, let controller = fixture.windows.quickWindows[current.id],
              let window = controller.window else { throw CheckFailure(description: "Missing Quick Session window") }
        try await fixture.finishCreation()
        await current.waitForPendingSave()
        try await library.refreshSharedState()
        try expect(current !== original && original.draft == "Keep this draft" && mainOpens == 0)
        try expect(library.sessionList.map(\.id) == history && library.current === original)
        try expect(window.contentLayoutRect.width == 440)
        let proposed = NSSize(width: 320, height: 300)
        try expect(window.delegate?.windowWillResize?(window, to: proposed) == NSSize(width: 440, height: 300))
        try expect(window.titleVisibility == .hidden && window.title.isEmpty && window.contentLayoutRect.height < 400)
        try expect(ChatPanel(library: library, conversation: current).canNavigate)
        guard let id = current.currentSessionID else { throw CheckFailure(description: "Missing Quick Session ID") }
        try expect(current.draft == "\n\nSelected files: \"a movie.mov\", \"notes\\n2.txt\"")
        try expect(current.draftFiles.isEmpty && current.messages.isEmpty && fixture.windows.composerFocusRequest == 0)
        guard case .object(var snapshot) = SidebarCreationFixture.snapshot(workspace: fixture.workspace, messages: [
            .object(["id": .string(UUID().uuidString), "role": .string("user"), "text": .string("Inspect this file.")])
        ]) else { throw CheckFailure(description: "Missing snapshot") }
        snapshot["id"] = .string(id.uuidString)
        try current.apply(AgentJSON.object(snapshot).decoded(AgentSnapshot.self))
        try await SessionLifecycleTests.wait("Quick Session expansion") { abs(window.frame.height - 380) < 1 }
        try await SessionLifecycleTests.wait("Transcript scrolls under composer but clears title bar") {
            guard let scroll = fixture.windows.presentation(for: current).scrollView else { return false }
            let viewport = scroll.convert(scroll.bounds, to: nil)
            return viewport.height > 0 && viewport.maxY <= window.contentLayoutRect.maxY + 1 && abs(viewport.minY) <= 1
        }
        current.draft = "Unsent follow-up"
        var prompted = false
        controller.confirmDiscard = { _, _ in prompted = true; return false }
        try expect(!controller.windowShouldClose(window))
        try await SessionLifecycleTests.wait("Draft protection") { prompted }
        try expect(window.isVisible && current.draft == "Unsent follow-up")
        current.draft = ""
        try expect(!controller.windowShouldClose(window))
        try await SessionLifecycleTests.wait("Quick Session close") { fixture.windows.quickWindows.isEmpty }
        let deleted = await fixture.transport.responses.requests.last { $0.method == "DELETE" }?.path
        try expect(deleted == AgentAPI.path(id, "/temporary") && library.quickSessions.isEmpty && library.current === original)
    }

    func continueInExec() async throws {
        let fixture = try await SidebarCreationFixture()
        defer { fixture.close() }
        let library = fixture.library, windows = fixture.windows, original = library.current
        var opened = 0
        windows.reopenMainWindow = { opened += 1 }
        try windows.openQuickSession(workspace: fixture.workspace, draft: "Selected file: x.mov")
        try await fixture.waitForCreation()
        guard let session = library.quickSessions.first, let controller = windows.quickWindows[session.id],
              let window = controller.window, let accessory = window.titlebarAccessoryViewControllers.last else {
            throw CheckFailure(description: "Missing Quick Session title-bar button")
        }
        let snapshot = SidebarCreationFixture.snapshot(workspace: fixture.workspace)
        try await fixture.transport.finishCreation(snapshot)
        await session.waitForPendingSave()
        guard let id = session.currentSessionID else { throw CheckFailure(description: "Missing ID") }
        let path = AgentAPI.path(id, "/promote")
        let draft = ComposerDraft(parts: [.text("Check this: "), .paste("Unsent notes")])
        let file = FileAttachment(name: "notes.txt", data: Data("notes".utf8))
        let image = ImageAttachment(name: "photo.png", mediaType: "image/png", data: Data([1]))
        session.composerDraft = draft
        session.draftFiles = [file]
        session.draftImages = [image]
        guard let button = accessory.view.subviews.first as? NSButton else {
            throw CheckFailure(description: "Missing Continue in Exec button")
        }
        try await SessionLifecycleTests.wait("Enable Continue in Exec") { button.isEnabled }
        try expect(accessory.layoutAttribute == .right && button.title == "Continue in Exec")
        try expect(button.convert(button.bounds, to: nil).midX > window.frame.width / 2)
        await fixture.transport.responses.failNext(path)
        try expect(button.sendAction(button.action, to: button.target))
        await library.waitForNavigation()
        try expect(library.current === original && session.isTemporary && session.error != nil)
        try expect(!controller.isHandingOff && window.isVisible && window.contentView != nil)
        try expect(session.composerDraft == draft && opened == 0)
        session.error = nil
        try await SessionLifecycleTests.wait("Re-enable Continue in Exec") { button.isEnabled }
        try await fixture.transport.responses.reply(path, snapshot)
        try await fixture.transport.setCatalog(fixture.roots + [snapshot])
        try expect(button.sendAction(button.action, to: button.target))
        try expect(button.sendAction(button.action, to: button.target))
        try expect(!controller.windowShouldClose(window))
        await library.waitForNavigation()
        try expect(library.current === session && !session.isTemporary && library.currentSessionID == id)
        try expect(opened == 1 && !window.isVisible && library.quickSessions.isEmpty && windows.quickWindows.isEmpty)
        try expect(library.sidebarSessions.filter { $0.id == id }.count == 1)
        try expect(session.composerDraft == draft && session.draftFiles == [file] && session.draftImages == [image])
        let requests = await fixture.transport.responses.requests
        let deleted = await fixture.transport.responses.requests.last { $0.method == "DELETE" }?.path
        try expect(deleted == nil && requests.filter { $0.path == path }.count == 2)
        try expect(!requests.contains { $0.path.hasSuffix("/turns") || $0.path.hasSuffix("/files") || $0.path.hasSuffix("/images") })
    }

    func immediateHandoff(running: Bool) async throws {
        let fixture = try await SidebarCreationFixture()
        defer { fixture.close() }
        let library = fixture.library, windows = fixture.windows
        var opened = 0
        windows.reopenMainWindow = { opened += 1 }
        try windows.openQuickSession(workspace: fixture.workspace, draft: "Draft to keep")
        guard let session = library.quickSessions.first, let controller = windows.quickWindows[session.id],
              let window = controller.window, let content = window.contentView,
              let button = window.titlebarAccessoryViewControllers.last?.view.subviews.first as? NSButton,
              case .object(var fields) = SidebarCreationFixture.snapshot(workspace: fixture.workspace) else {
            throw CheckFailure(description: "Missing Quick Session")
        }
        if running {
            fields["operation"] = .object(["id": .string(UUID().uuidString), "state": .string("running")])
            fields["messages"] = .array([.object(["id": .string(UUID().uuidString), "role": .string("user"), "text": .string("Active task")])])
        }
        let snapshot = AgentJSON.object(fields)
        let id = try snapshot.decoded(AgentSnapshot.self).id
        if running {
            try await fixture.waitForCreation()
            try await fixture.transport.finishCreation(snapshot)
            await session.waitForPendingSave()
            try expect(session.busy)
        } else {
            try expect(session.currentSessionID == nil)
        }
        let path = AgentAPI.path(id, "/promote")
        try await fixture.transport.responses.reply(path, snapshot)
        try await fixture.transport.setCatalog(fixture.roots + [snapshot])
        let delegate = AppDelegate()
        delegate.connect(to: windows)
        let presentation = windows.presentation(for: session)
        try expect(delegate.applicationShouldTerminateAfterLastWindowClosed(.shared))
        try expect(button.isEnabled && button.sendAction(button.action, to: button.target))
        // Hiding the only window must not start Quit while promotion is pending.
        try expect(!window.isVisible && content.window == nil && opened == 0)
        try expect(!delegate.applicationShouldTerminateAfterLastWindowClosed(.shared))
        if !running {
            try await fixture.waitForCreation()
            try await fixture.transport.finishCreation(snapshot)
        }
        await library.waitForNavigation()
        try expect(opened == 1 && library.current === session && session.currentSessionID == id)
        try expect(windows.presentation(for: library.current) === presentation)
        try expect(delegate.applicationShouldTerminateAfterLastWindowClosed(.shared))
        try expect(!session.isTemporary && session.busy == running && session.draft == "Draft to keep")
        try expect(windows.quickWindows.isEmpty && window.titleVisibility == .hidden && window.title.isEmpty)
        let requests = await fixture.transport.responses.requests
        try expect(requests.filter { $0.path == path }.count == 1)
        try expect(!requests.contains { $0.path.hasSuffix("/cancel") || $0.path.hasSuffix("/turns") || $0.method == "DELETE" })
    }

    func folderSelection() async throws {
        let fixture = try await SidebarCreationFixture()
        defer { fixture.close() }
        let service = FinderService()
        service.windows = fixture.windows
        let folder = fixture.workspace.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let files = [fixture.workspace, folder].map { $0.appendingPathComponent("movie.mov") }
        for file in files { try Data().write(to: file) }
        let rejected = try ask(service, files)
        try expect(rejected != nil && fixture.library.pendingNewConversation == nil)
        let accepted = try ask(service, [folder])
        try expect(accepted == nil)
        try await fixture.waitForCreation()
        let workspace = await fixture.transport.requestedWorkspace
        try expect(workspace?.string == folder.path)
        guard let session = fixture.library.quickSessions.first, let controller = fixture.windows.quickWindows[session.id],
              let window = controller.window else {
            throw CheckFailure(description: "Missing folder session")
        }
        try expect(session.draft.isEmpty && session.workspace?.root.path == folder.path)
        // Closing before POST returns must still delete exactly the newly-created ID.
        try expect(!controller.windowShouldClose(window))
        let snapshot = SidebarCreationFixture.snapshot(workspace: folder)
        try await fixture.transport.finishCreation(snapshot)
        try await SessionLifecycleTests.wait("Close pending Quick Session") { fixture.windows.quickWindows.isEmpty }
        let deleted = await fixture.transport.responses.requests.last { $0.method == "DELETE" }?.path
        let id = try snapshot.decoded(AgentSnapshot.self).id
        try expect(deleted == AgentAPI.path(id, "/temporary") && fixture.library.quickSessions.isEmpty)
    }
}
