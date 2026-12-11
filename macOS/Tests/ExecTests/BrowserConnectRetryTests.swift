import Foundation

/// Cancellation is acknowledged immediately, but the test controls when the service releases the old attempt.
private actor BrowserRetryTransport: AgentTransport {
    let other = FakeAgentTransport()
    private let holdFirstChallenge: Bool
    private var afterKey: AgentJSON?
    func onKeyInstalled(providers: AgentJSON) { afterKey = providers }
    private var release: CheckedContinuation<Void, Never>?
    private(set) var writes: [FakeAgentTransport.Request] = []
    private var number = 0
    private var state = "running"
    init(holdFirstChallenge: Bool) { self.holdFirstChallenge = holdFirstChallenge }
    var challengeHeld: Bool { release != nil }
    func releaseChallenge() { release?.resume(); release = nil }
    func settle(_ state: String) { self.state = state }

    func request(_ method: String, _ path: String, body: Data?) async throws -> Data {
        if method != "GET" { writes.append(.init(method: method, path: path, body: body)) }
        let value: AgentJSON
        if path.hasSuffix("/connect") {
            number += 1
            state = "running"
            let id = String(number)
            if number == 1 && holdFirstChallenge { await withCheckedContinuation { release = $0 } }
            value = .object(["attempt": .object(["id": .string(id)]), "authorizationUrl": .string("https://example.test/\(id)")])
        } else if path == "/v1/connection-attempt" {
            value = .object(["id": .string(String(number)), "state": .string(state), "error": .string("Attempt \(number) \(state)")])
        } else if path == "/v1/connection-attempt/cancel" {
            value = .object(["accepted": .bool(true)])
        } else if method == "PUT", path == "/v1/providers/deepseek", let afterKey {
            try await other.reply("/v1/providers", afterKey)
            value = afterKey
        } else { return try await other.request(method, path, body: body) }
        return try JSONEncoder().encode(value)
    }
    nonisolated func events(_ method: String, _ path: String, body: Data?) -> AsyncThrowingStream<Data, Error> {
        other.events(method, path, body: body)
    }
}

@MainActor struct BrowserConnectRetryTests {
    private let start = "/v1/providers/openai/connect", cancel = "/v1/connection-attempt/cancel"
    private func providers(openAI: Bool = false, deepSeek: Bool = false) -> AgentJSON {
        .array([.object(["id": .string("openai"), "name": .string("OpenAI"), "connected": .bool(openAI)]),
                .object(["id": .string("deepseek"), "name": .string("DeepSeek"), "connected": .bool(deepSeek)])])
    }

    func replacesSlowChallengeAndReportsCurrentError() async throws {
        let transport = BrowserRetryTransport(holdFirstChallenge: true)
        var opened: [String] = []
        let provider = AgentAccounts(api: AgentAPI(transport: transport), openBrowser: { opened.append($0.lastPathComponent); return true })
        try await transport.other.reply("/v1/providers", providers())
        try await provider.refreshConnections()
        let suite = "exec-browser-retry-\(UUID())", preferences = UserDefaults(suiteName: suite)!
        let library = ChatLibrary(provider: provider, preferences: preferences)
        defer { library.closePresentations(); preferences.removePersistentDomain(forName: suite) }
        library.connect(providerID: "openai")
        try await SessionLifecycleTests.wait("first challenge") { await transport.challengeHeld }
        try expect(!library.showsConnectionProgress && library.hasRunningOperations && !library.canManageProviders)
        try expect(library.addableProviders.map(\.id) == ["openai", "deepseek"] && library.connectableProviders == library.addableProviders)
        library.disconnect(providerID: "deepseek"); library.renameProvider("openai", displayName: "Unexpected")
        library.connect(providerID: "openai")
        await transport.releaseChallenge()
        try await SessionLifecycleTests.wait("old challenge cancelled") { await transport.writes.count == 2 }
        let retiring = await transport.writes
        try expect(retiring.map(\.path) == [start, cancel] && opened.isEmpty)
        try expect(try JSONDecoder().decode(AgentJSON.self, from: retiring[1].body!) == .object(["operationID": .string("1")]))
        try expect(library.connectableProviders.count == 2 && !library.canManageProviders)
        library.connect(providerID: "openai") // Clicks during teardown coalesce into the latest request.
        await transport.settle("interrupted")
        try await SessionLifecycleTests.wait("new browser opened") { opened == ["2"] }
        try expect(library.connectionError == nil && !library.showsConnectionProgress && library.connectableProviders.count == 2)
        library.connect(providerID: "openai")
        try await SessionLifecycleTests.wait("opened challenge cancelled") { await transport.writes.count == 4 }
        await transport.settle("interrupted")
        try await SessionLifecycleTests.wait("fresh authorization URL") { opened == ["2", "3"] }
        await transport.settle("failed")
        try await SessionLifecycleTests.wait("current error") { !library.authenticating }
        try expect(library.connectionError == "Attempt 3 failed" && library.canManageProviders)
        let writes = await transport.writes
        try expect(writes.map(\.path) == [start, cancel, start, cancel, start])
        try expect(try JSONDecoder().decode(AgentJSON.self, from: writes[3].body!) == .object(["operationID": .string("2")]))
    }

    func switchesProviderOrKeepsCompletedAccount() async throws {
        for switchToKey in [true, false] {
            let transport = BrowserRetryTransport(holdFirstChallenge: false)
            var opened = 0
            let provider = AgentAccounts(api: AgentAPI(transport: transport), openBrowser: { _ in opened += 1; return true })
            // Named additions route through an already-connected base account.
            let initial = providers(openAI: true)
            try await transport.other.reply("/v1/providers", initial)
            try await provider.refreshConnections()
            let suite = "exec-browser-switch-\(UUID())", preferences = UserDefaults(suiteName: suite)!
            let library = ChatLibrary(provider: provider, preferences: preferences)
            defer { library.closePresentations(); preferences.removePersistentDomain(forName: suite) }
            library.connect(providerID: "openai", displayName: "Work")
            try await SessionLifecycleTests.wait("browser opened") { opened == 1 }
            if switchToKey { library.connect(providerID: "deepseek", credential: "test-key") }
            else { library.connect(providerID: "openai", displayName: "Work") }
            try await SessionLifecycleTests.wait("cancel acknowledged") { await transport.writes.count == 2 }
            if switchToKey {
                await transport.onKeyInstalled(providers: providers(openAI: true, deepSeek: true))
                await transport.settle("interrupted")
            } else {
                let work = AgentJSON.object(["id": .string("openai-work"), "name": .string("Work"), "connected": .bool(true)])
                try await transport.other.reply("/v1/providers", .array(initial.array + [work]))
                await transport.settle("completed")
            }
            try await SessionLifecycleTests.wait("replacement settled") { !library.authenticating }
            let writes = await transport.writes
            try expect(writes.map(\.path) == (switchToKey ? [start, cancel, "/v1/providers/deepseek"] : [start, cancel]))
            if switchToKey {
                try expect(writes.last?.method == "PUT" && library.connectedProviders.map(\.id) == ["openai", "deepseek"])
                try expect(try JSONDecoder().decode(AgentJSON.self, from: writes.last!.body!) == .object(["apiKey": .string("test-key")]))
            } else { try expect(library.connectedProviders.map(\.id) == ["openai", "openai-work"]) }
            try expect(library.connectionError == nil && opened == 1)
        }
    }
}
