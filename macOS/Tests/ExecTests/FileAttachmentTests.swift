import AppKit
import ImageIO
import UniformTypeIdentifiers
import CryptoKit

private actor FileQueueTransport: AgentTransport {
    let requests = FakeAgentTransport()
    private(set) var uploading = false
    private var release: CheckedContinuation<Void, Never>?
    func request(_ method: String, _ path: String, body: Data?) async throws -> Data {
        if path.hasSuffix("/files") {
            uploading = true
            await withCheckedContinuation { release = $0 }
        }
        return try await requests.request(method, path, body: body)
    }
    func finishUpload() { release?.resume(); release = nil }
    nonisolated func events(_ method: String, _ path: String, body: Data?) -> AsyncThrowingStream<Data, Error> {
        requests.events(method, path, body: body)
    }
}

@MainActor struct FileAttachmentTests {
    func copiesFilesAndKeepsMixedImportsAtomic() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("report.pdf")
        let bytes = Data("%PDF-1.7\nopaque data\0".utf8)
        try bytes.write(to: url)
        let batch = try AttachmentDrop.loadFile(url)
        // Thirteen draft images plus a PNG and an ordinary file is still a 14-image group.
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 5000, pixelsHigh: 8,
                                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let png = NSItemProvider(item: bitmap.representation(using: .png, properties: [:])! as NSData,
                                 typeIdentifier: UTType.png.identifier)
        let pdf = NSItemProvider(item: url.dataRepresentation as NSData, typeIdentifier: UTType.fileURL.identifier)
        let mixed = try await AttachmentDrop.load([png, pdf], existingImages: 13)
        let source = CGImageSourceCreateWithData(mixed.images[0].data as CFData, nil)!
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        try expect(props?[kCGImagePropertyPixelWidth] as? Int == 5000 && mixed.files.count == 1)
        try FileManager.default.removeItem(at: url)
        try expect(batch.images.isEmpty && batch.files.count == 1)
        let copied = try Data(contentsOf: batch.files[0].staged!.url)
        try expect(copied == bytes && batch.files[0].name == "report.pdf")
        try expectFailure { _ = try AttachmentDrop.loadFile(root) }
        let large = root.appendingPathComponent("large.txt")
        try Data(repeating: 0, count: ImageAttachment.maximumTotalBytes + 1).write(to: large)
        let big = try AttachmentDrop.loadFile(large)
        try expect(big.files.first?.staged?.byteCount == ImageAttachment.maximumTotalBytes + 1)
        let link = root.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: large)
        try expectFailure { _ = try AttachmentDrop.loadFile(link) }
        let store = ChatStore(provider: AgentAccounts(api: AgentAPI(transport: FakeAgentTransport())))
        defer { store.closePresentation() }
        let image = ImageAttachment(name: "image.png", mediaType: "image/png", data: Data([1]))
        await store.importAttachments { AttachmentDrop.Batch(images: [image], files: batch.files) }?.value
        try expect(store.draftImages == [image] && store.draftFiles == batch.files && store.hasUnsentDraft)
        await store.importAttachments { AttachmentDrop.Batch(files: Array(repeating: batch.files[0], count: 4)) }?.value
        try expect(store.error == nil && store.draftImages == [image] && store.draftFiles.count == 5)
        store.draftImages = []; store.draftFiles = []
        try expect(!store.hasUnsentDraft)
    }

    func videoDropsKeepTheOrdinaryBudgetAndFileSlots() async throws {
        let extensions = ["mp4", "m4v", "mov", "webm", "mkv", "avi", "mpg", "mpeg", "3gp", "mts", "m2ts", "ogv", "flv", "wmv"]
        try expect(extensions.allSatisfy { FileAttachment.isVideo("clip." + $0.uppercased()) })
        try expect(!FileAttachment.isVideo("clip.mp4.txt") && !FileAttachment.isVideo("clip.m4a"))

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("large.MoV")
        let limit = ImageAttachment.maximumTotalBytes
        let bytes = Data(repeating: 0x7f, count: limit + 1)
        try bytes.write(to: source)
        let link = root.appendingPathComponent("link.mp4")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        try expectFailure { _ = try AttachmentDrop.loadFile(link) }
        let provider = NSItemProvider(item: source.dataRepresentation as NSData, typeIdentifier: UTType.fileURL.identifier)
        let batch = try await AttachmentDrop.load([provider], existingImages: 0)
        try FileManager.default.removeItem(at: source)
        guard let file = batch.files.first, let video = file.staged else { throw CheckFailure(description: "Video not staged") }
        try expect(batch.images.isEmpty && file.name == "large.MoV" && file.data.isEmpty && file.path == nil)
        try expect(video.byteCount == bytes.count && FileManager.default.fileExists(atPath: video.url.path))
        try expect(video.sha256 == SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        let restored = try JSONDecoder().decode(FileAttachment.self, from: JSONEncoder().encode(file))
        try expect(restored.staged == nil && restored.path == nil && restored.data.isEmpty)
        let draft = try ChatVideoPlayback.sourceURL(for: file, profile: nil)
        try expect(draft.pathExtension == "MoV" && draft == video.url)
        let profile = root.resolvingSymlinksInPath()
        let session = UUID()
        let folder = profile.appendingPathComponent("sessions/\(session.uuidString.lowercased())/inputs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stored = folder.appendingPathComponent(file.name)
        try Data([1, 2, 3]).write(to: stored)
        var sent = FileAttachment(id: file.id, name: file.name, path: "$SESSION/inputs/" + file.name)
        try expectFailure { _ = try ChatVideoPlayback.sourceURL(for: sent, profile: profile) }
        sent.previewSessionID = session
        let preview = try ChatVideoPlayback.sourceURL(for: sent, profile: profile)
        try expect(preview == stored)

        let destination = root.appendingPathComponent("saved.mov")
        let download = ChatMediaDownloadFile(video: file, profile: nil)
        try expect(download.filename == file.name && download.type == .quickTimeMovie)
        try download.write(to: destination)
        try expect(try Data(contentsOf: destination) == bytes)
        try ChatMediaDownloadFile(video: sent, profile: profile).write(to: destination)
        try expect(try Data(contentsOf: destination) == Data([1, 2, 3]))
        sent.previewSessionID = nil
        try expectFailure { try ChatMediaDownloadFile(video: sent, profile: profile).write(to: destination) }
        try expect(try Data(contentsOf: destination) == Data([1, 2, 3]))

        let audio = FileAttachment(name: "full.wav", data: Data(repeating: 0, count: limit))
        let image = ImageAttachment(name: "one.png", mediaType: "image/png", data: Data([1]))
        try FileAttachment.validate([file, audio])
        try FileAttachment.validate([file, audio], images: [image])
        try FileAttachment.validate(Array(repeating: file, count: 5))
    }

    func videoRequestEncodesOnlyTheOriginalName() throws {
        let token = String(repeating: "a", count: 64)
        let http = HTTPAgentTransport(port: 8766, token: token, nativeToken: String(repeating: "b", count: 64))
        let path = AgentAPI.path(AgentIntegrationTests.conversationID, "/files")
        let request = try http.fileUploadRequest(path, name: "雪 +&=?#%.MP4")
        try expect(request.url?.absoluteString == "http://127.0.0.1:8766\(path)?name=%E9%9B%AA%20%2B%26%3D%3F%23%25.MP4")
        try expect(request.httpMethod == "POST" && request.httpBody == nil)
        try expect(request.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream")
        try expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + token)
        try expect(request.value(forHTTPHeaderField: "X-Exec-Native-Token") == nil)
    }

    func queuesFilesWithoutReplayingOrChangingOperation() async throws {
        for finishesDuringUpload in [false, true] {
            let transport = FileQueueTransport()
            let requests = transport.requests
            let id = AgentIntegrationTests.conversationID
            let assetID = UUID()
            let file = FileAttachment(name: "queued.csv", data: Data("a,b\n1,2".utf8))
            let digest = SHA256.hash(data: file.data).map { String(format: "%02x", $0) }.joined()
            let ref: AgentJSON = .object([
                "id": .string(assetID.uuidString), "name": .string(file.name), "path": .string("/private/session-files/queued.csv"),
                "byteCount": .number(Double(file.data.count)), "sha256": .string(digest)])
            try await requests.reply("/v1/providers", .array([.object([
                "id": .string("deepseek"), "name": .string("Test"), "connected": .bool(true)])]))
            try await requests.reply(AgentAPI.path(id, "/files"), ref)
            let running = try AgentIntegrationTests.fixture(state: "running")
            try await requests.reply(AgentAPI.path(id), running)
            let provider = AgentAccounts(api: AgentAPI(transport: transport))
            try await provider.refreshConnections()
            let store = ChatStore(provider: provider)
            defer { store.closePresentation() }
            store.installModels([ChatModel(id: "deepseek/test", name: "Test")])
            try store.apply(running.decoded(AgentSnapshot.self))
            store.draftFiles = [file]
            store.send()
            for _ in 0..<200 {
                if await transport.uploading { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            let uploading = await transport.uploading
            try expect(uploading)
            if finishesDuringUpload {
                let completed = try AgentIntegrationTests.fixture(state: "completed", result: true)
                try store.apply(completed.decoded(AgentSnapshot.self))
                try await requests.reply(AgentAPI.path(id), completed)
                await requests.fail(AgentAPI.path(id, "/steer"))
            }
            await transport.finishUpload()
            await store.waitUntilIdle()
            let writes = await requests.requests.filter { $0.method == "POST" }
            try expect(writes.map(\.path) == [AgentAPI.path(id, "/files"), AgentAPI.path(id, "/steer")])
            let body = try JSONDecoder().decode(AgentJSON.self, from: writes.last!.body!)
            try expect(body["operationID"].string == AgentIntegrationTests.operationID.uuidString.lowercased())
            try expect(body["text"].string == "" && body["files"].array.first?.string == assetID.uuidString.lowercased())
            try expect(store.draftFiles == (finishesDuringUpload ? [file] : []))
            try expect((store.error != nil) == finishesDuringUpload)
            // Queued file cards restore without downloading the original.
            guard case .object(var object) = running else { throw CheckFailure(description: "Invalid fixture") }
            object["pendingInput"] = .array([.object(["id": .string(UUID().uuidString), "role": .string("user"), "text": .string(""), "files": .array([ref])])])
            let snapshot = try AgentJSON.object(object).decoded(AgentSnapshot.self)
            let queued = snapshot.queuedMessages(images: [:])
            try expect(queued.first?.files.first?.id == assetID)
            try expect(queued.first?.files.first?.data.isEmpty == true)
        }
    }
}
