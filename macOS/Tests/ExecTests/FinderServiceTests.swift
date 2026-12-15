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
        try await SessionLifecycleTests.wait("Quick Session expansion") { window.contentLayoutRect.height >= 490 }
        current.draft = "Unsent follow-up"
        var prompted = false
        controller.confirmDiscard = { _, _ in prompted = true; return false }
        window.performClose(nil)
        try await SessionLifecycleTests.wait("Draft protection") { prompted }
        try expect(window.isVisible && current.draft == "Unsent follow-up")
        current.draft = ""
        window.performClose(nil)
        try await SessionLifecycleTests.wait("Quick Session close") { fixture.windows.quickWindows.isEmpty }
        let deleted = await fixture.transport.deletedPath
        try expect(deleted == AgentAPI.path(id) && library.quickSessions.isEmpty && library.current === original)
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
        guard let session = fixture.library.quickSessions.first, let window = fixture.windows.quickWindows[session.id]?.window else {
            throw CheckFailure(description: "Missing folder session")
        }
        try expect(session.draft.isEmpty && session.workspace?.root.path == folder.path)
        // Closing before POST returns must still delete exactly the newly-created ID.
        window.performClose(nil)
        let snapshot = SidebarCreationFixture.snapshot(workspace: folder)
        try await fixture.transport.finishCreation(snapshot)
        try await SessionLifecycleTests.wait("Close pending Quick Session") { fixture.windows.quickWindows.isEmpty }
        let deleted = await fixture.transport.deletedPath
        let id = try snapshot.decoded(AgentSnapshot.self).id
        try expect(deleted == AgentAPI.path(id) && fixture.library.quickSessions.isEmpty)
    }
}
