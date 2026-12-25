import XCTest
import ImageIO
import CryptoKit
import ExecRemote
@testable import ExecRemoteStore

private struct AttachmentTransport: RemoteTransport {
    let base = ActionReadinessTransport()
    let fileID = "cb29cd8e-85ae-4d0d-af25-fae5765ba142"
    let photoID = "67ba4998-3126-4680-9674-d07796bab472"
    let sessions: [String]
    let returnMatchingDigest: Bool
    init(sessions: [String] = ["session", "other"], returnMatchingDigest: Bool = true) {
        self.sessions = sessions
        self.returnMatchingDigest = returnMatchingDigest
    }
    var isConnected: Bool { get async { await base.isConnected } }
    func connect(_ host: PairedHost) async throws -> RemoteHostType? { try await base.connect(host) }
    func disconnect() async { await base.disconnect() }
    func uploadFile(_ conversationID: String, name: String, file: RemoteUploadFile) async throws -> RemoteJSON {
        try await request("POST", "/v1/conversations/\(conversationID)/files", body: .object(["name": .string(name), "size": .number(Double(file.size))]))
    }
    func request(_ method: String, _ path: String, body: RemoteJSON?) async throws -> RemoteJSON {
        let value = try await base.request(method, path, body: body)
        if method == "GET", path == "/v1/conversations" {
            return .array(sessions.map { .object(["id": .string($0)]) })
        }
        if method == "POST", path.hasSuffix("/files") { return .object(["id": .string(fileID)]) }
        if method == "POST", path.hasSuffix("/images") {
            let data = Data(base64Encoded: body?["base64"].string ?? "") ?? Data()
            let digest = SHA256.hash(data: returnMatchingDigest ? data : Data()).map { String(format: "%02x", $0) }.joined()
            return .object(["id": .string(photoID), "name": body?["name"] ?? .null, "mediaType": .string("image/png"),
                            "width": .number(1), "height": .number(1), "byteCount": .number(Double(data.count)),
                            "sha256": .string(digest)])
        }
        return value
    }
}

@MainActor final class ComposerAttachmentTests: XCTestCase {
    private let route = "/v1/conversations/session"
    private let file = RemoteStore.DraftAttachment(kind: .file, name: "Notes.txt", data: Data("Notes".utf8))
    private let photo: RemoteStore.DraftAttachment = {
        let pixel = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGPgEpEDAABoAD1UCKP3AAAAAElFTkSuQmCC")!
        return .init(kind: .photo, name: "Photo.png", data: pixel, preview: pixel)
    }()
    private let operation = "bf16ad33-7c27-4b2a-aa3d-20cb44e79de8"

    private func makeStore(_ transport: AttachmentTransport, cache: RemoteImageCache? = nil) async throws -> RemoteStore {
        let key = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        let invitation = try RemoteJSON.object([
            "version": .number(1), "relay": .string("wss://example.invalid"),
            "route": .string(String(repeating: "a", count: 64)), "hostKey": .string(key),
            "expires": .number(0), "localDevelopment": .bool(false)
        ]).decoded(PairingInvitation.self)
        let host = PairedHost(invitation: invitation, deviceName: "Attachment fixture")
        let store = RemoteStore(client: transport, imageCache: cache, loadHost: { host })
        addTeardownBlock { await transport.base.releaseAll(); await store.suspend() }
        await store.connect()
        await store.open(try XCTUnwrap(transport.sessions.first)).value
        return store
    }

    func testPhotoBudgetDoesNotCountFiles() async throws {
        let store = try await makeStore(AttachmentTransport()), target = try XCTUnwrap(store.attachmentTarget)
        var bytes = photo.data
        bytes.append(Data(repeating: 0, count: MessageImageLimits.bytes - bytes.count))
        let large = RemoteStore.DraftAttachment(kind: .photo, name: "Large.png", data: bytes)
        store.addAttachments([large, photo, file], to: target)
        XCTAssertEqual(store.draftAttachments.map(\.id), [large.id, file.id])
    }

    func testMultipleFilesMayExceedFormerCountAndSizeLimits() async throws {
        let store = try await makeStore(AttachmentTransport()), target = try XCTUnwrap(store.attachmentTarget)
        let bytes = Data(repeating: 0, count: MessageImageLimits.bytes + 1)
        let items = (0..<5).map { RemoteStore.DraftAttachment(kind: .file, name: "file-\($0)", data: bytes) }
        store.addAttachments(items + [photo], to: target)
        XCTAssertEqual(store.draftAttachments.map(\.id), (items + [photo]).map(\.id))
    }

    func testPhotoCountAndSideLimitsIncludeEarlierPicks() async throws {
        let store = try await makeStore(AttachmentTransport()), target = try XCTUnwrap(store.attachmentTarget)
        let context = try XCTUnwrap(CGContext(data: nil, width: 4097, height: 1, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        let bytes = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(bytes, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let wide = RemoteStore.DraftAttachment(kind: .photo, name: "Wide.png", data: bytes as Data)
        store.addAttachments([wide] + Array(repeating: photo, count: 13), to: target)
        store.addAttachments([photo], to: target)
        XCTAssertEqual(store.draftAttachments.count, 14)
        store.removeAttachment(wide.id)
        store.addAttachments(Array(repeating: photo, count: 600), to: target)
        XCTAssertEqual(store.draftAttachments.count, 600)
        store.addAttachments([file], to: target)
        XCTAssertEqual(store.draftAttachments.count, 601)
    }

    func testAttachmentOnlySendUploadsBothKindsThenSendsReferences() async throws {
        let transport = AttachmentTransport(), store = try await makeStore(transport)
        let target = try XCTUnwrap(store.attachmentTarget)
        let unused = RemoteStore.DraftAttachment(kind: .file, name: "Remove me", data: Data())
        store.addAttachments([file, photo, unused], to: target)
        store.removeAttachment(unused.id)
        let beforeSend = await transport.base.commands
        XCTAssertTrue(beforeSend.isEmpty, "Picking attachments must not upload them")
        XCTAssertTrue(store.canSend)
        await store.send()
        let commands = await transport.base.commands
        XCTAssertEqual(commands.map(\.path), [route + "/files", route + "/images", route + "/turns"])
        XCTAssertEqual(commands.first?.body?["size"].number, Double(file.data.count))
        let turn = try XCTUnwrap(commands.last?.body)
        XCTAssertEqual(turn["text"].string, "")
        XCTAssertEqual(turn["files"].array, [.string(transport.fileID)])
        XCTAssertEqual(turn["images"].array.map(\.id), [transport.photoID])
        XCTAssertTrue(store.draftAttachments.isEmpty)
    }

    func testQueuedAttachmentsKeepTheirConversationAndOrderAcrossNavigation() async throws {
        let transport = AttachmentTransport()
        await transport.base.setSnapshot(snapshot(state: "running"))
        let store = try await makeStore(transport)
        await transport.base.hold("POST", route + "/files")
        let target = try XCTUnwrap(store.attachmentTarget)
        store.addAttachments([file], to: target)
        let first = try XCTUnwrap(store.beginSend())
        try await until { await transport.base.waiting("POST", self.route + "/files") }
        store.addAttachments([photo], to: target)
        XCTAssertTrue(store.canSend)
        XCTAssertNil(store.beginSend())
        store.selected = "other"
        store.drafts["other"] = "Unrelated"
        await transport.base.release("POST", route + "/files")
        await first.value
        try await until { await transport.base.commands.count == 4 }
        let commands = await transport.base.commands
        XCTAssertEqual(commands.map(\.path), ["/files", "/steer", "/images", "/steer"].map { route + $0 })
        XCTAssertEqual(commands.last?.body?["images"].array.first?.id, transport.photoID)
        XCTAssertEqual(store.drafts["other"], "Unrelated")
        XCTAssertTrue(store.draftAttachments.isEmpty)
    }

    func testOperationFinishingDuringUploadRestoresDraftWithoutSending() async throws {
        let transport = AttachmentTransport()
        await transport.base.setSnapshot(snapshot(state: "running"))
        let store = try await makeStore(transport)
        store.addAttachments([file], to: try XCTUnwrap(store.attachmentTarget))
        store.drafts["session"] = "Follow-up"
        await transport.base.hold("POST", route + "/files")
        let send = try XCTUnwrap(store.beginSend()); defer { send.cancel() }
        for _ in 0..<10_000 {
            if await transport.base.waiting("POST", route + "/files") { break }
            await Task.yield()
        }
        let uploading = await transport.base.waiting("POST", route + "/files")
        XCTAssertTrue(uploading)
        XCTAssertTrue(store.isSendingAttachments)
        await transport.base.setSnapshot(snapshot(state: "completed"))
        await transport.base.release("POST", route + "/files")
        await send.value
        let commands = await transport.base.commands
        XCTAssertEqual(commands.map(\.path), [route + "/files"])
        XCTAssertEqual(store.draftAttachments.map(\.id), [file.id])
        XCTAssertEqual(store.drafts["session"], "Follow-up")
    }

    func testUploadFailureAndOfflineCancellationRestoreAttachments() async throws {
        let transport = AttachmentTransport(), store = try await makeStore(transport)
        let target = try XCTUnwrap(store.attachmentTarget)
        store.addAttachments([photo], to: target)
        await transport.base.failNext("POST", route + "/images", disconnect: false, kind: .rejected)
        await store.send()
        XCTAssertEqual(store.draftAttachments.map(\.id), [photo.id])
        XCTAssertNotNil(store.visibleError)
        store.connected = false
        XCTAssertNil(store.beginSend())
        let pending = try XCTUnwrap(store.pendingMessage)
        XCTAssertTrue(pending.transcriptMessage["attachmentLabels"].array.isEmpty)
        XCTAssertEqual(pending.transcriptMessage["images"].array.map(\.id), [photo.id.uuidString])
        store.cancelPendingMessage(rowID: pending.rowID)
        XCTAssertEqual(store.draftAttachments.map(\.id), [photo.id])
        await store.open("other").value
        store.addAttachments([photo], to: target)
        XCTAssertTrue(store.draftAttachments.isEmpty, "A late picker callback cannot target a different conversation")
    }

    func testSentPhotoIsLocalBeforeUploadAndThroughReadBeforeAcknowledgement() async throws {
        let cid = UUID().uuidString.lowercased(), other = UUID().uuidString.lowercased()
        let transport = AttachmentTransport(sessions: [cid, other]), cache = temporaryImageCache()
        let store = try await makeStore(transport, cache: cache), path = "/v1/conversations/\(cid)"
        await transport.base.setTurnMessageID("sent-photo")
        await transport.base.hold("POST", path + "/images")
        await transport.base.hold("POST", path + "/turns")
        store.addAttachments([file, photo], to: try XCTUnwrap(store.attachmentTarget))
        let send = try XCTUnwrap(store.beginSend()); defer { send.cancel() }

        let provisional = try XCTUnwrap(store.displaySnapshot["messages"].array.last)
        XCTAssertEqual(provisional["attachmentLabels"].array, [.string(file.name)])
        try await assertLocalPhoto(provisional, in: cid, asset: photo.id, store: store)
        XCTAssertNil(store.localImage(cid, "not-our-row", photo.id))
        try await until { await transport.base.waiting("POST", path + "/images") }
        await transport.base.release("POST", path + "/images")
        try await until { await transport.base.waiting("POST", path + "/turns") }

        let commands = await transport.base.commands
        let reference = try XCTUnwrap(commands.last?.body?["images"].array.first)
        let asset = try XCTUnwrap(UUID(uuidString: reference.id))
        let optimistic = try XCTUnwrap(store.displaySnapshot["messages"].array.last)
        XCTAssertEqual(optimistic.id, provisional.id)
        try await assertLocalPhoto(optimistic, in: cid, asset: asset, store: store)
        XCTAssertNil(store.localImage(other, optimistic.id, asset))

        // Another device can send an attachment-only row with the same filename.
        // It must neither hide our optimistic photo nor receive its bytes.
        let remoteAsset = UUID()
        let remote = photoMessage("someone-else", .object(["id": .string(remoteAsset.uuidString), "name": .string(photo.name)]))
        await transport.base.setSnapshot(snapshot(id: cid, state: "running", messages: [remote]))
        try await store.refresh()
        XCTAssertEqual(store.displaySnapshot["messages"].array.map(\.id), [remote.id, optimistic.id])
        let absent = try await store.imageData(cid, remote.id, .asset(remoteAsset), true)
        XCTAssertNil(absent)

        let canonical = photoMessage("sent-photo", reference)
        await transport.base.setSnapshot(snapshot(id: cid, state: "running", messages: [remote, canonical]))
        try await store.refresh()
        XCTAssertEqual(store.displaySnapshot["messages"].array.map(\.id), [remote.id, canonical.id])
        try await assertLocalPhoto(canonical, in: cid, asset: asset, store: store)
        await transport.base.release("POST", path + "/turns")
        await send.value
        let reconciled = try XCTUnwrap(store.displaySnapshot["messages"].array.last)
        XCTAssertEqual(store.snapshot["messages"].array.last, canonical)
        XCTAssertEqual(reconciled.id, provisional.id)
        try await assertLocalPhoto(reconciled, in: cid, asset: asset, store: store)

        let host = try XCTUnwrap(store.host)
        let offline = RemoteStore(client: transport, imageCache: cache, loadHost: { host })
        let cached = try await offline.imageData(cid, canonical.id, .asset(asset), false)
        XCTAssertEqual(cached?.0, photo.data, "A new store uses the disk cache without a download")
        let otherSession = try await offline.imageData(other, canonical.id, .asset(asset), true)
        XCTAssertNil(otherSession)
        store.purgeCachedImages()
        XCTAssertNil(store.localImage(cid, canonical.id, asset))
        let purged = try await offline.imageData(cid, canonical.id, .asset(asset), true)
        XCTAssertNil(purged)
        await assertNoImageRequests(transport)
    }

    func testOfflinePhotoSteerKeepsPreviewThroughHostQueueAndDelivery() async throws {
        let cid = UUID().uuidString.lowercased(), transport = AttachmentTransport(sessions: [cid])
        await transport.base.setSnapshot(snapshot(id: cid, state: "running"))
        let store = try await makeStore(transport, cache: temporaryImageCache())
        let steer = "/v1/conversations/\(cid)/steer"
        await transport.base.hold("POST", steer)
        store.connected = false
        store.addAttachments([photo], to: try XCTUnwrap(store.attachmentTarget))
        XCTAssertNil(store.beginSend())
        let pending = try XCTUnwrap(store.queuedMessages(for: cid).first)
        try await assertLocalPhoto(pending, in: cid, asset: photo.id, store: store)

        await store.connect()
        try await until { await transport.base.waiting("POST", steer) }
        let commands = await transport.base.commands
        let reference = try XCTUnwrap(commands.last?.body?["images"].array.first)
        let asset = try XCTUnwrap(UUID(uuidString: reference.id))
        try await assertLocalPhoto(try XCTUnwrap(store.queuedMessages(for: cid).first), in: cid, asset: asset, store: store)
        let canonical = photoMessage("sent-message", reference)
        await transport.base.setSnapshot(snapshot(id: cid, state: "running", pending: [canonical]))
        await transport.base.release("POST", steer)
        try await until { store.snapshot["pendingInput"].array.first == canonical }
        let queued = try XCTUnwrap(store.queuedMessages(for: cid).first)
        XCTAssertEqual(queued.id, pending.id)
        try await assertLocalPhoto(queued, in: cid, asset: asset, store: store)

        await transport.base.setSnapshot(snapshot(id: cid, state: "running", messages: [canonical]))
        try await store.refresh()
        XCTAssertTrue(store.queuedMessages(for: cid).isEmpty)
        let delivered = try XCTUnwrap(store.displaySnapshot["messages"].array.last)
        XCTAssertEqual(delivered.id, pending.id)
        try await assertLocalPhoto(delivered, in: cid, asset: asset, store: store)
        await assertNoImageRequests(transport)
    }

    func testUploadDigestMismatchDoesNotSeedAndRejectedSendRestoresPhoto() async throws {
        let cid = UUID().uuidString.lowercased()
        let transport = AttachmentTransport(sessions: [cid], returnMatchingDigest: false)
        let store = try await makeStore(transport, cache: temporaryImageCache())
        let path = "/v1/conversations/\(cid)", asset = try XCTUnwrap(UUID(uuidString: transport.photoID))
        store.addAttachments([photo], to: try XCTUnwrap(store.attachmentTarget))
        await transport.base.hold("POST", path + "/turns")
        let send = try XCTUnwrap(store.beginSend()); defer { send.cancel() }
        try await until { await transport.base.waiting("POST", path + "/turns") }
        let row = try XCTUnwrap(store.displaySnapshot["messages"].array.last)
        XCTAssertNil(store.localImage(cid, row.id, asset))
        let unseeded = try await store.imageData(cid, row.id, .asset(asset), true)
        XCTAssertNil(unseeded)
        await transport.base.failNext("POST", path + "/turns", disconnect: false, kind: .rejected)
        await transport.base.release("POST", path + "/turns")
        await send.value
        XCTAssertTrue(store.displaySnapshot["messages"].array.isEmpty)
        XCTAssertEqual(store.draftAttachments.map(\.id), [photo.id])
        XCTAssertNotNil(store.visibleError)
    }

    private func snapshot(id: String = "session", state: String, messages: [RemoteJSON] = [], pending: [RemoteJSON] = []) -> RemoteJSON {
        .object(["id": .string(id), "messages": .array(messages), "pendingInput": .array(pending),
                 "operation": .object(["id": .string(operation), "state": .string(state)])])
    }

    private func photoMessage(_ id: String, _ reference: RemoteJSON) -> RemoteJSON {
        .object(["id": .string(id), "role": .string("user"), "text": .string(""), "images": .array([reference])])
    }

    private func temporaryImageCache() -> RemoteImageCache {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return RemoteImageCache(root: root)
    }

    private func assertLocalPhoto(_ message: RemoteJSON, in cid: String, asset: UUID, store: RemoteStore,
                                  file: StaticString = #filePath, line: UInt = #line) async throws {
        let images = message["images"].array.compactMap(RemoteTranscriptRow.ManagedImage.init)
        XCTAssertEqual(images.map(\.id), [asset], file: file, line: line)
        XCTAssertEqual(store.localImage(cid, message.id, asset)?.preview, photo.preview, file: file, line: line)
        let bytes = try await store.imageData(cid, message.id, .asset(asset), true)
        XCTAssertEqual(bytes?.0, photo.data, file: file, line: line)
        XCTAssertEqual(bytes?.1, "image/png", file: file, line: line)
    }

    private func assertNoImageRequests(_ transport: AttachmentTransport, file: StaticString = #filePath, line: UInt = #line) async {
        let requests = await transport.base.requests
        XCTAssertFalse(requests.contains { $0.path.contains("/images/") || $0.path.hasSuffix("/message-image") }, file: file, line: line)
    }

    private func until(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw RemoteFailure("Fixture did not reach expected send state.") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
