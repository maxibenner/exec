import CryptoKit
import Foundation

/// Like /files, assign a new managed ID for each upload, even for equal filenames.
private actor AudioFilesTransport: AgentTransport {
    nonisolated let wire = FakeAgentTransport()
    private(set) var uploads: [AgentFile] = []
    private var holdUpload: Bool
    private var held: CheckedContinuation<Void, Never>?
    var waiting: Bool { held != nil }
    init(holdUpload: Bool = false) { self.holdUpload = holdUpload }
    func release() { holdUpload = false; held?.resume(); held = nil }

    func uploadVideo(_ path: String, name: String, fromFile url: URL) async throws -> Data {
        let bytes = try Data(contentsOf: url)
        try expect(bytes == Data("not-audio.mp4".utf8))
        try await recordFile(path, name: name, bytes: bytes)
        return try await wire.request("POST", path, body: nil)
    }

    private func recordFile(_ path: String, name: String, bytes: Data) async throws {
        let ref = AgentFile(id: UUID(), name: name, path: "files/\(name)", byteCount: bytes.count,
                            sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        uploads.append(ref)
        if holdUpload { await withCheckedContinuation { held = $0 } }
        try await wire.reply(path, JSONDecoder().decode(AgentJSON.self, from: JSONEncoder().encode(ref)))
    }

    func request(_ method: String, _ path: String, body: Data?) async throws -> Data {
        if method == "POST", path.hasSuffix("/files"), let body {
            guard body.count <= 48 * 1024 * 1024 else { throw ExecError("File upload JSON exceeded 48 MiB.") }
            struct Upload: Decodable { let name: String; let base64: Data }
            let upload = try JSONDecoder().decode(Upload.self, from: body)
            try expect(!FileAttachment.isVideo(upload.name))
            try await recordFile(path, name: upload.name, bytes: upload.base64)
        }
        return try await wire.request(method, path, body: body)
    }
    nonisolated func events(_ method: String, _ path: String, body: Data?) -> AsyncThrowingStream<Data, Error> {
        wire.events(method, path, body: body)
    }
}

@MainActor struct ModelAwareAudioTests {
    private let sol = "test/sol", astra = "test/astra", unknown = "test/legacy", other = "test/other"
    private var path: String { AgentAPI.path(AgentIntegrationTests.conversationID) }
    private func mixedFiles() throws -> [FileAttachment] {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        return try ["one.WAV", "not-audio.mp4", "two.mp3", "three.M4a"].flatMap { name in
            let source = root.appendingPathComponent(name)
            try Data(name.utf8).write(to: source)
            return try AttachmentDrop.loadFile(source).files
        }
    }

    private func snapshot(_ model: String, running: Bool = false, operationID: UUID = AgentIntegrationTests.operationID) throws -> AgentJSON {
        let state = running ? "running" : "completed"
        guard case .object(var fields) = try AgentIntegrationTests.fixture(state: state, result: true) else {
            throw CheckFailure(description: "Invalid audio fixture")
        }
        fields["model"] = .string(model)
        fields["operation"] = .object(["id": .string(operationID.uuidString), "state": .string(state)])
        return .object(fields)
    }

    private func store(_ transport: AudioFilesTransport, model: String, running: Bool = false) async throws -> ChatStore {
        let wire = transport.wire
        try await wire.reply("/v1/providers", .array([.object(["id": .string("test"), "name": .string("Test"), "connected": .bool(true)])]))
        try await wire.reply("/v1/models", .array([
            .object(["id": .string(sol), "name": .string("Sol"), "acceptsAudio": .bool(false)]),
            .object(["id": .string(unknown), "name": .string("Legacy")]),
            .object(["id": .string(astra), "name": .string("Astra"), "acceptsAudio": .bool(true)]),
            .object(["id": .string(other), "name": .string("Other"), "acceptsAudio": .bool(true)])]))
        let provider = AgentAccounts(api: AgentAPI(transport: transport))
        try await provider.refreshConnections()
        let store = ChatStore(provider: provider)
        store.installModels(try await provider.models())
        let value = try snapshot(model, running: running)
        try await wire.reply(path, value)
        try store.apply(value.decoded(AgentSnapshot.self))
        return store
    }

    private func expectInput(_ transport: AudioFilesTransport, files: [FileAttachment], audioAt: [Int] = [],
                             steer: Bool = false, afterModelChange: Bool = false) async throws {
        let uploads = await transport.uploads
        try expect(uploads.map(\.name) == files.map(\.name))
        let ids = uploads.map { AgentJSON.string($0.id.uuidString.lowercased()) }
        let writes = await transport.wire.requests.filter { $0.method != "GET" }
        let paths = (afterModelChange ? [path + "/model"] : []) + Array(repeating: path + "/files", count: files.count)
        try expect(writes.map(\.path) == paths + [path + (steer ? "/steer" : "/turns")])
        guard let body = writes.last?.body else { throw CheckFailure(description: "Missing input body") }
        var expected: [String: AgentJSON] = ["text": .string(""), "files": .array(ids), "images": .array([])]
        if !audioAt.isEmpty { expected["audio"] = .array(audioAt.map { ids[$0] }) }
        if steer { expected["operationID"] = .string(AgentIntegrationTests.operationID.uuidString.lowercased()) }
        try expect(try JSONDecoder().decode(AgentJSON.self, from: body) == .object(expected))
    }

    func largeClipUsesSharedBudgetAndBoundedUpload() async throws {
        let mib = 1024 * 1024
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("clip.WAV")
        // Opaque importer fixture: 30 MiB of 0xff becomes 40 MiB of '/' in base64.
        try Data(repeating: 0xff, count: 30 * mib).write(to: url)
        let transport = AudioFilesTransport(), store = try await store(transport, model: astra)
        defer { store.closePresentation() }
        await store.importAttachments { try AttachmentDrop.loadFile(url) }?.value
        let files = store.draftFiles
        try expect(files.count == 1 && files[0].data.count == 30 * mib && store.error == nil)

        let image = ImageAttachment(name: "image.png", mediaType: "image/png", data: Data(repeating: 0, count: 2 * mib + 1))
        await store.importAttachments { AttachmentDrop.Batch(images: [image]) }?.value
        try expect(store.error != nil && store.draftFiles == files && store.draftImages.isEmpty)
        // Submit independently rechecks a draft even when it didn't go through the importer.
        store.draftImages = [image]
        store.send(); await store.waitUntilIdle()
        let writes = await transport.wire.requests.filter { $0.method == "POST" }
        try expect(store.error != nil && writes.isEmpty && store.draftFiles == files && store.draftImages == [image])

        store.draftImages = []
        store.send(); await store.waitUntilIdle()
        try expect(store.error == nil && store.draftFiles.isEmpty)
        try await expectInput(transport, files: files, audioAt: [0])
        let upload = await transport.wire.requests.first { $0.path == path + "/files" }?.body
        let envelope = #"{"name":"clip.WAV","base64":""}"#.utf8.count
        try expect(upload?.count == 40 * mib + envelope)
    }

    func solAndUnknownSendOrdinaryFiles() async throws {
        for model in [sol, unknown] {
            let transport = AudioFilesTransport(), files = try mixedFiles()
            let store = try await store(transport, model: model)
            defer { store.closePresentation() }
            store.draftFiles = files
            store.send(); await store.waitUntilIdle()
            try expect(store.error == nil && store.draftFiles.isEmpty && store.selectedModel == model)
            try await expectInput(transport, files: files)
        }
    }

    func selectingAstraAfterDropUsesManagedIDs() async throws {
        let transport = AudioFilesTransport(), files = try mixedFiles()
        let store = try await store(transport, model: sol)
        defer { store.closePresentation() }
        await store.importAttachments { AttachmentDrop.Batch(files: files) }?.value
        let selected = try snapshot(astra)
        try await transport.wire.reply(path + "/model", selected)
        try await transport.wire.reply(path, selected)
        store.selectedModel = astra
        store.scheduleSave(); await store.waitForPendingSave()
        store.send(); await store.waitUntilIdle()
        try expect(store.error == nil && store.draftFiles.isEmpty && store.selectedModel == astra)
        try await expectInput(transport, files: files, audioAt: [0, 2, 3], afterModelChange: true)
    }

    func steerRequiresTheConfirmedOperationModel() async throws {
        for active in [astra, sol, other] {
            let transport = AudioFilesTransport(), files = try mixedFiles()
            let store = try await store(transport, model: active, running: true)
            defer { store.closePresentation() }
            if active != astra {
                store.selectedModel = astra
                store.scheduleSave() // Queued for later; cannot change this operation's model.
            }
            store.draftFiles = files
            store.send(); await store.waitUntilIdle()
            try expect(store.error == nil && store.draftFiles.isEmpty)
            try await expectInput(transport, files: files, audioAt: active == astra ? [0, 2, 3] : [], steer: true)
        }
    }

    func uploadRechecksTheBoundTarget() async throws {
        enum Change: CaseIterable { case queuedSelection, sessionModel, capability, operation }
        for change in Change.allCases {
            let steer = change == .queuedSelection || change == .operation
            let transport = AudioFilesTransport(holdUpload: true), files = [FileAttachment(name: "clip.mp3", data: Data([1]))]
            let store = try await store(transport, model: astra, running: steer)
            defer { store.closePresentation(); Task { await transport.release() } }
            store.draftFiles = files
            store.send()
            try await SessionLifecycleTests.wait("held audio upload") { await transport.waiting }
            switch change {
            case .queuedSelection:
                store.selectedModel = other
                store.scheduleSave()
            case .capability:
                store.installModels([ChatModel(id: astra, name: "Astra")])
            case .sessionModel, .operation:
                // Even a confirmed replacement with audio support isn't the original target.
                let replacement = try steer ? snapshot(astra, running: true, operationID: UUID()) : snapshot(other)
                try await transport.wire.reply(path, replacement)
                try await store.loadSession(AgentIntegrationTests.conversationID)
                if steer { await transport.wire.fail(path + "/steer") }
            }
            await transport.release(); await store.waitUntilIdle()
            let rejected = change == .operation
            try expect((store.error != nil) == rejected && store.draftFiles == (rejected ? files : []))
            try await expectInput(transport, files: files, steer: steer)
        }
    }
}
