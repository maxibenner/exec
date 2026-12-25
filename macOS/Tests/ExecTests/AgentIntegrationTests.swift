import AppKit
import Foundation

actor FakeAgentTransport: AgentTransport {
    struct Request: Sendable { let method: String; let path: String; let body: Data? }
    private(set) var requests: [Request] = []
    private var replies: [String: Data] = [:]
    private var failures: Set<String> = []
    private var oneShotFailures: Set<String> = []
    func reply(_ path: String, _ value: AgentJSON) throws { replies[path] = try JSONEncoder().encode(value) }
    func fail(_ path: String) { failures.insert(path) }
    func failNext(_ path: String) { oneShotFailures.insert(path) }
    func request(_ method: String, _ path: String, body: Data?) async throws -> Data {
        requests.append(Request(method: method, path: path, body: body))
        let route = String(path.split(separator: "?", maxSplits: 1)[0])
        if failures.contains(route) || oneShotFailures.remove(route) != nil {
            throw ExecError("Connection interrupted after acceptance. Not retried.")
        }
        if method == "GET", route.hasSuffix("/sync"), replies[path] == nil,
           let snapshot = replies[String(route.dropLast(5))] {
            return try JSONEncoder().encode(AgentSyncFixture.page(JSONDecoder().decode(AgentJSON.self, from: snapshot), path: path))
        }
        return replies[path] ?? Data("{}".utf8)
    }
    // Sidebar fixtures opt into persistence; other tests keep their scripted replies.
    func libraryConfiguration() throws -> AgentLibraryConfiguration {
        guard let data = replies["/v1/library"] else { throw ExecError("Missing library fixture") }
        return try JSONDecoder().decode(AgentLibraryConfiguration.self, from: data)
    }
    func patchLibrary(_ body: Data?, roots: Set<UUID>) async throws -> Data {
        // Use the ordinary request path for request history and injected failures.
        let current = try await request("PATCH", "/v1/library", body: body)
        let invalid = AgentHTTPError(status: 400, message: "Invalid library patch")
        guard let body else { throw invalid }
        do {
            var fields = try JSONDecoder().decode([String: AgentJSON].self, from: current)
            let patch = try JSONDecoder().decode([String: AgentJSON].self, from: body)
            for (key, value) in patch {
                if key == "settings", case .object(var settings) = fields[key], case .object(let changes) = value {
                    settings.merge(changes) { _, new in new }
                    fields[key] = .object(settings)
                } else { fields[key] = value }
            }
            let next = try AgentJSON.object(fields).decoded(AgentLibraryConfiguration.self)
            if patch["folders"] != nil {
                guard next.folders.allSatisfy({ roots.isSuperset(of: $0.sessions) }) else { throw invalid }
            }
            let data = try JSONEncoder().encode(next)
            guard data.count <= 1024 * 1024 else { throw invalid }
            replies["/v1/library"] = data
            return data
        } catch { throw invalid }
    }
    func removeLibrarySessions(_ ids: Set<UUID>) throws {
        var configuration = try libraryConfiguration()
        configuration.order.removeAll { ids.contains($0) }
        for id in ids { configuration.removeFolderMember(id) }
        replies["/v1/library"] = try JSONEncoder().encode(configuration)
    }
    nonisolated func events(_ method: String, _ path: String, body: Data?) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            if path == "/v1/changes" {
                continuation.finish(throwing: AgentHTTPError(status: 404, message: "Legacy test backend"))
            } else { continuation.finish(throwing: ExecError("Unexpected test event stream: \(path)")) }
        }
    }
}

@MainActor struct AgentIntegrationTests {
    static let conversationID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    static let operationID = UUID(uuidString: "abcdefab-2222-4222-8222-222222222222")!
    static let approvalID = UUID(uuidString: "abcdefab-3333-4333-8333-333333333333")!
    static let userID = UUID(uuidString: "44444444-4444-4444-8444-444444444444")!
    static let assistantID = UUID(uuidString: "55555555-5555-4555-8555-555555555555")!
    static let toolID = UUID(uuidString: "66666666-6666-4666-8666-666666666666")!
    static func fixture(state: String = "awaiting_approval", result: Bool = false) throws -> AgentJSON {
        let json = """
        {"id":"\(conversationID)","model":"deepseek/test","workspace":"/tmp",
         "configuration":{"settings":{"systemPrompt":"Keep this prompt","autoApprove":false,"effort":null,"searchModel":null},"instructionsFrozen":true,"workspaceInstructions":null},
         "metadata":{"title":"Test session","manuallyNamed":false,"activityAt":1000},
         "messages":[{"id":"\(userID)","role":"user","text":"Run tests"},
          {"id":"\(assistantID)","role":"assistant","text":"Checking…","status":"completed","calls":[{"id":"call-one","name":"shell","arguments":{"command":"printf hello","description":"Run the local test","timeout_seconds":10}}]}\(result ? ",{\"id\":\"\(toolID)\",\"role\":\"tool\",\"callID\":\"call-one\",\"text\":\"Denied\",\"outcome\":\"denied\",\"details\":null}" : "")],
         "pendingInput":[],"operation":{"id":"\(operationID)","state":"\(state)"},
         "approval":\(result ? "null" : "{\"id\":\"\(approvalID)\",\"operationID\":\"\(operationID)\",\"call\":{\"id\":\"call-one\",\"name\":\"shell\",\"arguments\":{\"command\":\"printf hello\",\"timeout_seconds\":10}},\"description\":\"Run shell command\",\"details\":null,\"workspace\":\"/tmp\"}"),
         "activeToolCallID":null,"storageError":null,"contextUsage":{"tokens":120,"limit":1000}}
        """
        return try JSONDecoder().decode(AgentJSON.self, from: Data(json.utf8))
    }
    static let apiToken = String(repeating: "1", count: 64)
    static let nativeToken = String(repeating: "2", count: 64)
    func compactionSnapshotsPreserveActivity() throws {
        let assistantID = UUID(), resultID = UUID()
        let callID = "compaction:\(UUID().uuidString)"
        var pendingIDs: [String: UUID] = [:]
        for outcome in [nil, "completed", "failed", "interrupted"] as [String?] {
            var messages: [AgentJSON] = [.object([
                "id": .string(assistantID.uuidString), "role": .string("assistant"),
                "text": .string(""), "status": .string(outcome == nil ? "streaming" : "completed"),
                "calls": .array([.object(["id": .string(callID), "name": .string("compact"), "arguments": .object([:])])])
            ])]
            if let outcome {
                messages.append(.object(["id": .string(resultID.uuidString), "role": .string("tool"),
                    "callID": .string(callID), "text": .string(""), "outcome": .string(outcome)]))
            }
            guard case .object(var fixture) = try Self.fixture(state: outcome == nil ? "running" : "completed", result: true) else {
                throw CheckFailure(description: "Expected a snapshot fixture")
            }
            fixture["messages"] = .array(messages)
            fixture["activeToolCallID"] = outcome == nil ? .string(callID) : .null
            let snapshot = try AgentJSON.object(fixture).decoded(AgentSnapshot.self)
            let rows = try snapshot.transcript(images: [:], pendingIDs: &pendingIDs)
            try expect(rows.count == 2 && rows[0].id == assistantID)
            try expect(rows[1].id == pendingIDs[callID])
            try expect((rows[1].pendingTool != nil) == (outcome == nil))
            try expect(rows[1].toolResult?.outcome == outcome)
            let projection = TranscriptItem.project(rows, expandedRuns: [])
            if let outcome {
                try expect(!snapshot.showsThinkingIndicator && snapshot.toolActivityLabel == nil)
                guard projection.count == 1, case .run(let id, 1, false) = projection[0],
                      case .card(_, let call, let message, true, true)? = TranscriptItem.project(rows, expandedRuns: [id]).last else {
                    throw CheckFailure(description: "Expected compaction in the finished tool run")
                }
                try expect(call.id == callID && message.toolResult?.outcome == outcome)
            } else {
                try expect(snapshot.showsThinkingIndicator && snapshot.toolActivityLabel == "Compacting history")
                try expect(projection.isEmpty)
            }
        }
    }

    func httpConfiguration() throws {
        let configuration = try AgentHTTPConfiguration()
        let another = try AgentHTTPConfiguration()
        try expect(configuration.host == "127.0.0.1" && configuration.port == 8765)
        try expect(configuration.token.count == 64 && configuration.nativeToken.count == 64)
        try expect(configuration.token != configuration.nativeToken && configuration.token != another.token)
        let environment = configuration.childEnvironment(inherited: [
            "PATH": "/usr/bin:/bin", "HOME": "/isolated-home",
            "EXEC_AGENT_URL": "https://other-backend.example", "EXEC_AGENT_HOST": "0.0.0.0",
            "EXEC_AGENT_PORT": "19876", "EXEC_AGENT_INSECURE_NO_AUTH": "1",
            "EXEC_AGENT_ALLOW_INSECURE_HTTP": "1", "EXEC_AGENT_TOKEN": Self.apiToken,
            "EXEC_AGENT_NATIVE_TOKEN": Self.nativeToken, "EXEC_AGENT_HOST_TYPE": "server",
            "DEEPSEEK_API_KEY": "test-only", "OPENAI_SESSION_JSON": "test-only"])
        try expect(environment == ["PATH": "/usr/bin:/bin", "HOME": "/isolated-home",
                                   "EXEC_AGENT_HOST_TYPE": "mac",
                                   "EXEC_AGENT_TOKEN": configuration.token,
                                   "EXEC_AGENT_NATIVE_TOKEN": configuration.nativeToken])
        try expect(configuration.transport.host == "127.0.0.1" && configuration.transport.port == 8765)
        try expect(configuration.transport.token == configuration.token && !configuration.transport.usesTLS)
    }

    func restoreWithoutWorkspace() async throws {
        guard case .object(var snapshot) = try Self.fixture(),
              case .object(var approval) = snapshot["approval"] else {
            throw CheckFailure(description: "Missing approval fixture")
        }
        snapshot["workspace"] = .null
        approval["workspace"] = .null
        snapshot["approval"] = .object(approval)
        let transport = FakeAgentTransport()
        try await transport.reply(AgentAPI.path(Self.conversationID), .object(snapshot))
        let store = ChatStore(provider: AgentAccounts(api: AgentAPI(transport: transport)))
        defer { store.closePresentation() }
        try await store.loadSession(Self.conversationID)
        try expect(store.hasWorkspaceSelection && store.workspace == nil && store.canSelectWorkspace)
        try expect(store.tools.pendingApproval?.id == Self.approvalID && store.tools.pendingApproval?.directory == nil)
    }

    func changeWorkspaceDuringApproval() async throws {
        let transport = FakeAgentTransport()
        let suite = "exec-chooser-\(UUID())"
        let prefs = UserDefaults(suiteName: suite)!
        let library = ChatLibrary(provider: AgentAccounts(api: AgentAPI(transport: transport)), preferences: prefs)
        defer { library.closePresentations(); prefs.removePersistentDomain(forName: suite) }
        let source = library.current
        try source.apply(Self.fixture().decoded(AgentSnapshot.self))
        guard case .object(var snapshot) = try Self.fixture(state: "running", result: true) else { throw CheckFailure(description: "Missing snapshot") }
        source.draft = "Keep draft"
        let path = AgentAPI.path(Self.conversationID)
        snapshot["workspace"] = .string("/tmp/next project")
        try await transport.reply(path + "/workspace", .object(snapshot))
        try await transport.reply(path, .object(snapshot))
        let window = NSWindow()
        var opened = false
        let panel = ChatPanel(library: library, conversation: source) { owner, directory, finish in
            opened = owner === window && directory?.path == "/tmp"
            finish(URL(fileURLWithPath: "/tmp/next project"))
        }
        panel.window = window
        panel.chooseWorkspace()
        await source.waitForPendingSave()
        try expect(opened && panel.canChooseWorkspace && panel.workspace?.root.path == "/tmp/next project")
        try expect(source.tools.pendingApproval == nil && source.draft == "Keep draft" && source.busy)
        let writes = await transport.requests.filter { $0.method != "GET" }
        try expect(writes.count == 1 && writes[0].method == "PUT" && writes[0].path == path + "/workspace")
        try expect(try JSONDecoder().decode(AgentJSON.self, from: writes[0].body!) == .object(["workspace": .string("/tmp/next project")]))
    }

    func snapshotAndApproval() async throws {
        let transport = FakeAgentTransport()
        let provider = AgentAccounts(api: AgentAPI(transport: transport))
        let store = ChatStore(provider: provider)
        defer { store.closePresentation() }
        let first = try Self.fixture().decoded(AgentSnapshot.self)
        try store.apply(first)
        try expect(store.messages.count == 3)
        try expect(store.messages[0].id == Self.userID)
        try expect(store.messages[2].pendingTool?.isAwaitingApproval == true)
        try expect(store.busy && store.isSending && store.canFork)
        try expect(store.contextUsage?.percent == 12)
        try expect(store.tools.pendingApproval?.content == "printf hello")
        try expect(store.tools.pendingApproval?.timeoutSeconds == 10)
        let rowID = store.messages[2].id
        try store.apply(first)
        try expect(store.messages.count == 3 && store.messages[2].id == rowID)
        store.tools.resolveApproval(id: Self.approvalID, decision: .alwaysDeny)
        store.tools.resolveApproval(id: Self.approvalID, decision: .allowOnce)
        for _ in 0..<100 {
            if await transport.requests.count > 0 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let requests = await transport.requests
        try expect(requests.count == 1)
        let decision = try JSONDecoder().decode(AgentJSON.self, from: requests[0].body!)
        try expect(decision["operationID"].string == Self.operationID.uuidString.lowercased())
        try expect(decision["approvalID"].string == Self.approvalID.uuidString.lowercased())
        try expect(decision["approved"] == .bool(false) && decision["remember"] == .bool(true))
        let sourceApproval = store.tools.pendingApproval?.id
        let fork = ChatStore(provider: provider)
        defer { fork.closePresentation() }
        let forkPath = AgentAPI.path(Self.conversationID, "/fork")
        try await transport.reply(forkPath, Self.fixture(state: "interrupted", result: true))
        try await fork.copyConversation(from: store)
        let forkRequests = await transport.requests.filter { $0.path == forkPath }
        try expect(forkRequests.count == 1 && forkRequests[0].method == "POST")
        try expect(store.busy && !fork.busy && store.tools.pendingApproval?.id == sourceApproval)
        try store.apply(Self.fixture(state: "completed", result: true).decoded(AgentSnapshot.self))
        try expect(!store.busy && store.canFork && store.tools.pendingApproval == nil)
        try expect(store.messages[2].id == rowID && store.messages[2].toolResult?.outcome == "denied")
        try expect(store.messages[2].pendingTool == nil)
        try expect(store.messages[2].toolResult?.call.arguments.contains("printf hello") == true)
        try expect(store.systemPrompt == "Keep this prompt")
    }

    func toolBatchOrder() throws {
        guard case .object(var fields) = try Self.fixture(state: "running", result: true),
              let user = fields["messages"]?.array.first else {
            throw CheckFailure(description: "Invalid tool batch fixture")
        }
        let ids = ["first", "second", "next", "future"]
        let calls: [AgentJSON] = ids.map { id in
            .object(["id": .string(id), "name": .string("read_file"),
                     "arguments": .object(["path": .string("\(id).txt")])])
        }
        let plan = AgentJSON.object(["id": .string(Self.assistantID.uuidString), "role": .string("assistant"),
                                     "text": .string(""), "status": .string("completed"), "calls": .array(calls)])
        func result(_ call: String, outcome: String = "completed") -> AgentJSON {
            .object(["id": .string(UUID().uuidString), "role": .string("tool"), "text": .string("Read \(call)"),
                     "callID": .string(call), "outcome": .string(outcome)])
        }
        let prefix = [user, plan, result("first"), result("second")]
        let nextResult = result("next")
        var pendingIDs: [String: UUID] = [:]
        func project(awaiting: Bool = false, active: Bool = false, result: AgentJSON? = nil) throws -> [Message] {
            fields["messages"] = .array(prefix + (result.map { [$0] } ?? []))
            fields["activeToolCallID"] = active ? .string("next") : .null
            fields["operation"] = .object(["id": .string(Self.operationID.uuidString),
                                          "state": .string(awaiting ? "awaiting_approval" : "running")])
            fields["approval"] = awaiting ? .object([
                "id": .string(Self.approvalID.uuidString), "operationID": .string(Self.operationID.uuidString),
                "call": calls[2], "description": .string("Read sample file"), "workspace": .string("/tmp")
            ]) : .null
            return try AgentJSON.object(fields).decoded(AgentSnapshot.self).transcript(images: [:], pendingIDs: &pendingIDs)
        }
        func toolOrder(_ rows: [Message]) -> [String] {
            rows.compactMap { $0.pendingTool?.call.id ?? $0.toolResult?.call.id }
        }
        let settled = try project()
        try expect(toolOrder(settled) == ["first", "second"])
        let awaiting = try project(awaiting: true)
        try expect(toolOrder(awaiting) == ["first", "second", "next"])
        try expect(awaiting.dropLast().map(\.id) == settled.map(\.id))
        try expect(awaiting.last?.pendingTool?.isAwaitingApproval == true)

        let running = try project(active: true)
        try expect(running.map(\.id) == awaiting.map(\.id))
        try expect(running.last?.pendingTool?.isAwaitingApproval == false && running.last?.status == .streaming)
        let completed = try project(result: nextResult)
        try expect(completed.map(\.id) == awaiting.map(\.id))
        try expect(completed.last?.pendingTool == nil && completed.last?.toolResult?.outcome == "completed")
    }

    func uncertainSendIsNotRetried() async throws {
        let transport = FakeAgentTransport()
        try await transport.reply("/v1/providers", .array([.object(["id": .string("deepseek"), "name": .string("DeepSeek"), "connected": .bool(true)])]))
        let snapshot = try Self.fixture(state: "completed", result: true)
        try await transport.reply(AgentAPI.path(Self.conversationID), snapshot)
        await transport.fail(AgentAPI.path(Self.conversationID, "/turns"))
        let provider = AgentAccounts(api: AgentAPI(transport: transport))
        try await provider.refreshConnections()
        let store = ChatStore(provider: provider)
        defer { store.closePresentation() }
        try store.apply(snapshot.decoded(AgentSnapshot.self))
        store.installModels([ChatModel(id: "deepseek/test", name: "Test")])
        store.draft = "Another message"
        store.send()
        await store.waitUntilIdle()
        try expect(store.error?.contains("Not retried") == true)
        try expect(store.draft == "Another message")
        let submissions = await transport.requests.filter { $0.path.hasSuffix("/turns") }
        try expect(submissions.count == 1)
    }

    func quitWaitsForBackendAndPreservesCopy() async throws {
        let suite = "exec-quit-lifecycle-\(UUID())"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let transport = FakeAgentTransport()
        let api = AgentAPI(transport: transport)
        let library = ChatLibrary(provider: AgentAccounts(api: api), preferences: preferences)
        try library.current.apply(Self.fixture().decoded(AgentSnapshot.self))
        defer { library.closePresentations() }
        let delegate = AppDelegate()
        delegate.store = library
        var alertText = ""
        var alertTitle = ""
        var buttonTitles: [String] = []
        var decision: CheckedContinuation<NSApplication.ModalResponse, Never>?
        var shutdown: CheckedContinuation<Void, Never>?
        var replies: [Bool] = []
        var confirmations = 0, shutdowns = 0
        delegate.confirmQuit = { alert, _ in
            confirmations += 1
            alertTitle = alert.messageText
            buttonTitles = alert.buttons.map(\.title)
            alertText = alert.informativeText
            let response = await withCheckedContinuation { decision = $0 }
            // Make the shutdown race deterministic: the Stop read will start
            // after its change stream is closed, rather than racing the broker.
            if response == .alertFirstButtonReturn { await api.changes.close() }
            return response
        }
        delegate.shutdownBackend = {
            shutdowns += 1
            await withCheckedContinuation { shutdown = $0 }
        }
        delegate.finishQuitRequest = { _, value in replies.append(value) }
        try expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateCancel)
        try await wait { decision != nil }
        try expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateCancel)
        try expect(confirmations == 1 && shutdowns == 0)
        decision?.resume(returning: .alertSecondButtonReturn); decision = nil
        try await wait { replies == [false] }
        try expect(library.hasRunningOperations && shutdowns == 0)
        try expect(alertTitle == "Quit Exec?" && buttonTitles == ["Quit", "Cancel"])
        try expect(alertText == "Active operations in all conversations will be stopped.")
        try expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateCancel)
        try await wait { decision != nil }
        decision?.resume(returning: .alertFirstButtonReturn); decision = nil
        try await wait { shutdown != nil }
        try await wait { !library.current.isStopping }
        let errorDuringShutdown = library.current.error
        try expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateCancel)
        try expect(replies == [false] && confirmations == 2 && shutdowns == 1)
        shutdown?.resume(); shutdown = nil
        try await wait { replies == [false, true] }
        try expect(errorDuringShutdown == nil)
        try expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateNow)
    }

    private func wait(_ predicate: @escaping @MainActor () -> Bool) async throws {
        for _ in 0..<300 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw CheckFailure(description: "Timed out waiting for navigation")
    }

    /// Real Rust subprocess and network-bound HTTP framing, isolated empty credentials/profile.
    /// Never configures a provider or sends a live model request.
    func realService() async throws {
        let executable = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/backend/release/exec-agent")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { throw CheckFailure(description: "Build the Rust helper before running integration checks.") }
        let root = URL(fileURLWithPath: "/tmp/exec-agent-test-\(UUID().uuidString.prefix(8))")
        let profile = root.appendingPathComponent("profile")
        let workspace = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let process = Process()
        process.executableURL = executable
        process.arguments = ["--profile", profile.path, "--workspace-tools", "--port", "18765"]
        process.environment = ["PATH": "/usr/bin:/bin", "EXEC_AGENT_TOKEN": Self.apiToken, "EXEC_AGENT_NATIVE_TOKEN": Self.nativeToken]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate(); process.waitUntilExit() } }
        try await AgentService.waitUntilReady(process: process, output: output)
        let api = AgentAPI(transport: HTTPAgentTransport(host: "127.0.0.1", port: 18765, token: Self.apiToken, nativeToken: Self.nativeToken))
        let health = try await api.get("/v1/health")
        try expect(health["version"].number == 1)
        for transport in [HTTPAgentTransport(port: 18765), HTTPAgentTransport(port: 18765, token: Self.nativeToken)] {
            var rejected = false
            do { _ = try await AgentAPI(transport: transport).get("/v1/health") }
            catch { rejected = true; try expect(!error.localizedDescription.contains(Self.apiToken)) }
            try expect(rejected)
        }
        let ordinary = AgentAPI(transport: HTTPAgentTransport(port: 18765, token: Self.apiToken))
        var nativeRejected = false
        do { _ = try await ordinary.request("POST", "/v1/native/events", .object(["osScreenPermission": .bool(true)])) }
        catch { nativeRejected = true }
        try expect(nativeRejected)
        // A conflicting helper must fail readiness, not attach to the first backend.
        let conflict = Process()
        conflict.executableURL = executable
        let conflictProfile = root.appendingPathComponent("conflict-profile")
        conflict.arguments = ["--profile", conflictProfile.path, "--port", "18765"]
        conflict.environment = ["PATH": "/usr/bin:/bin", "EXEC_AGENT_TOKEN": Self.apiToken]
        let conflictOutput = Pipe()
        conflict.standardOutput = conflictOutput
        conflict.standardError = FileHandle.nullDevice
        try conflict.run()
        defer { if conflict.isRunning { conflict.terminate(); conflict.waitUntilExit() } }
        var rejected = false
        do { try await AgentService.waitUntilReady(process: conflict, output: conflictOutput) }
        catch { rejected = true }
        try expect(rejected && !conflict.isRunning && conflict.terminationStatus != 0)
        try expect(!FileManager.default.fileExists(atPath: conflictProfile.appendingPathComponent("conversations/.lock").path))
        let stillHealthy = try await api.get("/v1/health")
        try expect(stillHealthy["version"].number == 1)
        let accounts = AgentAccounts(api: api)
        try await accounts.refreshConnections()
        try expect(accounts.connections.count == 2 && accounts.account == nil)
        let value = try await api.request("POST", "/v1/conversations", .object([
            "model": .string("deepseek/test"), "workspace": .string(workspace.path),
            "settings": .object(["autoApprove": .bool(false), "systemPrompt": .string("Test instructions")])]))
        let snapshot = try value.decoded(AgentSnapshot.self)
        // Native registration uses HTTP; OS access/capture remain isolated fakes.
        let desktop = AgentDesktop(api: api, preflight: { true }, requestPermission: { false }, capture: { _ in
            throw CheckFailure(description: "No screen capture expected in isolated service check")
        })
        try await desktop.start()
        defer { desktop.stop() }
        try expect(desktop.frontendID != nil && desktop.enabled.isEmpty)
        try await desktop.setEnabled(true, for: snapshot.id)
        let permission = try await api.get(AgentAPI.path(snapshot.id, "/desktop"))
        try expect(permission["enabled"].bool)
        try expect(permission["frontendID"].string == desktop.frontendID)
        try expect(snapshot.configuration.settings.autoApprove == false)
        try expect(snapshot.configuration.settings.systemPrompt == "Test instructions")
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0)!
        let png = bitmap.representation(using: .png, properties: [:])!
        let image = try await api.request("POST", AgentAPI.path(snapshot.id, "/images"), .object([
            "name": .string("Test.png"), "base64": .string(png.base64EncodedString())])).decoded(AgentImage.self)
        let encoded = try JSONDecoder().decode(AgentJSON.self, from: JSONEncoder().encode(image))
        try expect(encoded["id"].string == image.id.uuidString.lowercased())
        let loadedImage = try await api.get("/v1/images/\(image.id.uuidString.lowercased())")
        try expect(loadedImage["base64"].string.flatMap { Data(base64Encoded: $0) } == png)
        _ = try await api.request("DELETE", AgentAPI.path(snapshot.id, "/images/\(image.id.uuidString.lowercased())"))
        let store = ChatStore(provider: accounts)
        try await store.loadSession(snapshot.id)
        defer { store.closePresentation() }
        let reader = api.transcriptReader(snapshot.id)
        let initialSync = try await reader.read()
        try expect(initialSync.id == snapshot.id)
        _ = try await api.request("PUT", AgentAPI.path(snapshot.id, "/title"), .object(["title": .string("Renamed")]))
        let renamed = try await reader.read()
        try expect(renamed.metadata.title == "Renamed")
        let catalog = try await api.get("/v1/conversations").array.map(SessionSummary.init)
        try expect(catalog.count == 1 && catalog[0].title == "Renamed")
        _ = try await api.send("PUT", AgentAPI.path(snapshot.id, "/settings"), body: AgentSettings(systemPrompt: "Updated", autoApprove: true))
        let fork = try await api.request("POST", AgentAPI.path(snapshot.id, "/fork"), .object([:])).decoded(AgentSnapshot.self)
        try expect(fork.id != snapshot.id && fork.configuration.settings.systemPrompt == "Updated")
        let forkPermission = try await api.get(AgentAPI.path(fork.id, "/desktop"))
        try expect(!forkPermission["enabled"].bool)
        try await desktop.setEnabled(false, for: snapshot.id)
        let revoked = try await api.get(AgentAPI.path(snapshot.id, "/desktop"))
        try expect(!revoked["enabled"].bool)
        let config = AgentLibraryConfiguration(defaultModel: "deepseek/test", settings: .init(), order: [fork.id, snapshot.id])
        _ = try await api.send("PUT", "/v1/library", body: config)
        let restored = try await api.get("/v1/library").decoded(AgentLibraryConfiguration.self)
        try expect(restored.order == [fork.id, snapshot.id])
        let suite = "exec-agent-navigation-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let library = ChatLibrary(provider: accounts, preferences: preferences)
        defer { library.closePresentations() }
        try await library.restore()
        library.openSession(snapshot.id)
        try await wait { !library.navigating && library.currentSessionID == snapshot.id }
        let original = library.current
        original.draft = "Keep my draft"
        library.detachSession(snapshot.id) { detached in assert(detached === original) }
        try expect(library.detachedSessionIDs.contains(snapshot.id) && library.current !== original)
        library.openSession(fork.id)
        try await wait { !library.navigating && library.currentSessionID == fork.id }
        let main = library.current
        library.deleteSession(snapshot.id)
        try await wait { !library.navigating }
        try expect(library.current === main && !library.detachedSessionIDs.contains(snapshot.id))
        try expect(original.draft == "Keep my draft")
        // Use the surviving fork for the disconnected-provider turn below.
        // No configured credential: Rust fails safely, retaining input without inference.
        _ = try await api.request("POST", AgentAPI.path(fork.id, "/turns"), .object(["text": .string("No live inference")]))
        var terminal: AgentSnapshot?
        for _ in 0..<100 {
            let state = try await api.snapshot(fork.id)
            if state.operation?.active == false { terminal = state; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try expect(terminal?.operation?.state == "failed")
        try expect(terminal?.messages.first?.text == "No live inference")
        _ = try await api.request("DELETE", AgentAPI.path(fork.id))
        library.closePresentations()
        store.closePresentation()
        process.terminate()
        while process.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        try expect(process.terminationStatus == 0)
        try expect(!FileManager.default.fileExists(atPath: profile.appendingPathComponent("conversations/.lock").path))
    }
}
