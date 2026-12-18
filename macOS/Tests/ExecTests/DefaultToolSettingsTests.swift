import Foundation

@MainActor struct DefaultToolSettingsTests {
    private func configuration(_ disabled: [String]? = nil) throws -> AgentJSON {
        var config = AgentLibraryConfiguration()
        config.defaultDisabledTools = disabled ?? ["shell"]
        let encoded = try JSONDecoder().decode(AgentJSON.self, from: JSONEncoder().encode(config))
        guard case .object(var fields) = encoded else { throw CheckFailure(description: "Invalid library fixture") }
        if disabled == nil { fields.removeValue(forKey: "defaultDisabledTools") }
        return .object(fields)
    }

    private func waitForDefaults(_ library: ChatLibrary) async throws {
        for _ in 0..<200 {
            if !library.accountBusy {
                try expect(library.error == nil)
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw CheckFailure(description: "Timed out saving default tools")
    }

    func initialAndLegacyDefaultsDisableShell() async throws {
        let transport = FakeAgentTransport()
        let suite = "exec-default-tools-\(UUID())"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let library = ChatLibrary(provider: AgentAccounts(api: AgentAPI(transport: transport)), preferences: preferences)
        defer { library.closePresentations() }
        try expect(AgentLibraryConfiguration().defaultDisabledTools == ["shell"])
        try expect(library.defaultDisabledTools == ["shell"] && library.current.disabledTools == ["shell"])
        let legacy = try configuration()
        let successors = ["create_illustration", "edit_file", "read_file", "show_file"]
        let optOut = try configuration(["show_visual", "read_html"])
        try expect(try optOut.decoded(AgentLibraryConfiguration.self).defaultDisabledTools == successors)
        let metadata: AgentJSON = .object(["disabledTools": .array([.string("show_visual")]),
                                           "manuallyNamed": .bool(false), "activityAt": .number(0)])
        try expect(try metadata.decoded(AgentMetadata.self).disabledTools == successors)
        try expect(try legacy.decoded(AgentLibraryConfiguration.self).defaultDisabledTools == ["shell"])
        try await transport.reply("/v1/library", legacy)
        try await transport.reply("/v1/providers", .array([]))
        try await transport.reply("/v1/conversations", .array([]))
        try await library.restore()
        try expect(library.defaultDisabledTools == ["shell"] && library.current.disabledTools == ["shell"])
        library.setDefaultToolEnabled("inspect_file", false) // No independent setting.
        library.setDefaultToolEnabled("not-a-tool", false)
        library.setDefaultToolEnabled("shell", false)
        library.setDefaultToolEnabled("read_file", true)
        try expect(!library.accountBusy && library.defaultDisabledTools == ["shell"])
        library.newConversation()
        try expect(library.pendingNewConversation?.disabledTools == ["shell"])
        let writes = await transport.requests.filter { $0.method != "GET" }
        try expect(writes.isEmpty)
    }

    func explicitAllEnabledPersistsAndRestores() async throws {
        let transport = FakeAgentTransport()
        let suite = "exec-default-tools-\(UUID())"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let provider = AgentAccounts(api: AgentAPI(transport: transport))
        let library = ChatLibrary(provider: provider, preferences: preferences)
        defer { library.closePresentations() }
        try await transport.reply("/v1/library", configuration())
        try await transport.reply("/v1/providers", .array([]))
        try await transport.reply("/v1/conversations", .array([]))
        try await library.restore()
        let existing = library.current
        library.newConversation()
        let pending = library.pendingNewConversation!

        let allEnabled = try configuration([])
        let decoded = try allEnabled.decoded(AgentLibraryConfiguration.self)
        let roundtrip = try JSONDecoder().decode(AgentLibraryConfiguration.self, from: JSONEncoder().encode(decoded))
        try expect(roundtrip.defaultDisabledTools.isEmpty)
        try await transport.reply("/v1/library", allEnabled)
        library.setDefaultToolEnabled("shell", true)
        try await waitForDefaults(library)
        try expect(library.defaultDisabledTools.isEmpty)
        try expect(existing.disabledTools == ["shell"] && pending.disabledTools == ["shell"])
        let writes = await transport.requests.filter { $0.method != "GET" }
        try expect(writes.count == 1)
        guard let patch = writes.first, let body = patch.body else { throw CheckFailure(description: "Missing library patch") }
        try expect(patch.method == "PATCH" && patch.path == "/v1/library")
        try expect(try JSONDecoder().decode(AgentJSON.self, from: body) == .object(["defaultDisabledTools": .array([])]))
        library.newConversation()
        try expect(library.pendingNewConversation?.disabledTools.isEmpty == true)

        let reopened = ChatLibrary(provider: provider, preferences: preferences)
        defer { reopened.closePresentations() }
        try await reopened.restore()
        try expect(reopened.defaultDisabledTools.isEmpty && reopened.current.disabledTools.isEmpty)
        reopened.newConversation()
        try expect(reopened.pendingNewConversation?.disabledTools.isEmpty == true)

        for (name, enabled, disabled) in [
            ("create_illustration", false, ["create_illustration"]),
            ("show_file", false, ["create_illustration", "show_file"]),
            ("create_illustration", true, ["show_file"]),
            ("inspect_media", false, ["inspect_media", "show_file"]),
            ("inspect_media", true, ["show_file"])
        ] {
            try await transport.reply("/v1/library", configuration(disabled))
            reopened.setDefaultToolEnabled(name, enabled)
            try await waitForDefaults(reopened)
            guard let body = await transport.requests.last(where: { $0.method == "PATCH" })?.body else {
                throw CheckFailure(description: "Missing default selection patch")
            }
            let patch = try JSONDecoder().decode(AgentJSON.self, from: body)
            try expect(patch["defaultDisabledTools"] == .array(disabled.map(AgentJSON.string)))
            reopened.newConversation()
            try expect(reopened.pendingNewConversation?.disabledTools == Set(disabled))
        }
        let session = reopened.pendingNewConversation!
        session.setToolEnabled("create_illustration", false)
        session.setToolEnabled("show_file", true)
        await session.waitForPendingSave()
        try expect(session.disabledTools == ["create_illustration"] && reopened.defaultDisabledTools == ["show_file"])
        try expect(reopened.current.disabledTools.isEmpty) // Existing session selection is independent.
    }

    func sharedDefaultsOnlyAffectFutureConversations() async throws {
        let transport = FakeAgentTransport()
        let suite = "exec-default-tools-\(UUID())"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let library = ChatLibrary(provider: AgentAccounts(api: AgentAPI(transport: transport)), preferences: preferences)
        defer { library.closePresentations() }
        let existing = library.current
        // Legacy session metadata still means all enabled, independently of library defaults.
        let snapshot = try AgentIntegrationTests.fixture(state: "completed", result: true)
        try existing.apply(snapshot.decoded(AgentSnapshot.self))
        existing.draft = "Keep my draft"
        try await transport.reply("/v1/conversations", .array([snapshot]))
        try await transport.reply(AgentAPI.path(AgentIntegrationTests.conversationID), snapshot)
        library.newConversation()
        let pending = library.pendingNewConversation!
        try expect(existing.disabledTools.isEmpty && pending.disabledTools == ["shell"])

        for disabled in [["delegate", "shell"], ["shell", "unavailable"], []] as [[String]] {
            try await transport.reply("/v1/library", configuration(disabled))
            try await library.refreshSharedState()
            try expect(library.defaultDisabledTools == Set(disabled))
            try expect(library.current === existing && existing.disabledTools.isEmpty)
            try expect(existing.draft == "Keep my draft" && pending.disabledTools == ["shell"])
            library.newConversation()
            try expect(library.pendingNewConversation?.disabledTools == Set(disabled).intersection(SessionTool.names))
        }
        let writes = await transport.requests.filter { $0.method != "GET" }
        try expect(writes.isEmpty)
    }
}
