import AppKit
import SwiftUI

@MainActor struct InvestigationIntegrationTests {
    func cardFollowsMountedConversation() async throws {
        let fixture = try LifecycleFixture()
        defer { fixture.close(); try? InvestigationCache().remove(fixture.parentID) }
        try await fixture.start()
        let library = fixture.library, windows = SessionWindows(library: library)
        let state = windows.presentation(for: library.current), controller = state.investigations
        let anchor = InvestigationAnchor(messageID: library.current.messages[0].id, surface: "body",
                                         range: NSRange(location: 0, length: 9), quote: "Synthetic")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 600),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: ChatView(store: library, windows: windows))
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        defer { window.orderOut(nil); window.contentView = nil }
        func answer(in view: NSView) -> TranscriptState? {
            if let scroll = view as? TranscriptScrollView, scroll.state.surface == .investigation { return scroll.state }
            return view.subviews.lazy.compactMap { answer(in: $0) }.first
        }
        func pressEscape() {
            window.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                isARepeat: false, keyCode: 53)!)
        }
        try await SessionLifecycleTests.wait("mounted investigation binding") {
            controller.begin(anchor)
            return controller.isPresented
        }
        try await SessionLifecycleTests.wait("question owns the pane's field editor") {
            window.isKeyWindow && (window.firstResponder as? NSTextView)?.isFieldEditor == true
        }
        try expect(window.attachedSheet == nil && NSApp.modalWindow == nil)
        pressEscape()
        try await SessionLifecycleTests.wait("Escape from the question field") { !controller.isPresented }

        controller.begin(anchor)
        let path = AgentAPI.path(fixture.parentID, "/investigate")
        try await fixture.transport.responses.reply(path, .object(["answer": .string("An answer.")]))
        controller.submit("Why?")
        try await SessionLifecycleTests.wait("answer mounted in the same window") {
            if case .answer = controller.presentation?.phase { return answer(in: host) != nil }
            return false
        }
        guard let nested = answer(in: host), let id = controller.presentation?.id else {
            throw CheckFailure(description: "Missing investigation answer")
        }
        nested.showImage(ChatImagePreview(image: NSImage(size: .init(width: 640, height: 480)), label: "Fixture",
                                          data: Data(), filename: "fixture.png"))
        try await SessionLifecycleTests.wait("nested preview covers the detail rather than the answer column") {
            guard let bounds = nested.scrollView?.cursorExclusionsInWindow.last else { return false }
            return abs(bounds.width - window.contentLayoutRect.width) < 1
        }
        pressEscape()
        try await SessionLifecycleTests.wait("Escape closes only the nested preview") { nested.preview == nil }
        try expect(controller.presentation?.id == id && answer(in: host) === nested)

        // Switch with an in-flight question. A departing card must neither resume
        // the request nor restore focus to the old transcript after unmounting.
        var started = false, cancelled = false
        controller.bind(sessionID: fixture.parentID) { _, _ in
            started = true
            do { try await Task.sleep(for: .seconds(30)) }
            catch { cancelled = Task.isCancelled; throw error }
            return "Unexpected late answer"
        }
        controller.begin(anchor)
        controller.submit("Another question")
        try await SessionLifecycleTests.wait("in-flight investigation") { started }
        library.openSession(fixture.otherID)
        await library.waitForNavigation()
        try await SessionLifecycleTests.wait("switch cancels and unmounts the card") {
            library.currentSessionID == fixture.otherID && cancelled && !controller.isPresented && answer(in: host) == nil
        }
        controller.begin(anchor)
        try expect(!controller.isPresented && window.attachedSheet == nil)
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
        guard let plain = try cache.load(id).first else { throw CheckFailure(description: "Missing text-only answer") }
        try expect(plain.referencedResults == nil && controller.transcriptMessages(for: plain).map(\.text) == [query, answer])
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
        try await referencedResultsAcrossRemount()
    }

    private func referencedResultsAcrossRemount() async throws {
        let session = UUID(), shell = UUID(), list = UUID(), privateTool = UUID(), missing = UUID()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = InvestigationCache(temporaryDirectory: root, profile: try AgentBundleConfiguration(info: [:]))
        let transport = FakeAgentTransport(), path = AgentAPI.path(session, "/investigate")
        let provider = AgentAccounts(api: AgentAPI(transport: transport))
        let store = ChatStore(provider: provider), controller = InvestigationController(cache: cache)
        defer { store.closePresentation() }
        guard case .object(var fields) = try AgentIntegrationTests.fixture() else { throw CheckFailure(description: "Missing fixture") }
        fields["id"] = .string(session.uuidString)
        let pending = try AgentJSON.object(fields).decoded(AgentSnapshot.self)
        try store.apply(pending)
        guard let transient = store.messages.last?.id else { throw CheckFailure(description: "Missing pending card") }
        let anchor = InvestigationAnchor(messageID: pending.messages[0].id, surface: "body", range: NSRange(location: 0, length: 3), quote: "Run")
        var history = fields["messages"]!.array
        guard case .object(var plan) = history.removeLast() else { throw CheckFailure(description: "Missing plan") }
        plan["calls"] = .array(plan["calls"]!.array + ["list_files", "inspect_file"].map {
            .object(["id": .string($0), "name": .string($0), "arguments": .object([:])])
        })
        history.append(.object(plan))
        for (id, call, text) in [(shell, "call-one", "actual shell output"), (list, "list_files", "actual directory listing"),
                                 (privateTool, "inspect_file", "not for the popup")] {
            history.append(.object(["id": .string(id.uuidString), "role": .string("tool"), "outcome": .string("completed"),
                                    "callID": .string(call), "text": .string(text)]))
        }
        fields["messages"] = .array(history); fields["approval"] = .null; fields["operation"] = .null
        let settled = try AgentJSON.object(fields).decoded(AgentSnapshot.self)
        try store.apply(settled)
        try expect(store.messages[2].id == transient && transient != shell)
        let ids = [shell, shell, missing, list, privateTool, UUID()].map { AgentJSON.string($0.uuidString) }
        let malformed: [AgentJSON] = [.number(0), .string(privateTool.uuidString + "\0trailing bytes")]
        try await transport.reply(path, .object(["answer": .string("**Explanation**"), "referencedResults": .array(malformed + ids)]))
        store.bindInvestigations(controller, mount: UUID())
        controller.begin(anchor); controller.submit("Why?")
        try await SessionLifecycleTests.wait("answer with references") { if case .answer = controller.presentation?.phase { true } else { false } }
        guard let record = try cache.load(session).first else { throw CheckFailure(description: "Missing investigation") }
        try expect(record.referencedResults == [shell, missing, list, privateTool])
        let json = try JSONEncoder().encode(record)
        guard case .object(let payload) = try JSONDecoder().decode(AgentJSON.self, from: json) else { throw CheckFailure(description: "Missing payload") }
        try expect(Set(payload.keys) == ["id", "anchor", "query", "answer", "referencedResults"])
        let rows = controller.transcriptMessages(for: record)
        try expect(rows == record.transcriptMessages + [Message(id: shell, role: .tool, text: store.messages[2].text, toolResult: store.messages[2].toolResult), store.messages[3]])
        let collapsed = TranscriptItem.project(rows, expandedRuns: [], earlierToolCalls: true)
        guard collapsed.count == 3, case .run(let run, count: 2, expanded: false) = collapsed.last else {
            throw CheckFailure(description: "Expected query, Markdown answer, and earlier shell/list disclosure")
        }
        let expanded = TranscriptItem.project(rows, expandedRuns: [run], earlierToolCalls: true)
        try expect(expanded.count == 5 && Set(expanded.map(\.id)).count == 5)

        let cold = ChatStore(provider: provider), reopened = InvestigationController(cache: cache)
        defer { cold.closePresentation() }
        try cold.apply(settled)
        try expect(cold.messages[2].id == shell)
        cold.bindInvestigations(reopened, mount: UUID()); reopened.reopen(record)
        let restored = reopened.transcriptMessages(for: record)
        try expect(TranscriptItem.project(restored, expandedRuns: [run], earlierToolCalls: true) == expanded)
        try cold.apply(pending)
        try expect(reopened.transcriptMessages(for: record) == record.transcriptMessages) // No completed rows available.
        let requests = await transport.requests
        try expect(requests.count == 1 && requests[0].path == path)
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
