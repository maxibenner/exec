import CryptoKit
import Foundation

@MainActor struct AgentProjectionReuseTests {
    private typealias Fields = [String: AgentJSON]
    @MainActor private struct Fixture {
        var header: Fields, history: [AgentJSON], tail: Fields
        init() throws {
            guard case .object(let header) = try AgentIntegrationTests.fixture(state: "running", result: true),
                  case .object(var result) = header["messages"]?.array.last else { throw CheckFailure(description: "Missing tool fixture") }
            self.header = header
            result["outcome"] = .string("completed"); result["text"] = .string("Recorded tool output")
            history = Array(header["messages"]!.array.dropLast()) + [.object(result)]
            tail = ["id": .string(UUID().uuidString.lowercased()), "role": .string("assistant"), "status": .string("streaming"), "text": .string("café")]
        }
        var value: AgentJSON {
            var fields = header; fields["messages"] = .array(history + [.object(tail)])
            return .object(fields)
        }
        func page(after state: AgentTranscriptState?) throws -> AgentSyncPage {
            let path = AgentAPI.path(AgentIntegrationTests.conversationID, "/sync")
            return try AgentSyncFixture.page(value, path: state?.refreshPath(path) ?? path).decoded(AgentSyncPage.self)
        }
        func state(after base: AgentTranscriptState? = nil) throws -> AgentTranscriptState {
            let p = try page(after: base)
            if let base { return try base.refreshed(p).0 }
            return try .initial(p)
        }
    }
    private func store(_ transport: any AgentTransport = FakeAgentTransport()) -> ChatStore {
        ChatStore(provider: AgentAccounts(api: AgentAPI(transport: transport)), sleepPrevention: .init(begin: { NSObject() }, end: { _ in }))
    }

    func verifiedTailPreservesExactRowsAndInvestigationBindings() async throws {
        let store = store(); defer { store.closePresentation() }
        try store.apply(AgentIntegrationTests.fixture().decoded(AgentSnapshot.self))
        let transient = store.messages[2].id, persisted = AgentIntegrationTests.toolID
        var f = try Fixture(), state = try f.state()
        try expect(store.apply(state) == .reconstructed && store.messages[2].id == transient && transient != persisted)
        let anchor = InvestigationAnchor(messageID: store.messages[0].id, surface: "body", range: NSRange(location: 0, length: 3), quote: "Run")
        let controller = InvestigationController(), mount = UUID()
        let fixture = try LifecycleFixture()
        defer { fixture.close() }
        store.bindInvestigations(controller, mount: mount, library: fixture.library)
        controller.bind(sessionID: state.snapshot.id, resolveResults: { _ in [] }) { _, _ in
            .reply(.init(answer: "Fixture", references: .array([.string(persisted.uuidString)])))
        }
        controller.begin(anchor); controller.submit("Why?")
        try await SessionLifecycleTests.wait("answer for projection reuse") {
            if case .answer = controller.presentation?.phase { return true }
            return false
        }
        guard case let .answer(record) = controller.presentation?.phase else { throw CheckFailure(description: "Missing investigation") }
        store.bindInvestigations(controller, mount: mount, library: fixture.library)
        // NFC -> NFD is a real wire edit despite Swift String/Message equality.
        for text in ["cafe\u{301}", "", " \n", "修正 👩🏽‍💻"] {
            f.tail["text"] = .string(text)
            let old = store.messages, update = try state.refreshed(f.page(after: state))
            try expect(update.changed); state = update.0
            try expect(store.apply(state) == .streamingText)
            var pending = ["call-one": transient]
            let expected = try state.snapshot.transcript(images: [:], pendingIDs: &pending)
            try expect(store.messages == expected && store.messages.last!.text.utf8.elementsEqual(text.utf8))
            try expect(!old.last!.text.utf8.elementsEqual(text.utf8) && old.dropLast() == store.messages.dropLast())
            let source = controller.transcriptMessages(for: record).last
            try expect(source?.id == persisted && source?.toolResult == expected[2].toolResult)
        }
        f.history[2] = .object(["id": .string(persisted.uuidString), "role": .string("user"), "text": .string("historical edit")])
        let reset = try f.page(after: state)
        try expect(reset.reset && reset.total == state.total)
        try expect(store.apply(state.refreshed(reset).0) == .reconstructed)
        try expect(store.messages[2].role == .user && controller.transcriptMessages(for: record) == record.transcriptMessages)
    }

    func refusesSkippedDirectMalformedAndUnprovedBases() throws {
        let store = store(); defer { store.closePresentation() }
        var f = try Fixture(), state = try f.state()
        try store.apply(state)
        // The producer saw a reset; the consumer missed it. Same IDs/count but a different result.
        guard case .object(var result) = f.history[2] else { throw CheckFailure(description: "Missing fixture result") }
        result["text"] = .string("revised result"); f.history[2] = .object(result)
        let skipped = try f.state(after: state); f.tail["text"] = .string("after missed reset")
        state = try f.state(after: skipped)
        try expect(state.replacesStreamingText(of: skipped.version) && store.apply(state) == .reconstructed)
        try expect(store.messages[2].toolResult?.text == "revised result")
        var direct = f; direct.history[2] = try Fixture().history[2]
        try store.apply(direct.value.decoded(AgentSnapshot.self)) // Same IDs/count but no sync provenance.
        f.tail["text"] = .string("after direct apply"); state = try f.state(after: state)
        try expect(store.apply(state) == .reconstructed && store.messages[2].text == "revised result")

        // The next two snapshots share the same invalid prefix. Neither may publish old rows as its projection.
        var malformed = f; result["callID"] = .string("wrong ordinal binding"); malformed.history[2] = .object(result)
        let bad = try malformed.state(after: state), saved = store.messages
        try expectFailure { _ = try store.apply(bad) }
        malformed.tail["text"] = .string("changed after failure")
        let stillBad = try malformed.state(after: bad)
        try expect(stillBad.replacesStreamingText(of: bad.version))
        try expectFailure { _ = try store.apply(stillBad) }
        try expect(store.messages == saved)
        f.tail["text"] = .string("authoritative recovery"); state = try f.state(after: state)
        try expect(store.apply(state) == .reconstructed)
        let p = try f.page(after: state)
        for proof in [nil, String(repeating: "?", count: 64), String(repeating: "0", count: 64)] as [String?] {
            try expectFailure { _ = try state.refreshed(.init(snapshot: p.snapshot, offset: p.offset, total: p.total, reset: false, prefix: proof)) }
        }
        let partial = try AgentTranscriptState.initial(.init(snapshot: p.snapshot, offset: p.offset, total: p.total, reset: true, prefix: p.prefix))
        try expectFailure { _ = try store.apply(partial) }
    }

    func queueActiveAndShapeChangesReconstruct() throws {
        let store = store(); defer { store.closePresentation() }
        var f = try Fixture(), state = try f.state()
        try store.apply(state)
        func reconstruct() throws {
            state = try f.state(after: state); try expect(store.apply(state) == .reconstructed)
            var pending: [String: UUID] = [:]
            try expect(store.messages == state.snapshot.transcript(images: [:], pendingIDs: &pending))
            try expect(store.queuedMessages == state.snapshot.queuedMessages(images: [:]))
        }
        let queued: AgentJSON = .object(["role": .string("user"), "id": .string(UUID().uuidString.lowercased()), "text": .string("queued")])
        f.header["pendingInput"] = .array([queued]); try reconstruct(); try expect(store.queuedMessages.count == 1)
        f.tail["text"] = .string("queue still present"); try reconstruct()
        f.history[0] = queued; try reconstruct(); try expect(store.queuedMessages.isEmpty) // Same count/last ID, different promoted input.
        f.header["pendingInput"] = .array([]); f.header["activeToolCallID"] = .string("call-one")
        try reconstruct(); try expect(store.messages[2].status == .streaming)
        f.header["activeToolCallID"] = .null; try reconstruct(); try expect(store.messages[2].status == .complete)
        f.tail["calls"] = .array([.object(["id": .string("café"), "name": .string("read_file"), "arguments": .object([:])])])
        try reconstruct(); try expect(store.messages.last?.toolCalls.count == 1)
        f.header["activeToolCallID"] = .string("café"); state = try f.state(after: state); try store.apply(state)
        try expect(store.messages.last?.pendingTool != nil)
        f.header["activeToolCallID"] = .string("cafe\u{301}"); try reconstruct(); try expect(store.messages.last?.pendingTool == nil)
        f.tail["calls"] = .array([]); f.tail["status"] = .string("completed"); f.header["operation"] = .null
        try reconstruct(); try expect(!store.busy && store.messages.last?.status == .complete)
    }

    func hydrationUsesLatestTextAndReferences() async throws {
        let transport = NotificationTestTransport(), store = store(transport); defer { store.closePresentation() }
        var f = try Fixture()
        let image = UUID(), path = "/v1/images/\(image.uuidString.lowercased())", bytes = Data("synthetic pixels".utf8)
        let ref: AgentJSON = .object(["id": .string(image.uuidString), "name": .string("fixture.png"), "mediaType": .string("image/png"),
                                       "width": .number(1), "height": .number(1), "byteCount": .number(Double(bytes.count)), "sha256": .string(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())])
        let original = f.history[0]
        guard case .object(var user) = original else { throw CheckFailure(description: "Missing user") }
        user["images"] = .array([ref]); f.history[0] = .object(user)
        try await transport.responses.reply(path, .object(["base64": .string(bytes.base64EncodedString())])); await transport.hold(path)
        var state = try f.state(); try store.apply(state)
        try await SessionLifecycleTests.wait("image request") { await transport.isHolding }
        f.tail["text"] = .string("cafe\u{301}"); state = try f.state(after: state)
        try expect(store.apply(state) == .reconstructed && store.messages[0].images.isEmpty)
        await transport.release()
        try await SessionLifecycleTests.wait("hydrated row") { store.messages[0].images.first?.data == bytes }
        try expect(store.messages.last!.text.utf8.elementsEqual("cafe\u{301}".utf8))
        f.history[0] = original; state = try f.state(after: state)
        try expect(store.apply(state) == .reconstructed && store.conversationImages.attachment(image) == nil && store.messages[0].images.isEmpty)
        f.tail["text"] = .string("text after reset"); state = try f.state(after: state)
        try expect(store.apply(state) == .streamingText && store.messages[0].images.isEmpty)
    }

    func lateSuffixCannotOverwriteANewerUnchangedRead() async throws {
        let transport = NotificationTestTransport(status: 404), id = AgentIntegrationTests.conversationID
        let path = AgentAPI.path(id), reader = AgentTranscriptReader(transport: transport, id: id, path: AgentAPI.path(id, "/sync"))
        let original = try Fixture()
        try await transport.responses.reply(path, original.value)
        let base = try await reader.readState()
        var older = original; older.tail["text"] = .string("response from a superseded request")
        try await transport.responses.reply(path, older.value); await transport.hold(path + "/sync?")
        let late = Task { try await reader.readState() }
        try await SessionLifecycleTests.wait("held suffix") { await transport.isHolding }
        try await transport.responses.reply(path, original.value)
        let newer = try await reader.readState(); try expect(newer.version === base.version)
        await transport.release()
        do { _ = try await late.value; throw CheckFailure(description: "Accepted superseded suffix") }
        catch is ExecError {}
        let final = try await reader.readState(); try expect(final.version === base.version)
        await reader.close()
    }

    func supersededRestoreCannotInstallItsProjection() async throws {
        let transport = NotificationTestTransport(status: 404), store = store(transport); defer { store.closePresentation() }
        let id = AgentIntegrationTests.conversationID, path = AgentAPI.path(id)
        var f = try Fixture()
        try await transport.responses.reply(path, f.value); await transport.hold(path + "/sync")
        let late = Task { try await store.loadSession(id) }
        try await SessionLifecycleTests.wait("first restore") { await transport.isHolding }
        f.tail["text"] = .string("newer restore"); try await transport.responses.reply(path, f.value)
        try await store.loadSession(id); await transport.release()
        do { try await late.value; throw CheckFailure(description: "Superseded restore succeeded") }
        catch is CancellationError {}
        try expect(!store.isRestoringSession && store.messages.last?.text == "newer restore")
    }
}
