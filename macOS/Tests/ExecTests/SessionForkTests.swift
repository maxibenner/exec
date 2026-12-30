import Foundation

/// Publish changed snapshots only when the corresponding write arrives, so
/// background reads cannot make a missing pre-fork save appear successful.
private actor ForkSnapshotTransport: AgentTransport {
    nonisolated let responses = FakeAgentTransport()
    private let sourcePath: String
    private let forkPath: String
    private var source: AgentJSON
    private let fork: AgentJSON
    private var updates: [String: AgentJSON] = [:]
    private var forkCreated = false

    init(sourcePath: String, forkPath: String, source: AgentJSON, fork: AgentJSON) {
        self.sourcePath = sourcePath; self.forkPath = forkPath
        self.source = source; self.fork = fork
    }
    func save(_ snapshot: AgentJSON, at path: String) { updates[path] = snapshot }
    func sessionWrites() async -> [FakeAgentTransport.Request] {
        await responses.requests.filter { $0.method != "GET" && $0.path != "/v1/library" }
    }
    func request(_ method: String, _ path: String, body: Data?) async throws -> Data {
        if method == "PATCH", path == "/v1/library" {
            let roots = try [source, fork].map { try $0.decoded(AgentSnapshot.self).id }
            return try await responses.patchLibrary(body, roots: Set(roots))
        }
        if method == "PUT" || method == "PATCH", let updated = updates.removeValue(forKey: path) {
            source = updated
            try await responses.reply(path, updated)
            try await responses.reply(sourcePath, updated)
            try await responses.reply("/v1/conversations", .array(forkCreated ? [source, fork] : [source]))
        }
        if method == "POST", path == sourcePath + "/fork" {
            forkCreated = fork["metadata"]["temporary"] != .bool(true)
            try await responses.reply(path, fork)
            try await responses.reply(forkPath, fork)
            if forkCreated { try await responses.reply("/v1/conversations", .array([source, fork])) }
        }
        if method == "POST", path == forkPath + "/promote",
           case .object(var fields) = fork, case .object(var metadata) = fields["metadata"] {
            metadata["temporary"] = .bool(false)
            fields["metadata"] = .object(metadata)
            try await responses.reply(path, .object(fields))
            let result = try await responses.request(method, path, body: body)
            try await responses.reply(forkPath, .object(fields))
            try await responses.reply("/v1/conversations", .array([source, .object(fields)]))
            return result
        }
        return try await responses.request(method, path, body: body)
    }
    nonisolated func events(_ method: String, _ path: String, body: Data?) -> AsyncThrowingStream<Data, Error> {
        responses.events(method, path, body: body)
    }
}

@MainActor struct SessionForkTests {
    private let sourceID = AgentIntegrationTests.conversationID
    private let forkID = UUID(uuidString: "ffffffff-1111-4111-8111-111111111111")!
    private let sourceSettings = AgentSettings(systemPrompt: "Session prompt", autoApprove: false,
                                               effort: "low", searchModel: "openai/session-search")

    private func snapshot(id: UUID, model: String = "openai/source", settings: AgentSettings,
                          disabled: [String] = ["shell"], state: String = "completed") throws -> AgentJSON {
        guard case .object(var fields) = try AgentIntegrationTests.fixture(state: state, result: state != "awaiting_approval"),
              case .object(var configuration) = fields["configuration"],
              case .object(var metadata) = fields["metadata"] else {
            throw CheckFailure(description: "Expected fork fixture")
        }
        fields["id"] = .string(id.uuidString.lowercased())
        fields["model"] = .string(model)
        configuration["settings"] = try JSONDecoder().decode(AgentJSON.self, from: JSONEncoder().encode(settings))
        fields["configuration"] = .object(configuration)
        metadata["disabledTools"] = .array(disabled.map { .string($0) })
        fields["metadata"] = .object(metadata)
        return .object(fields)
    }
    private func makeLibrary(_ transport: ForkSnapshotTransport, source: AgentJSON,
                             preferences: UserDefaults, inFolder: Bool = false) async throws -> ChatLibrary {
        let efforts = [ChatEffort(id: "low", name: "Low"), ChatEffort(id: "high", name: "High")]
        let models = ["openai/default", "openai/source", "openai/updated"].map {
            ChatModel(id: $0, name: $0, efforts: efforts)
        }
        preferences.set(try JSONEncoder().encode(models), forKey: "chat.modelCatalog")
        var config = AgentLibraryConfiguration()
        if inFolder { config.folders = [AgentSessionFolder(id: UUID(), name: "Project", sessions: [sourceID])] }
        config.defaultModel = "openai/default"
        config.settings = AgentSettings(systemPrompt: "Settings prompt", autoApprove: true,
                                        effort: "high", searchModel: "openai/default-search")
        try await transport.responses.reply("/v1/library", try JSONDecoder().decode(AgentJSON.self, from: JSONEncoder().encode(config)))
        try await transport.responses.reply("/v1/conversations", .array([source]))
        try await transport.responses.reply(AgentAPI.path(sourceID), source)
        let library = ChatLibrary(provider: AgentAccounts(api: AgentAPI(transport: transport)), preferences: preferences)
        try await library.refreshSharedState()
        try library.current.apply(source.decoded(AgentSnapshot.self))
        return library
    }
    private func expectSnapshot(_ store: ChatStore, _ value: AgentJSON) throws {
        let expected = try value.decoded(AgentSnapshot.self)
        var pendingIDs: [String: UUID] = [:]
        try expect(store.currentSessionID == expected.id && store.workspace?.root.path == expected.workspace)
        try expect(store.selectedModel == expected.model && store.selectedEffort == expected.configuration.settings.effort)
        try expect(store.systemPrompt == expected.configuration.settings.systemPrompt)
        try expect(store.searchModel == (expected.configuration.settings.searchModel ?? ""))
        try expect(store.autoApproveTools == expected.configuration.settings.autoApprove)
        try expect(store.permissions == expected.permissions)
        try expect(store.messages == expected.transcript(images: [:], pendingIDs: &pendingIDs))
        try expect(store.contextUsage == expected.contextUsage && !store.needsInitialWorkspaceSelection)
        try expect(store.error == nil && !store.hasUnsavedChanges)
    }

    func forkPreservesReturnedSnapshotInsteadOfDefaults() async throws {
        let sourceSnapshot = try snapshot(id: sourceID, settings: sourceSettings, disabled: ["shell", "show_file"])
        let forkSnapshot = try snapshot(id: forkID, settings: sourceSettings, disabled: ["shell", "show_file"])
        let sourcePath = AgentAPI.path(sourceID), forkPath = AgentAPI.path(forkID)
        let transport = ForkSnapshotTransport(sourcePath: sourcePath, forkPath: forkPath, source: sourceSnapshot, fork: forkSnapshot)
        let suite = "exec-fork-snapshot-\(UUID())"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let library = try await makeLibrary(transport, source: sourceSnapshot, preferences: preferences, inFolder: true)
        defer { library.closePresentations() }
        let source = library.current
        source.draft = "Leave this unsent input in the source"
        library.forkConversation(source)
        await library.waitForNavigation()
        let saved = try await transport.responses.libraryConfiguration()
        try expect(saved.folders.first?.sessions == [forkID, sourceID])
        try expect(library.organizer.membership[forkID] == saved.folders.first?.id)
        let fork = library.current
        try expect(fork !== source && library.error == nil)
        try expectSnapshot(fork, forkSnapshot)
        try expectSnapshot(source, sourceSnapshot)
        try expect(!fork.hasUnsentDraft && source.draft == "Leave this unsent input in the source")
        try expect(library.openConversations.contains { $0 === source })
        // A later normal save must not replace copied settings with Settings defaults.
        try await fork.saveIfIdle()
        let writes = await transport.sessionWrites()
        try expect(writes.count == 1 && writes[0].method == "POST" && writes[0].path == sourcePath + "/fork")
    }

    func investigationContinuesInAnIndependentSession() async throws {
        for running in [true, false] {
            let sourceSnapshot = try snapshot(id: sourceID, settings: sourceSettings)
            let answer = "**Explanation.**", context = "Selected text:\nRun\n\nQuestion:\nWhy?"
            let fork = try InvestigationIntegrationTests.snapshot(sourceSnapshot, id: forkID, answer: running ? nil : answer)
            let sourcePath = AgentAPI.path(sourceID), forkPath = AgentAPI.path(forkID)
            let transport = ForkSnapshotTransport(sourcePath: sourcePath, forkPath: forkPath, source: sourceSnapshot, fork: fork)
            let suite = "exec-investigation-fork-\(UUID())", preferences = UserDefaults(suiteName: suite)!
            defer { preferences.removePersistentDomain(forName: suite) }
            let library = try await makeLibrary(transport, source: sourceSnapshot, preferences: preferences, inFolder: true)
            defer { library.closePresentations() }
            let source = library.current, controller = InvestigationController(), windows = SessionWindows(library: library)
            source.draft = "/fork"
            let anchor = InvestigationAnchor(messageID: source.messages[0].id, surface: "body", range: NSRange(location: 0, length: 3), quote: "Run")
            source.bindInvestigations(controller, mount: UUID(), library: library)
            if running { await transport.responses.failNext(forkPath + "/promote") }
            controller.begin(anchor); controller.submit("Why?"); controller.submit("Duplicate")
            if running {
                // Queue one Continue before creation returns. A failed promotion keeps the same store.
                controller.continueInNewSession()
                controller.continueInNewSession()
                try await SessionLifecycleTests.wait("failed promotion") { controller.continuationError != nil }
                guard case .loading = controller.presentation?.phase else { throw CheckFailure(description: "Lost running investigation") }
            } else {
                try await SessionLifecycleTests.wait("finished investigation") { if case .answer = controller.presentation?.phase { true } else { false } }
            }
            guard let session = library.quickSessions.first else { throw CheckFailure(description: "Missing temporary session") }
            try expect(session.isTemporary && session.busy == running && controller.canContinue)
            try expect(library.current === source && !library.sessionList.contains { $0.id == forkID })
            controller.continueInNewSession { windows.showContinuedInvestigation() }
            controller.continueInNewSession()
            await library.waitForNavigation()
            try expect(windows.sidebarRevealRequest == 1 && windows.composerFocusRequest == 1)
            let saved = try await transport.responses.libraryConfiguration()
            try expect(saved.folders.first?.sessions == [forkID, sourceID])
            try expect(library.organizer.membership[forkID] == saved.folders.first?.id)
            try expect(!controller.isPresented && library.current === session && library.sidebarSelectionID == forkID)
            try expect(!session.isTemporary && library.quickSessions.isEmpty && session.busy == running)
            if running { try expect(session.summary?.operationID == AgentIntegrationTests.operationID) }
            try expect(session.messages.suffix(running ? 1 : 2).map(\.text) == (running ? [context] : [context, answer]))
            try expect(source.draft == "/fork")
            try expectSnapshot(source, sourceSnapshot)
            let writes = await transport.sessionWrites()
            try expect(writes.map(\.path) == [sourcePath + "/fork"] + Array(repeating: forkPath + "/promote", count: running ? 2 : 1))
            try expect(writes.allSatisfy { $0.method == "POST" })
        }
    }

    func forkSavesPendingSourceConfigurationBeforeCopying() async throws {
        for scheduled in [false, true] {
            let initial = try snapshot(id: sourceID, settings: sourceSettings)
            var settings = sourceSettings
            settings.effort = "high"
            settings.systemPrompt = "Pending session prompt"
            settings.searchModel = "openai/pending-search"
            let disabled = scheduled ? ["shell", "show_file"] : ["shell"]
            let saved = try snapshot(id: sourceID, model: "openai/updated", settings: settings, disabled: disabled)
            let copied = try snapshot(id: forkID, model: "openai/updated", settings: settings, disabled: disabled)
            let sourcePath = AgentAPI.path(sourceID), forkPath = AgentAPI.path(forkID)
            let transport = ForkSnapshotTransport(sourcePath: sourcePath, forkPath: forkPath, source: initial, fork: copied)
            await transport.save(try snapshot(id: sourceID, model: "openai/updated", settings: sourceSettings), at: sourcePath + "/model")
            await transport.save(try snapshot(id: sourceID, model: "openai/updated", settings: settings), at: sourcePath + "/settings")
            if scheduled { await transport.save(saved, at: sourcePath) }
            let suite = "exec-fork-pending-\(UUID())"
            let preferences = UserDefaults(suiteName: suite)!
            defer { preferences.removePersistentDomain(forName: suite) }
            let library = try await makeLibrary(transport, source: initial, preferences: preferences)
            defer { library.closePresentations() }
            let source = library.current
            source.draft = "Keep the pending draft"
            source.selectedModel = "openai/updated"
            source.selectedEffort = settings.effort
            source.systemPrompt = settings.systemPrompt
            source.searchModel = settings.searchModel!
            if scheduled { source.setPermission(.previews, .off) }
            // Also cover direct model/effort edits with no scheduled save task to await.
            library.forkConversation(source)
            await library.waitForNavigation()
            try expect(library.current !== source && library.error == nil)
            try expectSnapshot(source, saved)
            try expectSnapshot(library.current, copied)
            try expect(source.draft == "Keep the pending draft" && !library.current.hasUnsentDraft)
            let writes = await transport.sessionWrites()
            let expected = ["PUT " + sourcePath + "/model", "PUT " + sourcePath + "/settings"]
                + (scheduled ? ["PATCH " + sourcePath] : []) + ["POST " + sourcePath + "/fork"]
            try expect(writes.map { $0.method + " " + $0.path } == expected)
            try expect(try JSONDecoder().decode(AgentJSON.self, from: writes.last?.body ?? Data()) == .object([:]))
            let model = try JSONDecoder().decode(AgentJSON.self, from: writes[0].body!)
            try expect(model["model"].string == "openai/updated")
            try expect(try JSONDecoder().decode(AgentSettings.self, from: writes[1].body!) == settings)
            if scheduled {
                let tools = try JSONDecoder().decode(AgentJSON.self, from: writes[2].body!)
                try expect(Set(tools["disabledTools"].array.compactMap(\.string)) == Set(disabled))
            }
        }
    }

    private func withActiveSource(returning fork: AgentJSON,
                                  _ run: @MainActor (ChatLibrary, ForkSnapshotTransport) async throws -> Void) async throws {
        let initial = try snapshot(id: sourceID, settings: sourceSettings, disabled: ["show_file"], state: "awaiting_approval")
        let transport = ForkSnapshotTransport(sourcePath: AgentAPI.path(sourceID), forkPath: AgentAPI.path(forkID), source: initial, fork: fork)
        let suite = "exec-fork-active-\(UUID())"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let library = try await makeLibrary(transport, source: initial, preferences: preferences)
        defer { library.closePresentations() }
        try await run(library, transport)
    }

    private func forkActiveSource(in library: ChatLibrary, transport: ForkSnapshotTransport,
                                  expecting patch: [String: AgentJSON]) async throws -> ChatStore {
        let source = library.current
        library.forkConversation(source)
        await library.waitForNavigation()
        let fork = library.current
        try expect(fork !== source && !fork.busy && source.isSending && library.error == nil)
        await fork.waitForPendingSave()
        let writes = await transport.sessionWrites().filter { $0.method != "PATCH" }
        try expect(writes.count == 1 && writes[0].method == "POST" && writes[0].path == AgentAPI.path(sourceID, "/fork"))
        try expect(try JSONDecoder().decode(AgentJSON.self, from: writes[0].body ?? Data()) == .object(patch))
        return fork
    }

    func activeForkInheritsCurrentSettingsWhenPickerEditsAreReverted() async throws {
        var current = sourceSettings
        current.autoApprove = true // The policy changed on the backend since the source's last read.
        let copied = try snapshot(id: forkID, settings: current, disabled: ["show_file"])
        try await withActiveSource(returning: copied) { library, transport in
            let panel = ChatPanel(library: library, conversation: library.current)
            panel.selectedEffort = "high"
            panel.selectedEffort = sourceSettings.effort
            let fork = try await forkActiveSource(in: library, transport: transport, expecting: [:])
            try expectSnapshot(fork, copied)
        }
    }

    func activeForkInheritsLivePermissionsAndQueuedSettings() async throws {
        let model = "openai/updated", search = "openai/queued-search"
        // The reply supplies the fork’s legacy fallback.
        let settings = AgentSettings(systemPrompt: "Queued prompt", autoApprove: true, effort: "high", searchModel: search)
        let copied = try snapshot(id: forkID, model: model, settings: settings, disabled: ["generate_image"])
        try await withActiveSource(returning: copied) { library, transport in
            let source = library.current
            let panel = ChatPanel(library: library, conversation: source)
            let messages = source.messages
            source.draft = "Continue in the source"
            panel.selectedModel = model
            panel.selectedEffort = settings.effort
            source.systemPrompt = settings.systemPrompt
            source.searchModel = search
            await transport.save(try snapshot(id: sourceID, settings: sourceSettings, disabled: ["generate_image"], state: "awaiting_approval"), at: AgentAPI.path(sourceID))
            source.setPermission(.previews, .allow)
            source.setPermission(.images, .off)

            let fork = try await forkActiveSource(in: library, transport: transport, expecting: [
                "model": .string(model), "effort": .string("high"), "systemPrompt": .string(settings.systemPrompt),
                "searchModel": .string(search)])
            let writes = await transport.sessionWrites()
            try expect(writes.map(\.method) == ["PATCH", "POST"])
            try expectSnapshot(fork, copied)
            try expect(!fork.hasUnsentDraft && fork.tools.pendingApproval == nil)
            try expect(library.openConversations.contains { $0 === source } && source.currentSessionID == sourceID)
            try expect(source.summary?.operationID == AgentIntegrationTests.operationID && source.tools.pendingApproval?.id == AgentIntegrationTests.approvalID)
            try expect(source.messages == messages && source.draft == "Continue in the source" && source.error == nil)
            try expect(source.selectedModel == model && source.selectedEffort == settings.effort)
            try expect(source.systemPrompt == settings.systemPrompt && source.searchModel == search)
            try expect(source.disabledTools == ["generate_image"] && source.autoApproveTools == sourceSettings.autoApprove)
        }
    }

    func activeForkSendsExplicitClearsAndLeavesThemQueuedForIdle() async throws {
        var cleared = sourceSettings
        cleared.effort = nil
        cleared.searchModel = nil
        let copied = try snapshot(id: forkID, settings: cleared, disabled: ["show_file"])
        try await withActiveSource(returning: copied) { library, transport in
            let source = library.current
            ChatPanel(library: library, conversation: source).selectedEffort = nil
            source.searchModel = ""
            source.setPermission(.previews, .allow)
            source.setPermission(.previews, .off) // Back to the saved selection; omit it from the patch.
            let fork = try await forkActiveSource(in: library, transport: transport, expecting: ["effort": .null, "searchModel": .null])
            try expectSnapshot(fork, copied)

            // Finishing the original turn, without any further picker action, drains the same clears once.
            let settingsPath = AgentAPI.path(sourceID, "/settings")
            await transport.save(try snapshot(id: sourceID, settings: cleared, disabled: ["show_file"]), at: settingsPath)
            try source.apply(snapshot(id: sourceID, settings: sourceSettings, disabled: ["show_file"]).decoded(AgentSnapshot.self))
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(2))
            while source.busy && clock.now < deadline { await Task.yield() }
            try expect(!source.busy && source.error == nil && source.selectedEffort == nil && source.searchModel.isEmpty)
            let writes = await transport.sessionWrites()
            try expect(writes.count == 2 && writes[1].method == "PUT" && writes[1].path == settingsPath)
            try expect(try JSONDecoder().decode(AgentSettings.self, from: writes[1].body ?? Data()) == cleared)
        }
    }

    func failedSourceSavePreventsForkWithoutRetrying() async throws {
        let initial = try snapshot(id: sourceID, settings: sourceSettings)
        let copied = try snapshot(id: forkID, settings: sourceSettings)
        let sourcePath = AgentAPI.path(sourceID)
        let transport = ForkSnapshotTransport(sourcePath: sourcePath, forkPath: AgentAPI.path(forkID), source: initial, fork: copied)
        let suite = "exec-fork-save-failure-\(UUID())"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let library = try await makeLibrary(transport, source: initial, preferences: preferences)
        defer { library.closePresentations() }
        let source = library.current
        source.draft = "Do not discard this draft on failure"
        let messages = source.messages
        source.selectedEffort = "high"
        await transport.responses.failNext(sourcePath + "/settings")
        library.forkConversation(source)
        await library.waitForNavigation()
        try expect(library.current === source && source.hasUnsavedChanges && library.error != nil)
        try expect(source.messages == messages && source.draft == "Do not discard this draft on failure")
        library.forkConversation(source)
        await library.waitForNavigation()
        let writes = await transport.sessionWrites()
        try expect(writes.count == 1 && writes[0].method == "PUT" && writes[0].path == sourcePath + "/settings")
    }
}
