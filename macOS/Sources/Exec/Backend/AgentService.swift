import AppKit
import Observation
import Darwin

@MainActor @Observable final class AgentService {
    // A malformed override must never fall back to reading the production profile.
    static var profile: URL? { try? AgentBundleConfiguration().profile() }
    static var hasSavedSessions: Bool { hasSavedSessions(in: profile) }
    static func hasSavedSessions(in profile: URL?) -> Bool {
        guard let profile else { return false }
        let directory = profile.appendingPathComponent("conversations")
        return (try? FileManager.default.contentsOfDirectory(atPath: directory.path))?.contains {
            $0.hasSuffix(".json") && UUID(uuidString: String($0.dropLast(5))) != nil
        } == true
    }
    /// Synchronous first-frame fallback when the backend catalog is not ready.
    /// Read only the record header; full transcript validation belongs to Rust.
    static func savedSessionCount(in profile: URL? = AgentService.profile) -> Int {
        guard let profile else { return 0 }
        let directory = profile.appendingPathComponent("conversations", isDirectory: true)
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) else { return 0 }
        let decoder = JSONDecoder()
        return files.reduce(into: 0) { count, file in
            guard file.pathExtension == "json",
                  let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                  let values = try? file.resourceValues(forKeys: keys),
                  values.isRegularFile == true, values.isSymbolicLink != true,
                  let size = values.fileSize, size <= 16 * 1024 * 1024,
                  let data = try? Data(contentsOf: file),
                  let header = try? decoder.decode(SavedSessionHeader.self, from: data),
                  header.id == id, (1...10).contains(header.version),
                  header.metadata?.parent == nil else { return }
            count += 1
        }
    }
    private struct SavedSessionHeader: Decodable {
        let version: Int
        let id: UUID
        let metadata: Metadata?
        struct Metadata: Decodable {
            let parent: AgentJSON?
        }
    }
    private var process: Process?
    private(set) var api: AgentAPI?

    func start() async throws -> AgentAPI {
        if let api, process?.isRunning == true { return api }
        let configuration = try AgentHTTPConfiguration()
        guard let executable = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("exec-agent"),
              FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw ExecError("The bundled Exec backend is missing. Rebuild or reinstall Exec.")
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = ["--profile", configuration.bundleConfiguration.profile().path, "--workspace-tools",
                             "--host", configuration.host, "--port", String(configuration.port)]
        process.environment = configuration.childEnvironment(inherited: ProcessInfo.processInfo.environment)
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        self.process = process
        do {
            try await Self.waitUntilReady(process: process, output: output)
            let api = AgentAPI(transport: configuration.transport)
            let health = try await api.get("/v1/health")
            guard health["version"].number == 1, health["toolsEnabled"].bool else {
                throw ExecError("The bundled backend has an incompatible API or disabled workspace tools.")
            }
            self.api = api
            try await api.desktop.start()
            return api
        } catch {
            await shutdown()
            throw error
        }
    }

    /// Wait for our child's readiness, not an arbitrary server already using the port.
    /// The marker carries no address: the endpoint is explicitly configured and never discovered.
    static func waitUntilReady(process: Process, output: Pipe) async throws {
        let descriptor = output.fileHandleForReading.fileDescriptor
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) >= 0 else {
            throw ExecError("Could not read backend readiness.")
        }
        defer { try? output.fileHandleForReading.close() }
        var marker = Data()
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while true {
            try Task.checkCancellation()
            guard process.isRunning else {
                throw ExecError("The Exec backend could not start. The configured host/port may be unavailable or its profile may be locked or unreadable; no files were removed.")
            }
            var bytes = [UInt8](repeating: 0, count: 64)
            let count = Darwin.read(descriptor, &bytes, bytes.count)
            if count > 0 { marker.append(contentsOf: bytes.prefix(count)) }
            if marker == Data("ready\n".utf8) { return }
            guard marker.count < 64, count >= 0 || errno == EAGAIN || errno == EINTR else {
                throw ExecError("Invalid backend readiness response.")
            }
            guard ContinuousClock.now < deadline else { throw ExecError("The Exec backend did not become ready.") }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    /// SIGTERM asks Rust to cancel, reap tools and checkpoint. Never force kill or steal locks.
    func shutdown() async {
        api?.desktop.stop()
        await api?.changes.close()
        api = nil
        guard let process else { return }
        if process.isRunning { process.terminate() }
        while process.isRunning { try? await Task.sleep(for: .milliseconds(25)) }
        self.process = nil
    }
}

@MainActor final class AgentAPI {
    let transport: any AgentTransport
    let changes: AgentChangeBroker
    lazy var desktop = AgentDesktop(api: self)
    init(transport: any AgentTransport) {
        self.transport = transport
        changes = AgentChangeBroker(transport: transport)
    }
    func get(_ path: String) async throws -> AgentJSON { try await request("GET", path) }
    func request(_ method: String, _ path: String, _ body: AgentJSON? = nil) async throws -> AgentJSON {
        let encoder = JSONEncoder()
        // Escaping '/' can double a base64 upload and exceed the 48 MiB JSON ceiling.
        if method == "POST", path.hasSuffix("/images") || path.hasSuffix("/files") {
            encoder.outputFormatting = .withoutEscapingSlashes
        }
        let data = try await transport.request(method, path, body: try body.map { try encoder.encode($0) })
        do { return try JSONDecoder().decode(AgentJSON.self, from: data) }
        catch { throw ExecError("The backend returned an invalid response.") }
    }
    func send<T: Encodable>(_ method: String, _ path: String, body: T) async throws -> AgentJSON {
        let data = try await transport.request(method, path, body: JSONEncoder().encode(body))
        return try JSONDecoder().decode(AgentJSON.self, from: data)
    }
    func transcriptReader(_ id: UUID) -> AgentTranscriptReader {
        AgentTranscriptReader(transport: transport, id: id, path: Self.path(id, "/sync"), changes: changes)
    }
    func snapshot(_ id: UUID) async throws -> AgentSnapshot {
        try await transcriptReader(id).read()
    }
    static func path(_ id: UUID, _ suffix: String = "") -> String { "/v1/conversations/\(id.uuidString.lowercased())\(suffix)" }
}
