import Foundation

@MainActor struct SessionFolderTests {
    func persistAndReopen() async throws {
        let fixture = try await SidebarCreationFixture(topLevelCount: 4)
        defer { fixture.close() }
        let library = fixture.library, organizer = library.organizer
        let ids = library.sidebarTree.roots
        let folder = Folder(name: "Design", tint: .blue, expanded: true)
        organizer.save(folder, including: ids[1])
        await library.waitForNavigation()
        try expect(organizer.move(ids[2], to: folder.id))
        await library.waitForNavigation()
        try expect(organizer.move(folder.id, to: nil, at: 1))
        await library.waitForNavigation()
        try expect(organizer.move(ids[3], to: nil, at: 0))
        await library.waitForNavigation()
        let persisted = try await fixture.transport.responses.libraryConfiguration()
        try expect(persisted.folders == [AgentSessionFolder(id: folder.id, name: folder.name, sessions: [ids[2], ids[1]])])
        let reopened = ChatLibrary(provider: AgentAccounts(api: AgentAPI(transport: fixture.transport)), preferences: fixture.preferences)
        defer { reopened.closePresentations() }
        try await reopened.refreshSharedState()
        let tree = reopened.sidebarTree
        try expect(tree.roots == [ids[3], ids[0], folder.id])
        try expect(tree.folders[folder.id]?.folder.tint == .blue && tree.folders[folder.id]?.expanded == true)
        try expect(reopened.sessionShortcuts.map { $0.session.id } == [ids[3], ids[0]])
        try expect(reopened.organizer.move(ids[1], to: folder.id, at: 0))
        await reopened.waitForNavigation()
        reopened.organizer.remove(folder.id)
        await reopened.waitForNavigation()
        try expect(reopened.sidebarTree.roots == [ids[3], ids[0], ids[1], ids[2]])
        let final = try await fixture.transport.responses.libraryConfiguration()
        try expect(final.folders.isEmpty && reopened.sessionList.count == 5)
    }

    func deletionAndRollback() async throws {
        let fixture = try await SidebarCreationFixture(topLevelCount: 5)
        defer { fixture.close() }
        let library = fixture.library, organizer = library.organizer
        let ids = library.sidebarTree.roots
        let folder = Folder(name: "Collapsed")
        organizer.save(folder, including: ids[1])
        await library.waitForNavigation()
        try expect(organizer.move(ids[2], to: folder.id))
        await library.waitForNavigation()
        try expect(organizer.move(folder.id, to: nil, at: 1))
        await library.waitForNavigation()
        library.openSession(ids[3])
        await library.waitForNavigation()
        library.deleteSession(ids[4])
        await library.waitForNavigation()
        try expect(library.currentSessionID == ids[3])
        library.deleteSession(ids[3])
        await library.waitForNavigation()
        try expect(library.currentSessionID == ids[1])
        library.openSession(ids[0])
        await library.waitForNavigation()
        library.deleteSession(ids[0])
        await library.waitForNavigation()
        try expect(library.currentSessionID == ids[2])
        await fixture.transport.responses.failNext("/v1/library")
        organizer.remove(folder.id)
        await library.waitForNavigation()
        try expect(library.sidebarTree.children[folder.id] == [ids[2], ids[1]])
        try expect(library.error != nil)
    }
}
