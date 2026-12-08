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

extension ProviderAdditionTests {
    private func status(_ id: String, _ name: String, connected: Bool = true) -> AgentJSON {
        .object(["id": .string(id), "name": .string(name), "connected": .bool(connected), "manageable": .bool(true)])
    }

    func namedAccountsKeepModelRouting() async throws {
        let transport = FakeAgentTransport()
        let provider = AgentAccounts(api: AgentAPI(transport: transport))
        let suite = "exec-provider-accounts-\(UUID())", preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let library = ChatLibrary(provider: provider, preferences: preferences)
        defer { library.closePresentations() }
        let id = "deepseek-0123456789abcdef0123456"
        let primary = status("deepseek", "DeepSeek")
        try await transport.reply("/v1/providers", .array([primary]))
        try await provider.refreshConnections()
        guard let add = library.addableProviders.first else { throw CheckFailure(description: "Missing add action") }
        try expect(library.suggestedProviderName(for: add) == "DeepSeek 2")
        let models = [ChatModel(id: "deepseek/chat", name: "Chat"), ChatModel(id: "\(id)/chat", name: "Chat")]
        try await transport.reply("/v1/models", .array(models.map { .object(["id": .string($0.id), "name": .string($0.name)]) }))
        try await transport.reply("/v1/providers", .array([primary, status(id, "DeepSeek 2")]))
        library.connect(providerID: add.id, credential: "test-key", displayName: " DeepSeek 2 ")
        try await SessionLifecycleTests.wait("additional account models") { library.models == models }
        try expect(library.suggestedProviderName(for: add) == "DeepSeek 3")
        try expect(library.modelGroups.map(\.id) == ["deepseek", id])
        try expect(library.modelPickerLabel(for: models[1]) == "Chat — DeepSeek 2")
        try expect(provider.connections.last?.authentication == .apiKey && provider.connections.last?.balanceIdentity == id)

        let panel = ChatPanel(library: library, conversation: library.current)
        panel.selectedModel = models[1].id
        try expect(library.current.requestModelID == models[1].id)
        // PATCH returns the new list; the GET fixture deliberately still has the old name.
        try await transport.reply("/v1/providers/\(id)", .array([primary, status(id, "Research")]))
        library.renameProvider(id, displayName: "Research")
        try await SessionLifecycleTests.wait("renamed model label") { library.modelPickerLabel(for: models[1]) == "Chat — Research" }
        try expect(panel.selectedModel == models[1].id && library.current.requestModelID == models[1].id)

        try await transport.reply("/v1/providers", .array([primary, status(id, "Research")]))
        library.reconnectProvider(id, credential: "replacement-test-key")
        try await SessionLifecycleTests.wait("reconnect settled") { !library.accountBusy }
        try expect(library.connectionError == nil && provider.isModelAvailable(models[0].id) && provider.isModelAvailable(models[1].id))
        let writes = await transport.requests.filter { $0.method != "GET" }
        try expect(writes.map(\.method) == ["PUT", "PATCH", "PUT"])
        try expect(writes.map(\.path) == ["/v1/providers/deepseek", "/v1/providers/\(id)", "/v1/providers/\(id)"])
        try expect(try writes.map { try JSONDecoder().decode(AgentJSON.self, from: $0.body ?? Data()) } == [
            .object(["apiKey": .string("test-key"), "display_name": .string("DeepSeek 2")]),
            .object(["display_name": .string("Research")]), .object(["apiKey": .string("replacement-test-key")])
        ])
    }

    func browserAccountsWaitForCompletion() async throws {
        let transport = FakeAgentTransport()
        let provider = AgentAccounts(api: AgentAPI(transport: transport), openBrowser: { _ in true })
        let id = "openai-0123456789abcdef0123456", attempt = UUID().uuidString
        let primary = status("openai", "OpenAI"), duplicate = status(id, "Work")
        let state = "/v1/connection-attempt", challenge = AgentJSON.object([
            "attempt": .object(["id": .string(attempt)]), "authorizationUrl": .string("https://example.test/authorize")
        ])
        try await transport.reply("/v1/providers", .array([primary]))
        try await transport.reply("/v1/providers/openai/connect", challenge)
        try await transport.reply(state, .object(["id": .string(attempt), "state": .string("running")]))
        try await provider.refreshConnections()
        let connecting = Task { try await provider.connect(id: "openai", credential: nil, displayName: "Work") }
        defer { connecting.cancel() }
        try await SessionLifecycleTests.wait("OAuth polling") { await transport.requests.contains { $0.path == state } }
        try expect(provider.connections.map(\.id) == ["openai"])
        try await transport.reply("/v1/providers", .array([primary, duplicate]))
        try await transport.reply(state, .object(["id": .string(attempt), "state": .string("completed")]))
        try await connecting.value
        try expect(provider.connections.map(\.id) == ["openai", id])
        try expect(provider.connections.last?.supportsImageGeneration == true && provider.connections.last?.webSearch == .model)

        try await transport.reply("/v1/providers/\(id)/connect", challenge)
        try await provider.connect(id: id, credential: nil, displayName: nil)
        let posts = await transport.requests.filter { $0.method == "POST" }
        try expect(posts.map(\.path) == ["/v1/providers/openai/connect", "/v1/providers/\(id)/connect"])
        try expect(try posts.map { try JSONDecoder().decode(AgentJSON.self, from: $0.body ?? Data()) } == [
            .object(["display_name": .string("Work")]), .object([:])
        ])
        try expect(provider.effectiveSearchModel("openai/chat", for: "\(id)/chat") == nil)
        try expect(provider.effectiveSearchModel("\(id)/search", for: "\(id)/chat") == "\(id)/search")

        let suite = "exec-provider-usage-\(UUID())", preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let library = ChatLibrary(provider: provider, preferences: preferences)
        defer { library.closePresentations() }
        for (accountID, percent) in [("openai", 10.0), (id, 80.0)] {
            try await transport.reply("/v1/providers/\(accountID)/usage", .object(["windows": .array([.object([
                "durationSeconds": .number(18000), "usedPercent": .number(percent), "resetsAt": .number(1234)
            ])])]))
            await library.refreshAccountUsage(for: accountID)
        }
        try expect(library.accountUsageReport(for: "openai")?.usage.windows.first?.usedPercent == 10)
        try expect(library.accountUsageReport(for: id)?.usage.windows.first?.usedPercent == 80)
    }
}
