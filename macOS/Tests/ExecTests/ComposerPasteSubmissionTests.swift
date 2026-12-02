import Foundation

@MainActor struct ComposerPasteSubmissionTests {
    func turnsAndSteeringSubmitPastesVerbatim() async throws {
        let first = "\tCafe\u{301}\r\n雪  "
        let second = "  👩🏽‍💻\nβ\t"
        let draft = ComposerDraft(parts: [
            .text("  before "), .paste(first), .text(" between "), .paste(second), .text(" after\t\n")
        ])
        let expanded = "  before \(first) between \(second) after\t\n"
        let path = AgentAPI.path(AgentIntegrationTests.conversationID)
        let operationID = AgentIntegrationTests.operationID.uuidString.lowercased()

        for (state, route) in [("completed", "/turns"), ("running", "/steer")] {
            for failed in [false, true] {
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
                if route == "/steer" { try expect(body["operationID"].string == operationID) }

                let badges = store.composerDraft.parts.compactMap { part -> String? in
                    guard case .paste(let raw) = part else { return nil }
                    return raw
                }
                try expect((store.error != nil) == failed)
                try expect(badges == (failed ? [first, second] : []))
                try expect(store.draft.utf8.elementsEqual((failed ? expanded : "").utf8))
            }
        }
    }
}
