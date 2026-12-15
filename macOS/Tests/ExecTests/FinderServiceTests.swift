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
        try expect(library.current === original && library.pendingNewConversation?.needsInitialWorkspaceSelection == false)
        try await fixture.finishCreation()
        await library.waitForNavigation()
        let current = library.current
        try expect(current !== original && original.draft == "Keep this draft")
        try expect(current.draft == "\n\nSelected files: \"a movie.mov\", \"notes\\n2.txt\"")
        try expect(current.draftFiles.isEmpty && current.messages.isEmpty && fixture.windows.composerFocusRequest == 1)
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
        try await fixture.transport.finishCreation(SidebarCreationFixture.snapshot(workspace: folder))
        await fixture.library.waitForNavigation()
        try expect(fixture.library.current.draft.isEmpty && fixture.library.current.workspace?.root.path == folder.path)
    }
}
