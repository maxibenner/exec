import Foundation

/// Completion is a presentation boundary: callers may synchronously flush
/// SwiftUI or start another navigation. They must never see the old gate/task.
@MainActor struct NavigationCompletionTests {
    func switchesAndStopsDuringReorder() async throws {
        let fixture = try LifecycleFixture(running: true)
        try await fixture.start()
        defer { fixture.close() }
        let library = fixture.library, parent = library.current
        let panel = ChatPanel(library: library, conversation: parent)
        await fixture.transport.holdRegistrationWrite()
        library.moveSession(fixture.otherID, before: fixture.parentID)
        try await SessionLifecycleTests.wait("held reorder") { await fixture.transport.registrationPending }
        let approval = try AgentIntegrationTests.fixture().decoded(AgentSnapshot.self).approval
        try parent.tools.apply(approval)
        var resolved: UUID?
        parent.tools.resolve = { _, id, _, _ in resolved = id }
        library.openSession(fixture.childID)
        try expect(panel.canNavigate && panel.canEditDraft && parent.tools.pendingApproval != nil)
        parent.tools.resolveApproval(id: AgentIntegrationTests.approvalID, decision: .allowOnce)
        panel.draft = "Keep editing"
        try await SessionLifecycleTests.wait("child opened during reorder") { library.currentSessionID == fixture.childID }
        let path = AgentAPI.path(fixture.childID, "/cancel")
        try await fixture.transport.responses.reply(path, .object(["accepted": .bool(true)]))
        let child = library.current
        ChatPanel(library: library, conversation: child).stop()
        try await SessionLifecycleTests.wait("child stop during reorder") {
            await fixture.transport.responses.requests.contains { $0.path == path }
        }
        try expect(resolved == AgentIntegrationTests.approvalID)
        if case .object(var fields) = fixture.child {
            fields["operation"] = .null
            try await fixture.transport.responses.reply(AgentAPI.path(fixture.childID), .object(fields))
        }
        library.openSession(fixture.parentID)
        try expect(library.current === parent && parent.draft == "Keep editing" && library.isReorderingSessions)
        try await fixture.transport.finishRegistration()
        await library.waitForNavigation()
        try await SessionLifecycleTests.wait("child stop cleanup") { !child.isStopping }
        try expect(library.current === parent && !library.navigating)
    }

    func queuedCreationsKeepIdentityAndSelection() async throws {
        let fixture = try await SidebarCreationFixture(topLevelCount: 2)
        defer { fixture.close() }
        let library = fixture.library, source = library.current
        let otherID = try fixture.roots[1].decoded(AgentSnapshot.self).id
        source.draft = "/fork"
        fixture.windows.forkConversation(source)
        try await fixture.waitForCreation()
        fixture.windows.forkConversation(source)
        library.newConversation(.withoutWorkspace)
        let first = library.pendingNewConversation
        library.newConversation(.withoutWorkspace)
        let second = library.pendingNewConversation
        try expect(first !== second)
        library.openSession(otherID)
        try await SessionLifecycleTests.wait("explicit selection") { library.currentSessionID == otherID }
        let selected = library.current
        ChatPanel(library: library, conversation: source).draft = "New source draft"
        var created: [UUID] = []
        for _ in 0..<4 {
            try await fixture.waitForCreation()
            let snapshot = SidebarCreationFixture.snapshot(workspace: fixture.workspace)
            created.append(try snapshot.decoded(AgentSnapshot.self).id)
            try await fixture.transport.finishCreation(snapshot)
        }
        await library.waitForNavigation()
        try expect(first?.currentSessionID == created[2] && second?.currentSessionID == created[3])
        try expect(library.current === selected && library.sidebarSelectionID == otherID)
        try expect(fixture.preferences.string(forKey: "agentSelectedSession") == otherID.uuidString)
        try expect(fixture.windows.composerFocusRequest == 0 && source.draft == "New source draft")
        try expect(library.sidebarSessions.prefix(4).map(\.id) == Array(created.reversed()))
    }

    func queuedCatalogChangesKeepTheirTargets() async throws {
        let fixture = try await SidebarCreationFixture(topLevelCount: 5)
        defer { fixture.close() }
        let library = fixture.library, source = library.current
        let ids = library.sidebarSessions.map(\.id).filter { $0 != source.currentSessionID }
        library.newConversation(.withoutWorkspace)
        try await fixture.waitForCreation()
        for id in ids.prefix(2) { library.renameSession(id, title: "Rename") }
        for id in ids.suffix(2) { library.deleteSession(id) }
        library.moveSession(ids[1], before: ids[0])
        let order = library.sidebarSessions.map(\.id).filter { !ids.suffix(2).contains($0) }
        let next = SidebarCreationFixture.snapshot(workspace: nil)
        let nextID = try next.decoded(AgentSnapshot.self).id
        try await fixture.transport.finishCreation(next)
        await library.waitForNavigation()
        let writes = await fixture.transport.responses.requests.filter { $0.method == "PUT" || $0.method == "DELETE" }
        try expect(writes.map(\.path) == ids.prefix(2).map { AgentAPI.path($0, "/title") } + ids.suffix(2).map { AgentAPI.path($0) })
        try expect(library.sidebarSessions.map(\.id) == [nextID] + order)
        try expect(library.currentSessionID == nextID && library.error == nil)
    }

    func successRunsAfterCleanupAndAllowsReentry() async throws {
        let fixture = try await SidebarCreationFixture(topLevelCount: 2)
        defer { fixture.close() }
        let library = fixture.library
        let targetID = try fixture.roots[1].decoded(AgentSnapshot.self).id
        var observations: [Bool] = []
        library.openSession(targetID) {
            observations.append(!library.navigating && library.openingSessionID == nil && library.currentSessionID == targetID)
            // Starting another asynchronous navigation here must not lose its
            // task to the first request's cleanup or disable its incoming editor.
            let source = library.current
            source.draft = "/fork"
            library.forkConversation(source) {
                observations.append(!library.navigating && library.openingSessionID == nil &&
                                    library.current !== source && source.draft.isEmpty)
            }
        }
        try expect(library.navigating && observations.isEmpty)
        await library.waitForNavigation()
        try await fixture.waitForCreation()
        try expect(observations == [true] && library.navigating)
        try await fixture.finishCreation()
        await library.waitForNavigation()
        try expect(observations == [true, true] && !library.navigating)
        // Resident opens keep their synchronous completion contract as well.
        library.openSession(targetID) {
            observations.append(!library.navigating && library.openingSessionID == nil && library.currentSessionID == targetID)
        }
        try expect(observations == [true, true, true])
        let requests = await fixture.transport.creationRequests
        try expect(requests == 1)
    }

    func failuresNeverPublishSuccess() async throws {
        let fixture = try await SidebarCreationFixture(topLevelCount: 2)
        defer { fixture.close() }
        let library = fixture.library, source = library.current
        let targetID = try fixture.roots[1].decoded(AgentSnapshot.self).id
        let loadPath = AgentAPI.path(targetID, "/sync")
        await fixture.transport.responses.fail(loadPath)
        var callbacks = 0
        library.openSession(targetID) { callbacks += 1 }
        await library.waitForNavigation()
        try expect(callbacks == 0 && !library.navigating && library.openingSessionID == nil)
        try expect(library.current === source && library.error != nil)
        library.error = nil
        source.draft = "/fork"
        library.forkConversation(source) { callbacks += 1 }
        try await fixture.waitForCreation()
        await fixture.transport.failCreation()
        await library.waitForNavigation()
        try expect(callbacks == 0 && !library.navigating && library.openingSessionID == nil)
        try expect(library.current === source && source.draft == "/fork" && source.error != nil)
        let requests = await fixture.transport.creationRequests
        let reads = await fixture.transport.responses.requests.filter {
            $0.method == "GET" && String($0.path.split(separator: "?", maxSplits: 1)[0]) == loadPath
        }
        try expect(requests == 1 && reads.count == 1) // No implicit retry.
    }

    func cancellationAndSupersessionNeverPublishSuccess() async throws {
        // stopAll is a shutdown boundary that closes command queues permanently;
        // use a fresh fixture for each cancellation timing, not a closed source.
        for afterDispatch in [false, true] {
            let fixture = try await SidebarCreationFixture()
            defer { fixture.close() }
            let library = fixture.library, source = library.current
            var callbacks = 0
            source.draft = "/fork"
            library.forkConversation(source) { callbacks += 1 }
            if afterDispatch { try await fixture.waitForCreation() }
            library.stopAll()
            // A fake server may finish after cancellation. It must not navigate,
            // consume the source draft, issue focus/reveal, or replay the fork.
            if afterDispatch { try await fixture.finishCreation() }
            await library.waitForNavigation()
            try expect(callbacks == 0 && !library.navigating && library.openingSessionID == nil)
            try expect(library.current === source && source.draft == "/fork")
            let requests = await fixture.transport.creationRequests
            try expect(requests == (afterDispatch ? 1 : 0))
        }
        let fixture = try await SidebarCreationFixture(topLevelCount: 3)
        defer { fixture.close() }
        let library = fixture.library
        let firstID = try fixture.roots[1].decoded(AgentSnapshot.self).id
        let secondID = try fixture.roots[2].decoded(AgentSnapshot.self).id
        var cancelledCallbacks = 0
        var opened: [Bool] = []
        // A newer open invalidates the old request before its task starts.
        library.openSession(firstID) { cancelledCallbacks += 1 }
        library.openSession(secondID) {
            opened.append(!library.navigating && library.openingSessionID == nil && library.currentSessionID == secondID)
        }
        await library.waitForNavigation()
        try expect(cancelledCallbacks == 0 && opened == [true] && !library.navigating)
        library.openSession(firstID) { cancelledCallbacks += 1 }
        library.stopAll()
        await library.waitForNavigation()
        try expect(cancelledCallbacks == 0 && !library.navigating && library.openingSessionID == nil && library.currentSessionID == secondID)
    }
}
