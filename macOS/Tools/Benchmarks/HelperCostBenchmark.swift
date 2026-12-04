import Foundation

// A real loopback transport; the only mock is the optional older-server 404 for /changes.
private actor CountedTransport: AgentTransport {
    let http: HTTPAgentTransport
    let legacy: Bool
    var calls = 0, bytes = 0
    init(_ http: HTTPAgentTransport, legacy: Bool = false) { self.http = http; self.legacy = legacy }
    func request(_ method: String, _ path: String, body: Data?) async throws -> Data {
        let data = try await http.request(method, path, body: body)
        calls += 1; bytes += data.count
        return data
    }
    nonisolated func events(_ method: String, _ path: String, body: Data?) -> AsyncThrowingStream<Data, Error> {
        if legacy && path == "/v1/changes" {
            return AsyncThrowingStream { $0.finish(throwing: AgentHTTPError(status: 404, message: "Legacy fixture")) }
        }
        return http.events(method, path, body: body)
    }
    func tally() -> (calls: Int, bytes: Int) { (calls, bytes) }
}

@main @MainActor private enum HelperCostBenchmark {
    static func main() async {
        let args = CommandLine.arguments
        guard (2...3).contains(args.count), let count = Int(args[1]), (2...4096).contains(count),
              count.isMultiple(of: 2), args.count == 2 || args[2] == "--idle" else {
            print("Usage: helper-cost EVEN_MESSAGES_2_TO_4096 [--idle]"); exit(2)
        }
        do { try await run(count, idle: args.count == 3) }
        catch { print("Helper benchmark failed: \(error.localizedDescription)"); exit(1) }
    }

    static func seed(_ folder: URL, workspace: URL, id: UUID, count: Int) throws -> Int {
        let payload = String(repeating: "0123456789abcdef", count: 32)
        let rows: [[String: Any]] = (0..<count).map { i in
            let id = UUID().uuidString.lowercased()
            return i.isMultiple(of: 2) ? ["role": "user", "id": id, "text": payload] :
                ["role": "assistant", "id": id, "text": payload, "calls": [], "status": "completed"]
        }
        let record: [String: Any] = ["id": id.uuidString.lowercased(), "version": 9, "model": "deepseek/fixture",
            "workspace": workspace.path, "maxSteps": 128, "messages": rows,
            "operation": ["id": UUID().uuidString.lowercased(), "state": "completed", "kind": "turn"],
            "executingToolID": NSNull(), "configuration": ["settings": ["autoApprove": false, "systemPrompt": ""],
                "instructionsFrozen": true, "workspaceInstructions": NSNull()] as [String: Any]]
        let data = try JSONSerialization.data(withJSONObject: record)
        let file = folder.appendingPathComponent(id.uuidString.lowercased() + ".json")
        try data.write(to: file, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return data.count
    }

    static func run(_ count: Int, idle: Bool) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("exec-helper-cost-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        let workspace = root.appendingPathComponent("workspace"), profile = root.appendingPathComponent("profile")
        let records = profile.appendingPathComponent("conversations")
        for dir in [workspace, profile, records] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        let id = UUID(), size = try seed(records, workspace: workspace, id: id, count: count)
        let config = try AgentHTTPConfiguration(info: ["ExecAgentPort": Int.random(in: 49152...65535)])
        let process = Process(), ready = Pipe()
        process.executableURL = URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent(".build/backend/release/exec-agent")
        process.arguments = ["--host", config.host, "--port", String(config.port), "--profile", profile.path]
        process.environment = config.childEnvironment(inherited: ["HOME": root.path, "TMPDIR": root.path, "PATH": "/usr/bin:/bin"])
        process.standardOutput = ready; process.standardInput = FileHandle.nullDevice
        let launch = ProcessInfo.processInfo.systemUptime
        try process.run()
        defer {
            if process.isRunning { process.terminate() }
            process.waitUntilExit() // release the owned store before removing the fixture
        }
        try await AgentService.waitUntilReady(process: process, output: ready)
        print(String(format: "messages=%d seeded_B=%d launch_to_ready_ms=%.2f", count, size, (ProcessInfo.processInfo.systemUptime - launch) * 1000))
        let transport = CountedTransport(config.transport), api = AgentAPI(transport: transport)
        let reader = api.transcriptReader(id)
        let pid = process.processIdentifier
        try await measure("cold_backfill", pid, transport) {
            let snapshot = try await reader.read()
            guard snapshot.id == id, snapshot.messages.count == count else { throw ExecError("Incomplete cold read") }
        }
        guard await transport.calls == (count + 31) / 32 else { throw ExecError("Unexpected page count") }
        try await measure("warm_suffix_x50", pid, transport) {
            for _ in 0..<50 {
                let snapshot = try await reader.read()
                guard snapshot.messages.count == count else { throw ExecError("Incomplete warm read") }
            }
        }
        await reader.close(); await api.changes.close()
        try await measure("durable_rename_x8", pid, transport) {
            for i in 0..<8 { try await rename("fixture-\(i)", id, api) }
        }
        if idle {
            for legacy in [false, true] {
                let transport = CountedTransport(config.transport, legacy: legacy), api = AgentAPI(transport: transport)
                let reader = api.transcriptReader(id)
                _ = try await reader.read()
                let title = legacy ? "legacy-control" : "notice-control"
                try await withThrowingTaskGroup(of: String?.self) { group in
                    group.addTask { try await reader.next().metadata.title }
                    group.addTask { try await Task.sleep(for: .seconds(32)); throw ExecError("No notification catch-up") }
                    defer { group.cancelAll() }
                    try await measure(legacy ? "idle_legacy" : "idle_notices", pid, transport) { try await Task.sleep(for: .seconds(22)) }
                    // Positive control outside the idle interval: a dead/disconnected reader must not look cheap.
                    try await rename(title, id, api)
                    guard let observed = try await group.next(), observed == title else { throw ExecError("Idle reader missed the control rename") }
                }
                await reader.close(); await api.changes.close()
            }
        }
        print("END helper messages=\(count)")
    }

    static func rename(_ title: String, _ id: UUID, _ api: AgentAPI) async throws {
        let reply = try await api.request("PUT", AgentAPI.path(id, "/title"), .object(["title": .string(title)]))
        guard reply["metadata"]["title"].string == title else { throw ExecError("Unexpected rename acknowledgement") }
    }

    static func measure(_ name: String, _ pid: pid_t, _ transport: CountedTransport, _ body: () async throws -> Void) async throws {
        let tally = await transport.tally(), client = try ProcessCost(), helper = try ProcessCost(pid)
        try await body()
        let h = try ProcessCost(pid).since(helper), c = try ProcessCost().since(client), end = await transport.tally()
        print("phase=\(name) process=helper", h.fields)
        print("phase=\(name) process=client", c.fields, "requests=\(end.calls - tally.calls) response_body_B=\(end.bytes - tally.bytes)")
    }
}
