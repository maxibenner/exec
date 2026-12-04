import AppKit
import SwiftUI

@MainActor struct InvestigationIntegrationTests {
    func sheetFollowsMountedConversation() async throws {
        let fixture = try LifecycleFixture()
        defer { fixture.close() }
        try await fixture.start()
        let library = fixture.library, windows = SessionWindows(library: library)
        let controller = windows.presentation(for: library.current).investigations
        let anchor = InvestigationAnchor(messageID: library.current.messages[0].id, surface: "body",
                                         range: NSRange(location: 0, length: 9), quote: "Synthetic")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 600),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: ChatView(store: library, windows: windows))
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        try await SessionLifecycleTests.wait("mounted investigation binding") {
            controller.begin(anchor)
            return controller.isPresented
        }
        try await SessionLifecycleTests.wait("native investigation sheet") { window.attachedSheet != nil }
        library.openSession(fixture.otherID)
        await library.waitForNavigation()
        try expect(library.currentSessionID == fixture.otherID)
        try await SessionLifecycleTests.wait("switch dismisses native sheet") { window.attachedSheet == nil && !controller.isPresented }
        controller.begin(anchor)
        try expect(!controller.isPresented) // An old selection cannot reopen a sheet.
    }
    func busySessionRequestAndClear() async throws {
        let id = UUID(), cache = InvestigationCache()
        defer { try? cache.remove(id) }
        let transport = FakeAgentTransport()
        let provider = AgentAccounts(api: AgentAPI(transport: transport))
        let store = ChatStore(provider: provider)
        defer { store.closePresentation() }
        guard case .object(var fields) = try AgentIntegrationTests.fixture() else {
            throw CheckFailure(description: "Missing snapshot fixture")
        }
        fields["id"] = .string(id.uuidString)
        let initial = try AgentJSON.object(fields).decoded(AgentSnapshot.self)
        try store.apply(initial)
        let messages = store.messages, queued = store.queuedMessages
        let anchor = InvestigationAnchor(messageID: messages[0].id, surface: "body", range: NSRange(location: 0, length: 3), quote: "Run")
        let query = "Why \"run\"?\n🌱", answer = "**An explanation.**"
        let path = "/v1/conversations/\(id.uuidString.lowercased())/investigate"
        try await transport.reply(path, .object(["answer": .string(answer)]))

        let controller = InvestigationController(), original = UUID(), detached = UUID()
        store.bindInvestigations(controller, mount: original)
        controller.begin(anchor)
        store.bindInvestigations(controller, mount: detached)
        store.unbindInvestigations(controller, mount: original) // A late disappear cannot steal the new binding.
        try expect(!controller.isPresented && store.busy)
        controller.begin(anchor)
        controller.submit(query)
        try await SessionLifecycleTests.wait("answer while parent is busy") {
            if case .answer = controller.presentation?.phase { return true }
            return false
        }
        let requests = await transport.requests
        try expect(requests.count == 1 && requests[0].method == "POST" && requests[0].path == path)
        guard let body = requests[0].body else { throw CheckFailure(description: "Missing POST body") }
        try expect(try JSONDecoder().decode(AgentJSON.self, from: body) == .object(["quote": .string(anchor.quote), "query": .string(query)]))
        try expect(store.busy && store.messages == messages && store.queuedMessages == queued && store.error == nil)
        store.unbindInvestigations(controller, mount: detached)
        controller.begin(anchor)
        try expect(!controller.isPresented)
        store.closePresentation()
        try expect(try cache.load(id).map(\.answer) == [answer])

        // A failed clear is not a cache purge. Only the acknowledged reset removes it.
        fields["operation"] = .null; fields["approval"] = .null; fields["messages"] = .array([])
        let clear = AgentAPI.path(id, "/clear")
        try await transport.reply(clear, .object(fields))
        try await transport.reply(AgentAPI.path(id), .object(fields))
        await transport.failNext(clear)
        for succeeds in [false, true] {
            let reopened = ChatStore(provider: provider)
            defer { reopened.closePresentation() }
            try reopened.apply(initial)
            reopened.clear()
            await reopened.waitUntilIdle()
            try expect((reopened.error == nil) == succeeds)
            try expect(try cache.load(id).map(\.answer) == (succeeds ? [] : [answer]))
        }
    }

    func confirmedDeletions() async throws {
        let fixture = try LifecycleFixture(), cache = InvestigationCache()
        let grandchildID = UUID()
        let grandchild: AgentJSON = .object(["id": .string(grandchildID.uuidString), "metadata": .object([
            "parent": .object(["sessionId": .string(fixture.childID.uuidString), "operationId": fixture.child["operation"]["id"],
                               "toolCallId": .string("nested")])])])
        let ids = [fixture.parentID, fixture.childID, grandchildID, fixture.otherID]
        defer { fixture.close(); for id in ids { try? cache.remove(id) } }
        try await fixture.start()
        let anchor = InvestigationAnchor(messageID: UUID(), surface: "body", range: NSRange(location: 0, length: 1), quote: "A")
        let record = InvestigationRecord(id: UUID(), anchor: anchor, query: "?", answer: "B")
        for id in ids { _ = try cache.append(record, sessionID: id) }
        let catalog = "/v1/conversations"
        try await fixture.transport.responses.reply(catalog, .object([:]))
        do { try await fixture.library.refreshSharedState(); throw CheckFailure(description: "Malformed catalog accepted") }
        catch is ExecError { /* not evidence of deletion */ }
        for id in ids { try expect(try cache.load(id) == [record]) }

        try await fixture.transport.responses.reply(catalog, .array([fixture.root, fixture.child, grandchild]))
        try await fixture.library.refreshSharedState()
        try expect(try cache.load(fixture.otherID).isEmpty) // Remotely deleted, never resident.
        try expect(try cache.load(fixture.parentID) == [record] && cache.load(fixture.childID) == [record])

        // Successful DELETE still confirms the family when its follow-up GET fails.
        await fixture.transport.responses.fail(catalog)
        fixture.library.deleteSession(fixture.parentID)
        await fixture.library.waitForNavigation()
        for id in ids { try expect(try cache.load(id).isEmpty) }
    }
}
