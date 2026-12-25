import Foundation

/// Publish the next saved snapshot only when its write arrives, not while an observer
/// is still reading the previous policy. All I/O remains in the existing fake transport.
private actor SessionToolTransport: AgentTransport {
    nonisolated let responses = FakeAgentTransport()
    private var nextSnapshot: AgentJSON?
    private var pauseNextSave = false
    private var heldSave: CheckedContinuation<Void, Never>?
    var isSavePaused: Bool { heldSave != nil }
    func saveNext(_ snapshot: AgentJSON, pause: Bool = false) {
        nextSnapshot = snapshot
        pauseNextSave = pause
    }
    func resumeSave() { heldSave?.resume(); heldSave = nil }
    func request(_ method: String, _ path: String, body: Data?) async throws -> Data {
        if method == "POST" || method == "PATCH", let snapshot = nextSnapshot {
            nextSnapshot = nil
            let pause = pauseNextSave
            pauseNextSave = false
            try await responses.reply(path, snapshot)
            let id = try snapshot.decoded(AgentSnapshot.self).id
            try await responses.reply(AgentAPI.path(id), snapshot)
            let data = try await responses.request(method, path, body: body)
            if pause { await withCheckedContinuation { heldSave = $0 } }
            return data
        }
        return try await responses.request(method, path, body: body)
    }
    nonisolated func events(_ method: String, _ path: String, body: Data?) -> AsyncThrowingStream<Data, Error> {
        responses.events(method, path, body: body)
    }
}

@MainActor struct SessionToolSelectionTests {
    private let names = SessionTool.names

    private func snapshot(disabled: [String]? = nil, ask: [String]? = nil, state: String = "completed", child: Bool = false) throws -> AgentJSON {
        guard case .object(var fields) = try AgentIntegrationTests.fixture(state: state, result: state != "awaiting_approval"),
              case .object(var metadata) = fields["metadata"] else {
            throw CheckFailure(description: "Invalid session tool fixture")
        }
        if let disabled { metadata["disabledTools"] = .array(disabled.map { .string($0) }) }
        if let ask { metadata["askTools"] = .array(ask.map(AgentJSON.string)) }
        if child {
            metadata["parent"] = .object([
                "sessionId": .string(UUID().uuidString),
                "operationId": .string(AgentIntegrationTests.operationID.uuidString),
                "toolCallId": .string("delegate-call")])
        }
        fields["metadata"] = .object(metadata)
        return .object(fields)
    }

    private func disabledNames(in request: FakeAgentTransport.Request) throws -> Set<String> {
        guard let body = request.body else { throw CheckFailure(description: "Missing tool selection request body") }
        let value = try JSONDecoder().decode(AgentJSON.self, from: body)
        guard case .array(let entries) = value["disabledTools"] else {
            throw CheckFailure(description: "Tool selection must be an explicit array, including when empty")
        }
        let strings = entries.compactMap(\.string)
        try expect(strings.count == entries.count && Set(strings).count == strings.count)
        return Set(strings)
    }

    func defaultsAndAllToolNames() async throws {
        let transport = FakeAgentTransport()
        let provider = AgentAccounts(api: AgentAPI(transport: transport))
        let store = ChatStore(provider: provider)
        defer { store.closePresentation() }
        try expect(store.disabledTools.isEmpty && store.canSelectTools && !store.isSubagent)
        for capability in ToolCapability.allCases {
            store.setPermission(capability, .off)
            await store.waitForPendingSave()
        }
        try expect(store.disabledTools == Set(names))
        for capability in ToolCapability.allCases {
            store.setPermission(capability, .allow)
            await store.waitForPendingSave()
        }
        try expect(store.disabledTools.isEmpty && store.autoApproveTools)
        let inherited = ChatStore(provider: provider, defaultAutoApproveTools: false, disabledTools: ["shell", "future_tool"])
        defer { inherited.closePresentation() }
        try expect(inherited.disabledTools == ["shell", "future_tool"] && !inherited.autoApproveTools)
        let requests = await transport.requests
        try expect(requests.isEmpty) // Local choices need neither a workspace nor a live connection.
    }

    func snapshotsReplaceSelectionAndSupportLegacyMetadata() throws {
        let store = ChatStore(provider: AgentAccounts(api: AgentAPI(transport: FakeAgentTransport())), disabledTools: ["shell"])
        defer { store.closePresentation() }
        let legacy = try snapshot().decoded(AgentSnapshot.self)
        try expect(legacy.metadata.disabledTools == nil)
        try store.apply(legacy)
        try expect(store.disabledTools.isEmpty && store.canSelectTools)
        try store.apply(snapshot(disabled: names).decoded(AgentSnapshot.self))
        try expect(store.disabledTools == Set(names))
        try store.apply(snapshot(disabled: ["show_file"]).decoded(AgentSnapshot.self))
        try expect(store.disabledTools == ["show_file"])
        try store.apply(snapshot(disabled: []).decoded(AgentSnapshot.self))
        try expect(store.disabledTools.isEmpty)
        try store.apply(snapshot(disabled: ["shell"]).decoded(AgentSnapshot.self))
        try store.apply(legacy)
        try expect(store.disabledTools.isEmpty) // Missing metadata clears, rather than retaining stale policy.
    }

    func creationAndReenablePersistThroughNormalSave() async throws {
        let transport = SessionToolTransport()
        let provider = AgentAccounts(api: AgentAPI(transport: transport))
        let store = ChatStore(provider: provider, defaultAutoApproveTools: false, disabledTools: ["edit_file"])
        defer { store.closePresentation() }
        store.selectedModel = "deepseek/test"
        store.systemPrompt = "Keep this prompt"
        try store.setInitialWorkspace(Workspace(root: URL(fileURLWithPath: "/tmp")))
        let path = AgentAPI.path(AgentIntegrationTests.conversationID)
        let created = try snapshot(disabled: ["edit_file", "shell"])
        await transport.saveNext(created)
        store.setPermission(.terminal, .off)
        await store.waitForPendingSave()
        try expect(store.currentSessionID == AgentIntegrationTests.conversationID && !store.hasUnsavedChanges)
        try expect(store.disabledTools == ["edit_file", "shell"] && store.error == nil)
        var writes = await transport.responses.requests.filter { $0.method != "GET" }
        try expect(writes.count == 1)
        guard let create = writes.first else { throw CheckFailure(description: "Missing session creation") }
        try expect(create.method == "POST" && create.path == "/v1/conversations")
        try expect(try disabledNames(in: create) == ["edit_file", "shell"])
        let createBody = try JSONDecoder().decode(AgentJSON.self, from: create.body!)
        try expect(createBody["askTools"] == .array([.string("generate_image"), .string("take_screenshot")]))

        // Replacement preserves other disabled tools; the last re-enable sends [], not omission.
        for disabled in [["edit_file"], []] as [[String]] {
            let saved = try snapshot(disabled: disabled)
            await transport.saveNext(saved)
            store.setPermission(disabled.isEmpty ? .editFiles : .terminal, .ask)
            await store.waitForPendingSave()
            // A snapshot reconciliation can hand the save to the idle command drain.
            try await waitForSave(store)
            try expect(store.disabledTools == Set(disabled) && !store.hasUnsavedChanges && store.error == nil)
            writes = await transport.responses.requests.filter { $0.method != "GET" }
            guard let patch = writes.last else { throw CheckFailure(description: "Missing selection update") }
            try expect(patch.method == "PATCH" && patch.path == path)
            try expect(try disabledNames(in: patch) == Set(disabled))
            let reopened = ChatStore(provider: provider, disabledTools: ["future_tool"])
            defer { reopened.closePresentation() }
            try reopened.apply(saved.decoded(AgentSnapshot.self))
            try expect(reopened.disabledTools == Set(disabled))
        }
        try expect(writes.count == 3 && !store.autoApproveTools)
    }

    private func waitForSave(_ store: ChatStore) async throws {
        for _ in 0..<200 {
            if !store.busy && !store.isSaving { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw CheckFailure(description: "Timed out saving tool selection")
    }

    func rememberedApprovalsMergeWithQueuedEdits() async throws {
        for (decision, approved, remember) in [(ToolApprovalState.Decision.allowForSession, true, true),
                                                (.alwaysDeny, false, true), (.allowOnce, true, false)] {
            let transport = SessionToolTransport()
            let store = ChatStore(provider: AgentAccounts(api: AgentAPI(transport: transport)))
            defer { store.closePresentation() }
            let initial = try snapshot(disabled: ["future"], ask: ["shell", "read_file"], state: "awaiting_approval")
            try store.apply(initial.decoded(AgentSnapshot.self))
            let live = try snapshot(disabled: ["future"], ask: ["read_file", "shell"] + ToolCapability.web.tools, state: "awaiting_approval")
            await transport.saveNext(live)
            store.setPermission(.web, .ask)
            await store.waitForPendingSave()
            try expect(store.tools.pendingApproval?.id == AgentIntegrationTests.approvalID)
            let disabled = approved ? ["future"] : ["future", "shell"]
            let ask = remember ? ["read_file"] : ["read_file", "shell"]
            let saved = try snapshot(disabled: disabled, ask: ask + ToolCapability.web.tools)
            await transport.saveNext(saved)
            store.tools.resolveApproval(id: AgentIntegrationTests.approvalID, decision: decision)
            try await SessionLifecycleTests.wait("approval acknowledged") { store.tools.pendingApproval == nil }
            let requests = await transport.responses.requests.filter { $0.method != "GET" }
            try expect(requests.count == 2 && requests[0].method == "PATCH" && requests[1].path.hasSuffix("/approvals"))
            let body = try JSONDecoder().decode(AgentJSON.self, from: requests[1].body!)
            try expect(body["approved"] == .bool(approved) && body["remember"] == .bool(remember))
            try store.apply(saved.decoded(AgentSnapshot.self))
            try await waitForSave(store)
            try expect(store.disabledTools == Set(disabled) && store.error == nil)
            try expect(store.permissions.isMixed(.readFiles) && store.permissions[.web] == .ask)
        }
    }

    func rememberedPermissionsSurvivePendingSettings() async throws {
        let transport = FakeAgentTransport()
        let store = ChatStore(provider: AgentAccounts(api: AgentAPI(transport: transport)))
        defer { store.closePresentation() }
        try store.apply(snapshot(ask: ["shell"], state: "running").decoded(AgentSnapshot.self))
        store.systemPrompt = "Pending prompt"
        store.scheduleSave()
        let terminal = try snapshot(ask: [])
        guard case .object(var saved) = terminal, case .object(var config) = saved["configuration"],
              case .object(var settings) = config["settings"] else { throw CheckFailure(description: "Invalid fixture") }
        settings["systemPrompt"] = .string(store.systemPrompt)
        config["settings"] = .object(settings)
        saved["configuration"] = .object(config)
        let path = AgentAPI.path(AgentIntegrationTests.conversationID)
        try await transport.reply(path + "/settings", .object(saved))
        try await transport.reply(path, .object(saved))
        try store.apply(terminal.decoded(AgentSnapshot.self))
        try await waitForSave(store)
        let writes = await transport.requests.filter { $0.method != "GET" }
        try expect(writes.count == 1 && writes[0].path == path + "/settings")
        try expect(store.askTools.isEmpty && store.permissions[.terminal] == .allow && store.error == nil)
    }

    func activeSelectionsApplyImmediately() async throws {
        for (active, terminal) in [("running", "completed"), ("awaiting_approval", "interrupted"), ("cancelling", "failed")] {
            let transport = SessionToolTransport()
            let store = ChatStore(provider: AgentAccounts(api: AgentAPI(transport: transport)))
            defer { store.closePresentation() }
            let initial = try snapshot(disabled: ["shell"], state: active).decoded(AgentSnapshot.self)
            try store.apply(initial)
            let approval = store.tools.pendingApproval?.id
            await transport.saveNext(try snapshot(disabled: ["shell", "show_file"], state: active))
            try expect(store.canSelectTools)
            store.setPermission(.terminal, .ask)
            store.setPermission(.previews, .off)
            store.setPermission(.terminal, .off) // Reconciles to disabled, not two queued mutations.
            store.setPermission(.images, .off)
            store.setPermission(.images, .ask)
            try expect(store.disabledTools == ["shell", "show_file"] && store.canSelectTools)
            try expect(!store.hasUnsavedChanges && store.isSaving && store.error == nil)
            try store.apply(initial) // Streaming/approval snapshots must not overwrite the selection.
            await store.waitForPendingSave()
            let before = await transport.responses.requests.filter { $0.method == "PATCH" }
            try expect(before.count == 1 && store.disabledTools == ["shell", "show_file"])
            try expect(store.tools.pendingApproval?.id == approval)

            let saved = try snapshot(disabled: ["shell", "show_file"], state: terminal)
            try await transport.responses.reply(AgentAPI.path(initial.id), saved)
            var commandSawSelection = false
            store.whenIdle("after-selection") {
                let writes = await transport.responses.requests.filter { $0.method == "PATCH" }
                if writes.count == 1 {
                    commandSawSelection = try self.disabledNames(in: writes[0]) == ["shell", "show_file"]
                }
            }
            try store.apply(saved.decoded(AgentSnapshot.self))
            try await waitForSave(store)
            let writes = await transport.responses.requests.filter { $0.method != "GET" }
            try expect(writes.count == 1 && commandSawSelection)
            try expect(writes[0].method == "PATCH" && writes[0].path == AgentAPI.path(initial.id))
            try expect(try disabledNames(in: writes[0]) == ["shell", "show_file"])
            try expect(store.disabledTools == ["shell", "show_file"] && !store.hasUnsavedChanges && store.error == nil)
        }
    }

    func netUnchangedSelectionDoesNotWrite() async throws {
        let transport = FakeAgentTransport()
        let store = ChatStore(provider: AgentAccounts(api: AgentAPI(transport: transport)))
        defer { store.closePresentation() }
        try store.apply(snapshot(disabled: ["shell"], state: "running").decoded(AgentSnapshot.self))
        store.setPermission(.terminal, .ask)
        store.setPermission(.terminal, .off)
        store.setPermission(.images, .off)
        store.setPermission(.images, .ask)
        let terminal = try snapshot(disabled: ["shell"])
        try await transport.reply(AgentAPI.path(AgentIntegrationTests.conversationID), terminal)
        try store.apply(terminal.decoded(AgentSnapshot.self))
        try await waitForSave(store)
        let writes = await transport.requests.filter { $0.method != "GET" }
        try expect(writes.isEmpty && store.disabledTools == ["shell"] && store.error == nil)
    }

    func selectionsDuringSaveKeepLatestChoice() async throws {
        let transport = SessionToolTransport()
        let store = ChatStore(provider: AgentAccounts(api: AgentAPI(transport: transport)))
        defer { store.closePresentation() }
        try store.apply(snapshot().decoded(AgentSnapshot.self))
        await transport.saveNext(try snapshot(disabled: ["shell"]), pause: true)
        store.setPermission(.terminal, .off)
        for _ in 0..<200 {
            if await transport.isSavePaused { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let paused = await transport.isSavePaused
        let selectableWhileSaving = store.isSaving && store.canSelectTools
        store.setPermission(.previews, .off)
        store.setPermission(.terminal, .ask)
        store.setPermission(.images, .off)
        store.setPermission(.images, .ask)
        await transport.saveNext(try snapshot(disabled: ["show_file"]))
        await transport.resumeSave()
        await store.waitForPendingSave()
        try expect(paused && selectableWhileSaving)
        let writes = await transport.responses.requests.filter { $0.method != "GET" }
        try expect(writes.count == 2)
        try expect(try disabledNames(in: writes[0]) == ["shell"])
        try expect(try disabledNames(in: writes[1]) == ["show_file"])
        try expect(store.disabledTools == ["show_file"] && store.error == nil && !store.hasUnsavedChanges)
    }

    func failedSelectionSaveIsNotRetried() async throws {
        let transport = FakeAgentTransport()
        let store = ChatStore(provider: AgentAccounts(api: AgentAPI(transport: transport)))
        defer { store.closePresentation() }
        try store.apply(snapshot(state: "running").decoded(AgentSnapshot.self))
        await transport.fail(AgentAPI.path(AgentIntegrationTests.conversationID))
        store.setPermission(.terminal, .off)
        await store.waitForPendingSave()
        let terminal = try snapshot().decoded(AgentSnapshot.self)
        try store.apply(terminal)
        try await waitForSave(store)
        try expect(store.hasUnsavedChanges && !store.canSelectTools && store.error != nil)
        try store.apply(terminal)
        store.setPermission(.images, .off)
        for _ in 0..<5 { await Task.yield() }
        let writes = await transport.requests.filter { $0.method != "GET" }
        try expect(writes.count == 1 && store.disabledTools == ["shell"])
    }

    func childrenCannotToggle() async throws {
        for state in ["completed", "running"] {
            let transport = FakeAgentTransport()
            let store = ChatStore(provider: AgentAccounts(api: AgentAPI(transport: transport)))
            defer { store.closePresentation() }
            try store.apply(snapshot(disabled: ["shell"], state: state, child: true).decoded(AgentSnapshot.self))
            try expect(store.isSubagent && !store.canSelectTools)
            store.setPermission(.terminal, .ask)
            store.setPermission(.previews, .off)
            await store.waitForPendingSave()
            try expect(store.disabledTools == ["shell"])
            let writes = await transport.requests.filter { $0.method != "GET" }
            try expect(writes.isEmpty)
        }
    }

    func newConversationsResetSelectionWithoutChangingSource() async throws {
        let transport = FakeAgentTransport()
        let suite = "exec-session-tools-\(UUID())"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let library = ChatLibrary(provider: AgentAccounts(api: AgentAPI(transport: transport)), preferences: preferences)
        defer { library.closePresentations() }
        let source = library.current
        try source.apply(snapshot(disabled: ["shell", "future_tool"]).decoded(AgentSnapshot.self))
        source.draft = "Keep this source draft"
        library.newConversation()
        let next = library.pendingNewConversation!
        await source.waitForPendingSave()
        await next.waitForPendingSave()
        try expect(library.current === source && next !== source && next.disabledTools == ["shell"] && next.canSelectTools)
        next.setPermission(.images, .off)
        await next.waitForPendingSave()
        try expect(next.disabledTools == ["shell", "generate_image"] && source.disabledTools == ["shell", "future_tool"])
        library.newConversation()
        let fresh = library.pendingNewConversation!
        await fresh.waitForPendingSave()
        try expect(library.current === source && fresh !== next && fresh.disabledTools == ["shell"])
        try expect(next.disabledTools == ["shell", "generate_image"] && source.disabledTools == ["shell", "future_tool"])
        try expect(source.workspace?.root.path == "/tmp" && source.currentSessionID == AgentIntegrationTests.conversationID)
        try expect(source.draft == "Keep this source draft" && source.error == nil && library.error == nil)
        try expect(library.openConversations.contains { $0 === source })
        let writes = await transport.requests.filter { $0.method != "GET" }
        try expect(writes.isEmpty)
    }
}
