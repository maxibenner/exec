import Foundation

@MainActor struct ProviderAdditionTests {
    private func providers(deepSeekConnected: Bool) -> AgentJSON {
        .array([.object(["id": .string("openai"), "name": .string("OpenAI"), "connected": .bool(true)]),
                .object(["id": .string("deepseek"), "name": .string("DeepSeek"), "connected": .bool(deepSeekConnected)])])
    }

    func addsOnlyADisconnectedProviderWhileRunningOrSaving() async throws {
        for running in [true, false] {
            let transport = FakeAgentTransport()
            let provider = AgentAccounts(api: AgentAPI(transport: transport))
            try await transport.reply("/v1/providers", providers(deepSeekConnected: false))
            try await provider.refreshConnections()
            let suite = "exec-provider-addition-\(UUID())"
            let preferences = UserDefaults(suiteName: suite)!
            defer { preferences.removePersistentDomain(forName: suite) }
            let existing = ChatModel(id: "openai/test", name: "Existing model")
            let added = ChatModel(id: "deepseek/new", name: "New model")
            preferences.set(try JSONEncoder().encode([existing]), forKey: "chat.modelCatalog")
            let library = ChatLibrary(provider: provider, preferences: preferences)
            defer { library.closePresentations() }
            let session = library.current
            let panel = ChatPanel(library: library, conversation: session)
            guard case .object(var fields) = try AgentIntegrationTests.fixture(state: running ? "running" : "completed", result: true) else {
                throw CheckFailure(description: "Invalid conversation fixture")
            }
            fields["model"] = .string(existing.id)
            let snapshot = try AgentJSON.object(fields).decoded(AgentSnapshot.self)
            try session.apply(snapshot)
            session.draft = "Keep this draft"
            let messages = session.messages

            var checkpoint: CheckedContinuation<Void, Never>?
            defer { checkpoint?.resume() }
            if !running {
                // Hold an ordinary save at its checkpoint, independent of any turn or navigation.
                try await transport.reply(AgentAPI.path(snapshot.id), .object(fields))
                session.didCheckpoint = { await withCheckedContinuation { checkpoint = $0 } }
                session.scheduleSave()
                try await SessionLifecycleTests.wait("session save checkpoint") { checkpoint != nil }
            }
            try expect(session.busy == running && session.isSaving == !running)
            try expect(library.connectableProviders.map(\.id) == ["deepseek"])
            try await transport.reply("/v1/providers", providers(deepSeekConnected: true))
            let catalog = [existing, added]
            try await transport.reply("/v1/models", .array(catalog.map { .object(["id": .string($0.id), "name": .string($0.name)]) }))
            library.connect(providerID: "deepseek", credential: "test-key")
            try expect(library.authenticating && library.canNavigate && panel.canNavigate && library.connectableProviders.isEmpty)
            if running { try expect(panel.isWorking && panel.canSend) }
            library.connect(providerID: "deepseek", credential: "duplicate")
            try await SessionLifecycleTests.wait("new provider catalog") { library.models == catalog }
            try expect(library.connectionError == nil && library.connectedProviders.count == 2)
            library.connect(providerID: "deepseek", credential: "stale sheet")
            try expect(!library.authenticating && library.canNavigate && library.connectableProviders.isEmpty)
            try expect(library.current === session && session.currentSessionID == snapshot.id)
            try expect(session.busy == running && session.isSaving == !running)
            try expect(session.messages == messages && session.draft == "Keep this draft" && session.selectedModel == existing.id)
            try expect(panel.selectedModel == existing.id && panel.models == catalog)
            if !running {
                checkpoint?.resume(); checkpoint = nil
                await session.waitForPendingSave()
                try expect(!session.isSaving && session.error == nil)
            }
            let writes = await transport.requests.filter { $0.method != "GET" }
            try expect(writes.count == 1 && writes[0].method == "PUT" && writes[0].path == "/v1/providers/deepseek")
            try expect(try JSONDecoder().decode(AgentJSON.self, from: writes[0].body ?? Data()) == .object(["apiKey": .string("test-key")]))
        }
    }
}
