import Foundation

@MainActor struct ComposerPasteSubmissionTests {
    func turnsAndSteeringSubmitPastesVerbatim() async throws {
        let first = "\tCafe\u{301}\r\n雪  "
        let second = "  👩🏽‍💻\nβ\t"
        let prefix = "  before 雪"
        let middle = " between 🐈 "
        let mixed = ComposerDraft(parts: [
            .text(prefix), .paste(first), .inlinePaste(middle), .paste(second), .text(" after\t\n")
        ])
        let expanded = "\(prefix)\(first)\(middle)\(second) after\t\n"
        let ranges = [MessagePasteRange(start: prefix.utf8.count, length: first.utf8.count),
                      MessagePasteRange(start: (prefix + first + middle).utf8.count, length: second.utf8.count)]
        let inline = ComposerDraft(parts: [.inlinePaste(expanded)])
        let path = AgentAPI.path(AgentIntegrationTests.conversationID)
        let operationID = AgentIntegrationTests.operationID.uuidString.lowercased()

        for (state, route) in [("completed", "/turns"), ("running", "/steer")] {
            for (draft, failed) in [(mixed, false), (mixed, true), (inline, false)] {
                let transport = FakeAgentTransport()
                let snapshot = try AgentIntegrationTests.fixture(state: state, result: true)
                try await transport.reply("/v1/providers", .array([.object([
                    "id": .string("deepseek"), "name": .string("Test"), "connected": .bool(true)])]))
                try await transport.reply(path, snapshot)
                if failed { await transport.fail(path + route) }
                else { try await transport.reply(path + route, .object(["operationID": .string(operationID)])) }
                let provider = AgentAccounts(api: AgentAPI(transport: transport))
                try await provider.refreshConnections()
                let store = ChatStore(provider: provider)
                defer { store.closePresentation() }
                store.installModels([ChatModel(id: "deepseek/test", name: "Test")])
                try store.apply(snapshot.decoded(AgentSnapshot.self))
                store.composerDraft = draft
                try expect(store.draft.utf8.elementsEqual(expanded.utf8))

                store.send()
                await store.waitUntilIdle()

                let posts = await transport.requests.filter { $0.method == "POST" }
                guard posts.map(\.path) == [path + route], let data = posts.first?.body else {
                    throw CheckFailure(description: "Expected exactly one POST to \(route) with a body")
                }
                let body = try JSONDecoder().decode(AgentJSON.self, from: data)
                // String equality alone would allow normalization of the pasted combining mark.
                try expect(body["text"].string?.utf8.elementsEqual(expanded.utf8) == true)
                guard case .object(let fields) = body else { throw CheckFailure(description: "Expected a request object") }
                if draft == mixed {
                    try expect(try body["pasteRanges"].decoded([MessagePasteRange].self) == ranges)
                } else {
                    try expect(fields["pasteRanges"] == nil)
                }
                try expect(fields["operationID"] == (route == "/steer" ? .string(operationID) : nil))

                let badges = store.composerDraft.parts.compactMap { part -> String? in
                    guard case .paste(let raw) = part else { return nil }
                    return raw
                }
                try expect((store.error != nil) == failed)
                try expect(badges == (failed ? [first, second] : []))
                try expect(store.draft.utf8.elementsEqual((failed ? expanded : "").utf8))
            }
        }
        try checkHistoryAndQueue()
    }

    private func checkHistoryAndQueue() throws {
        guard case .object(var snapshot) = try AgentIntegrationTests.fixture() else {
            throw CheckFailure(description: "Expected a snapshot fixture")
        }
        func row(_ role: String) -> AgentJSON {
            .object(["id": .string(UUID().uuidString), "role": .string(role), "text": .string("β雪"),
                     "pasteRanges": .array([.object(["start": .number(2), "length": .number(3)])])])
        }
        snapshot["messages"] = .array([row("user"), row("assistant")])
        snapshot["pendingInput"] = .array([row("user")])
        let decoded = try AgentJSON.object(snapshot).decoded(AgentSnapshot.self)
        var pendingIDs = [String: UUID]()
        let history = try decoded.transcript(images: [:], pendingIDs: &pendingIDs)
        let queue = decoded.queuedMessages(images: [:])
        let expected = [MessagePasteRange(start: 2, length: 3)]
        try expect(history.map(\.pasteRanges) == [expected, []])
        try expect(queue.map(\.pasteRanges) == [expected])

        for message in history {
            let data = try JSONEncoder().encode(message)
            guard case .object(let fields) = try JSONDecoder().decode(AgentJSON.self, from: data) else {
                throw CheckFailure(description: "Expected a serialized message")
            }
            try expect((fields["pasteRanges"] == nil) == message.pasteRanges.isEmpty)
            try expect(try JSONDecoder().decode(Message.self, from: data) == message)
        }
    }
}
