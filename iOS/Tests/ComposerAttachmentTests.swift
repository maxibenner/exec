import XCTest
import CryptoKit
import ExecRemote
@testable import ExecRemoteStore

private struct AttachmentTransport: RemoteTransport {
    let base = ActionReadinessTransport()
    let fileID = "cb29cd8e-85ae-4d0d-af25-fae5765ba142"
    let photoID = "67ba4998-3126-4680-9674-d07796bab472"
    var isConnected: Bool { get async { await base.isConnected } }
    func connect(_ host: PairedHost) async throws -> RemoteHostType? { try await base.connect(host) }
    func disconnect() async { await base.disconnect() }
    func request(_ method: String, _ path: String, body: RemoteJSON?) async throws -> RemoteJSON {
        let value = try await base.request(method, path, body: body)
        if method == "POST", path.hasSuffix("/files") { return .object(["id": .string(fileID)]) }
        if method == "POST", path.hasSuffix("/images") {
            return .object(["id": .string(photoID), "name": body?["name"] ?? .null])
        }
        return value
    }
}

@MainActor final class ComposerAttachmentTests: XCTestCase {
    private let route = "/v1/conversations/session"
    private let file = RemoteStore.DraftAttachment(kind: .file, name: "Notes.txt", data: Data("Notes".utf8))
    private let photo = RemoteStore.DraftAttachment(kind: .photo, name: "Photo.jpg", data: Data([1, 2, 3]))
    private let operation = "bf16ad33-7c27-4b2a-aa3d-20cb44e79de8"

    private func makeStore(_ transport: AttachmentTransport) async throws -> RemoteStore {
        let key = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        let invitation = try RemoteJSON.object([
            "version": .number(1), "relay": .string("wss://example.invalid"),
            "route": .string(String(repeating: "a", count: 64)), "hostKey": .string(key),
            "expires": .number(0), "localDevelopment": .bool(false)
        ]).decoded(PairingInvitation.self)
        let host = PairedHost(invitation: invitation, deviceName: "Attachment fixture")
        let store = RemoteStore(client: transport, loadHost: { host }, saveHost: { _ in }, forgetHost: {})
        addTeardownBlock { await transport.base.releaseAll(); await store.suspend() }
        await store.connect()
        await store.open("session").value
        return store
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
        XCTAssertEqual(commands.first?.body?["base64"].string, file.data.base64EncodedString())
        let turn = try XCTUnwrap(commands.last?.body)
        XCTAssertEqual(turn["text"].string, "")
        XCTAssertEqual(turn["files"].array, [.string(transport.fileID)])
        XCTAssertEqual(turn["images"].array.map(\.id), [transport.photoID])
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
        XCTAssertEqual(pending.transcriptMessage["attachmentLabels"].array, [.string("Photo.jpg")])
        store.cancelPendingMessage(rowID: pending.rowID)
        XCTAssertEqual(store.draftAttachments.map(\.id), [photo.id])
        await store.open("other").value
        store.addAttachments([photo], to: target)
        XCTAssertTrue(store.draftAttachments.isEmpty, "A late picker callback cannot target a different conversation")
    }

    private func snapshot(state: String) -> RemoteJSON {
        .object(["id": .string("session"), "messages": .array([]),
                 "operation": .object(["id": .string(operation), "state": .string(state)])])
    }
}
