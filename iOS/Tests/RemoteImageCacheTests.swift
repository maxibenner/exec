import CryptoKit
import XCTest
import ExecRemote
import ExecTranscript
@testable import ExecRemoteStore

private extension RemoteStore {
    func downloadImage(_ cid: String, _ asset: UUID) async throws -> (Data, String) {
        let bytes = try await imageData(cid, "", .asset(asset), false)
        return try XCTUnwrap(bytes)
    }
}

@MainActor private final class ImagePeer: RemoteTransport {
    let base = FakeTransport()
    var messageRequests: [RemoteJSON] = []
    var metadata: RemoteJSON = .object([:])
    var rejection: RemoteFailure?
    var image: RemoteJSON
    init(_ data: Data) { image = .object(["data": .string(data.base64EncodedString()), "mediaType": .string("image/png")]) }
    var isConnected: Bool { get async { await base.isConnected } }
    func connect(_ host: PairedHost) async throws -> RemoteHostType? { try await base.connect(host) }
    func disconnect() async { await base.disconnect() }
    func request(_ method: String, _ path: String, body: RemoteJSON?) async throws -> RemoteJSON {
        let response = try await base.request(method, path, body: body)
        if path.hasSuffix("/illustration-image") { messageRequests.append(body ?? .null); return image }
        if path.hasSuffix("/message-image") {
            messageRequests.append(body ?? .null)
            if let rejection { throw rejection }
            return body?["metadataOnly"].bool == true ? metadata : image
        }
        return path.contains("/images/") ? image : response
    }
}

@MainActor final class RemoteImageCacheTests: XCTestCase {
    private let png = Data([137, 80, 78, 71, 13, 10, 26, 10])
    private let cid = UUID(), asset = UUID()
    private var id: String { cid.uuidString.lowercased() }
    private var path: String { "/v1/conversations/\(id)/images/\(asset.uuidString.lowercased())" }
    private func cache(limit: Int = 1024) -> RemoteImageCache {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return RemoteImageCache(root: root, byteLimit: limit)
    }
    private func host(route: String = "a", key: UInt8 = 8) throws -> PairedHost {
        let invitation = try RemoteJSON.object([
            "version": .number(1), "relay": .string("wss://example.invalid"),
            "route": .string(String(repeating: route, count: 64)), "expires": .number(0),
            "hostKey": .string(Data(repeating: key, count: 32).base64EncodedString()), "localDevelopment": .bool(false)
        ]).decoded(PairingInvitation.self)
        return PairedHost(invitation: invitation, deviceName: "Test device")
    }
    private func assetKey(_ id: UUID) -> RemoteImageCache.Key { .init(messageID: "", source: .asset(id)) }
    private func setup(_ cache: RemoteImageCache) async throws -> (RemoteStore, ImagePeer, PairedHost) {
        let peer = ImagePeer(png), credential = try host()
        let store = RemoteStore(client: peer, imageCache: cache, loadHost: { credential })
        await peer.base.setSessions([.object(["id": .string(id)])]); await store.connect()
        return (store, peer, credential)
    }
    private func heldDownload(_ store: RemoteStore, _ peer: ImagePeer) async throws -> Task<(Data, String), Error> {
        await peer.base.holdNextRequest("GET", path)
        let task = Task { try await store.downloadImage(id, asset) }
        for _ in 0..<10_000 {
            if await peer.base.waitingForRequest { return task }
            await Task.yield()
        }
        task.cancel(); await peer.base.releaseRequest()
        throw RemoteFailure("Download never reached the transport.")
    }
    private func expectFailure(_ action: () async throws -> Void, line: UInt = #line) async {
        do { try await action(); XCTFail("Expected rejection", line: line) } catch {}
    }

    private let pixel = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGPgEpEDAABoAD1UCKP3AAAAAElFTkSuQmCC"

    private func publish(on store: RemoteStore, html: String = "<p>Chart</p>") throws -> RemoteTranscriptRow.IllustrationImages {
        let revision = SHA256.hash(data: Data(html.utf8)).map { String(format: "%02x", $0) }.joined()
        let args: RemoteJSON = .object(["path": .string("chart.html"), "revision": .string(revision), "summary": .string("Chart"),
            "sources": .array([.object(["kind": .string("image"), "name": .string("photo"), "source": .string("private/chart.png")])])])
        let plan: RemoteJSON = .object(["role": .string("assistant"), "id": .string("plan"), "status": .string("completed"),
            "calls": .array([.object(["id": .string("c"), "name": .string("show_file"), "arguments": args])])])
        let result: RemoteJSON = .object(["role": .string("tool"), "id": .string(asset.uuidString), "callID": .string("c"),
            "outcome": .string("completed"), "text": .string("Chart"), "details": .object(["type": .string("html"), "version": .number(1),
                "name": .string("chart.html"), "source": .string(html), "revision": .string(revision)])])
        store.selected = id
        store.snapshot = .object(["id": .string(id), "messages": .array([plan, result])])
        return try XCTUnwrap(RemoteTranscriptRow.project(store.snapshot).first?.illustrationImages)
    }

    func testIllustrationCacheOnlyAndOneNamedPairedReadWithScopedOfflineReuse() async throws {
        let cache = cache(), (store, peer, credential) = try await setup(cache)
        let publication = try publish(on: store), initial = await peer.base.requests
        peer.image = .object(["value": .string(pixel)])
        let missing = try await store.illustrationImage(id, publication, "photo", true)
        XCTAssertNil(missing)
        await expectFailure { _ = try await store.illustrationImage(id, publication, "private/chart.png", false) }
        let conversation = id
        async let first = store.illustrationImage(conversation, publication, "photo", false)
        async let second = store.illustrationImage(conversation, publication, "photo", false)
        let values = try await [first, second]
        XCTAssertEqual(values, [pixel, pixel])
        let offline = RemoteStore(client: peer, imageCache: cache, loadHost: { credential })
        _ = try publish(on: offline)
        let restored = try await offline.illustrationImage(id, publication, "photo", true)
        XCTAssertEqual(restored, pixel)
        let changed = try publish(on: offline, html: "<p>Changed</p>")
        await expectFailure { _ = try await offline.illustrationImage(id, publication, "photo", true) }
        let newRevision = try await offline.illustrationImage(id, changed, "photo", true)
        XCTAssertNil(newRevision)
        let requests = await peer.base.requests
        XCTAssertEqual(requests.dropFirst(initial.count), ["POST /v1/conversations/\(id)/illustration-image"])
        XCTAssertEqual(peer.messageRequests, [.object(["publicationID": .string(asset.uuidString.lowercased()), "name": .string("photo")])])
        let key = RemoteImageCache.Key(publication: publication, name: "photo")
        let otherHost = await cache.read(.init(try host(key: 9)), cid, key)
        let otherConversation = await cache.read(.init(credential), UUID(), key)
        let managed = await cache.read(.init(credential), cid, assetKey(asset))
        XCTAssertNil(otherHost); XCTAssertNil(otherConversation); XCTAssertNil(managed)
        store.replaceCredential(credential)
        let purged = await cache.read(.init(credential), cid, key)
        XCTAssertNil(purged)
    }

    func testIllustrationRejectsInvalidResponsesAndRevokedInFlightPublication() async throws {
        let cache = cache(), (store, peer, credential) = try await setup(cache), publication = try publish(on: store)
        for invalid in ["https://example.org/a.png", "data:image/gif;base64,R0lG", "data:image/png;base64,???",
                        "data:image/png;base64," + png.base64EncodedString(), pixel.replacingOccurrences(of: "png", with: "jpeg"),
                        "data:image/png;base64," + Data(repeating: 0, count: 2 * 1024 * 1024 + 1).base64EncodedString()] {
            peer.image = .object(["value": .string(invalid)])
            await expectFailure { _ = try await store.illustrationImage(id, publication, "photo", false) }
        }
        peer.image = .object(["value": .string(pixel)])
        await peer.base.holdNextRequest("POST", "/v1/conversations/\(id)/illustration-image")
        let pending = Task { try await store.illustrationImage(id, publication, "photo", false) }
        for _ in 0..<10_000 {
            if await peer.base.waitingForRequest { break }
            await Task.yield()
        }
        let held = await peer.base.waitingForRequest
        XCTAssertTrue(held)
        let previous = store.snapshot
        store.snapshot = .null
        store.snapshot = previous // Restoring the page must not revive the old in-flight read.
        await peer.base.releaseRequest()
        await expectFailure { _ = try await pending.value }
        let file = await cache.read(.init(credential), cid, .init(publication: publication, name: "photo"))
        XCTAssertNil(file)
    }

    func testUploadedAndDownloadedAssetsShareTheDiskCache() async throws {
        let encoded = try XCTUnwrap(pixel.split(separator: ",").last.map(String.init))
        let bytes = try XCTUnwrap(Data(base64Encoded: encoded))
        let cache = cache(limit: bytes.count), namespace = RemoteImageCache.Namespace(try host())
        let response: RemoteJSON = .object(["data": .string(encoded), "mediaType": .string("image/png")])
        _ = try await cache.store(response, namespace, cid, assetKey(asset))

        let upload = UUID(), key = RemoteImageCache.Key(messageID: "canonical-row", source: .asset(upload))
        cache.seedUpload(bytes, namespace, cid, asset: upload, mediaType: "image/jpeg")
        let invalid = await cache.read(namespace, cid, key)
        XCTAssertNil(invalid, "Uploads use the same content validation as downloads.")

        cache.seedUpload(bytes, namespace, cid, asset: upload, mediaType: "image/png")
        let reopened = RemoteImageCache(root: cache.root, byteLimit: bytes.count)
        let restored = await reopened.read(namespace, cid, key)
        let evicted = await reopened.read(namespace, cid, assetKey(asset))
        XCTAssertEqual(restored?.0, bytes)
        XCTAssertEqual(restored?.1, "image/png")
        XCTAssertNil(evicted, "Uploads and downloads share the same disk budget.")
        reopened.purge(namespace, conversation: cid)
        let purged = await cache.read(namespace, cid, key)
        XCTAssertNil(purged)
    }

    func testOnDemandScopedGETAndOfflineReuseAfterRestart() async throws {
        let cache = cache(), (store, peer, credential) = try await setup(cache)
        let initial = await peer.base.requests
        XCTAssertFalse(initial.contains(where: { $0.contains("/images/") }))
        await expectFailure { _ = try await store.downloadImage("../\(id)", asset) }
        let (data, type) = try await store.downloadImage(id, asset)
        XCTAssertEqual(data, png); XCTAssertEqual(type, "image/png")
        _ = try await store.downloadImage(id, asset)
        let requests = await peer.base.requests
        XCTAssertEqual(requests.dropFirst(initial.count), ["GET \(path)"])

        let offline = RemoteStore(client: peer, imageCache: cache, loadHost: { credential })
        let reused = try await offline.downloadImage(id.uppercased(), asset)
        XCTAssertEqual(reused.0, data)
        await expectFailure { _ = try await offline.downloadImage(UUID().uuidString, asset) }
        for other in [try host(key: 9), try host(route: "b")] {
            let different = RemoteStore(client: peer, imageCache: cache, loadHost: { other })
            await expectFailure { _ = try await different.downloadImage(id, asset) }
        }
        await offline.deactivateHost()
        await expectFailure { _ = try await offline.downloadImage(id, asset) }
        let afterOffline = await peer.base.requests
        XCTAssertEqual(requests, afterOffline)
    }

    func testMessageDownloadsAreScopedCoalescedAndRestoredWithoutNetwork() async throws {
        let cache = cache(), (store, peer, credential) = try await setup(cache)
        let message = UUID().uuidString, other = UUID().uuidString
        let url = "https://example.invalid/screen.png", workspace = "docs/screen shot.png"
        let endpoint = "/v1/conversations/\(id)/message-image"
        let initial = await peer.base.requests
        let missing = try await store.imageData(id, message, .workspace(workspace), true)
        let noRatio = await store.imageRatio(id, message, .https(url))
        let afterMount = await peer.base.requests
        XCTAssertNil(missing); XCTAssertNil(noRatio); XCTAssertEqual(initial, afterMount)

        let conversation = id
        async let first = store.imageData(conversation, message, .workspace(workspace), false)
        async let second = store.imageData(conversation, message, .workspace(workspace), false)
        let both = try await (first, second)
        XCTAssertEqual(both.0?.0, png); XCTAssertEqual(both.1?.0, png)
        _ = try await store.imageData(id, message, .https(url), false)
        let requests = await peer.base.requests
        XCTAssertEqual(Array(requests.dropFirst(initial.count)), Array(repeating: "POST \(endpoint)", count: 2))
        XCTAssertEqual(peer.messageRequests, [workspace, url].map { .object([
            "messageID": .string(message), "source": .string($0), "metadataOnly": .bool(false)
        ]) })

        let offline = RemoteStore(client: peer, imageCache: cache, loadHost: { credential })
        for source in [MarkdownImageSource.workspace(workspace), .https(url)] {
            let restored = try await offline.imageData(id, message, source, true)
            let different = try await offline.imageData(id, other, source, true)
            XCTAssertEqual(restored?.0, png); XCTAssertEqual(restored?.1, "image/png"); XCTAssertNil(different)
        }
        let afterRestore = await peer.base.requests
        XCTAssertEqual(afterRestore, requests)
    }

    func testMetadataMemoizesHitsAndMissesAndTapSupersedesMiss() async throws {
        let (store, peer, _) = try await setup(cache()), message = UUID().uuidString
        let local = MarkdownImageSource.workspace("image.png")
        let absent = await store.imageRatio(id, message, local)
        let stillAbsent = await store.imageRatio(id, message, local)
        XCTAssertNil(absent); XCTAssertNil(stillAbsent)
        peer.metadata = .object(["width": .number(9), "height": .number(6)])
        for _ in 0..<2 {
            let ratio = await store.imageRatio(id, message, .asset(asset))
            XCTAssertEqual(ratio, 1.5)
        }
        XCTAssertEqual(peer.messageRequests, ["image.png", "asset:" + asset.uuidString.lowercased()].map { .object([
            "messageID": .string(message), "source": .string($0), "metadataOnly": .bool(true)
        ]) })
        peer.image = .object(["data": .string(png.base64EncodedString()), "mediaType": .string("image/png"),
                              "width": .number(6), "height": .number(9)])
        _ = try await store.imageData(id, message, local, false)
        let loaded = await store.imageRatio(id, message, local)
        XCTAssertEqual(loaded, CGFloat(6) / 9); XCTAssertEqual(peer.messageRequests.count, 3)
    }

    func testOldHostDenialIsActionableWithoutFallback() async throws {
        let (store, peer, _) = try await setup(cache()), message = UUID().uuidString
        store.selected = id
        let initial = await peer.base.requests
        peer.rejection = RemoteFailure("This operation is unavailable to remote devices.", kind: .rejected, statusCode: 403)
        _ = await store.imageRatio(id, message, .workspace("image.png"))
        XCTAssertNil(store.visibleError, "Mount-time metadata failure should stay silent")
        do {
            _ = try await store.imageData(id, message, .workspace("image.png"), false)
            XCTFail("Expected rejection")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Update and relaunch Exec on your Mac"))
            XCTAssertEqual(store.visibleError, error.localizedDescription)
        }
        let requests = await peer.base.requests
        XCTAssertEqual(Array(requests.dropFirst(initial.count)), Array(repeating: "POST /v1/conversations/\(id)/message-image", count: 2))
    }

    func testLateMetadataCannotRepopulateAfterCredentialReplacement() async throws {
        let (store, peer, credential) = try await setup(cache()), message = UUID().uuidString
        peer.metadata = .object(["width": .number(5), "height": .number(2)])
        let source = MarkdownImageSource.workspace("image.png")
        await peer.base.holdNextRequest("POST", "/v1/conversations/\(id)/message-image")
        let pending = Task { await store.imageRatio(id, message, source) }
        for _ in 0..<10_000 {
            if await peer.base.waitingForRequest { break }
            await Task.yield()
        }
        let held = await peer.base.waitingForRequest
        guard held else { throw RemoteFailure("Metadata request did not reach the transport.") }
        store.replaceCredential(credential)
        await peer.base.releaseRequest()
        let stale = await pending.value
        XCTAssertNil(stale)
        peer.metadata = .object(["width": .number(6), "height": .number(2)])
        let fresh = await store.imageRatio(id, message, source)
        XCTAssertEqual(fresh, 3); XCTAssertEqual(peer.messageRequests.count, 2)
    }

    func testFailedDeleteKeepsBytesButConfirmedDeletePurgesAndRejectsLateReply() async throws {
        let cache = cache(), (store, peer, host) = try await setup(cache), first = UUID()
        _ = try await store.downloadImage(id, first)
        await peer.base.failNext("DELETE", "/v1/conversations/\(id)", disconnect: false)
        await store.deleteConversation(id)
        let retained = await cache.read(.init(host), cid, assetKey(first))
        XCTAssertEqual(retained?.0, png)
        let download = try await heldDownload(store, peer)
        await store.deleteConversation(id)
        await peer.base.releaseRequest()
        await expectFailure { _ = try await download.value }
        for image in [first, asset] {
            let deleted = await cache.read(.init(host), cid, assetKey(image))
            XCTAssertNil(deleted)
        }
    }

    func testCatalogAfterRestartPrunesAbsentConversationAndInvalidatesLateReply() async throws {
        let cache = cache(), (store, peer, host) = try await setup(cache), first = UUID()
        _ = try await store.downloadImage(id, first)
        let cold = RemoteStore(client: peer, imageCache: cache, loadHost: { host })
        cold.connected = true
        let download = try await heldDownload(cold, peer)
        await peer.base.setSessions([]); try await cold.refresh()
        await peer.base.releaseRequest()
        await expectFailure { _ = try await download.value }
        for image in [first, asset] {
            let deleted = await cache.read(.init(host), cid, assetKey(image))
            XCTAssertNil(deleted)
        }
    }

    func testSwitchPreservesCompletedDownloadOnlyAndRepairAndForgetPurge() async throws {
        let cache = cache(), (store, peer, host) = try await setup(cache), first = UUID()
        _ = try await store.downloadImage(id, first)
        let download = try await heldDownload(store, peer)
        await store.deactivateHost(); store.activateHost()
        await peer.base.releaseRequest()
        await expectFailure { _ = try await download.value }
        let stale = await cache.read(.init(host), cid, assetKey(asset))
        XCTAssertNil(stale)
        _ = try await store.downloadImage(id, first)
        store.replaceCredential(host)
        let removed = await cache.read(.init(host), cid, assetKey(first))
        XCTAssertNil(removed)
        await store.connect(); _ = try await store.downloadImage(id, first)
        await store.forget()
        let forgotten = await cache.read(.init(host), cid, assetKey(first))
        XCTAssertNil(forgotten)
    }

    func testUnreadableSignatureIsAMissAndUnconfirmedPairingCannotReuseBytes() async throws {
        let cache = cache(), (store, peer, credential) = try await setup(cache)
        _ = try await store.downloadImage(id, asset)
        let directories = try FileManager.default.contentsOfDirectory(at: cache.root, includingPropertiesForKeys: nil)
        let namespace = try XCTUnwrap(directories.first)
        XCTAssertEqual(namespace.lastPathComponent.count, 64)
        XCTAssertTrue(namespace.lastPathComponent.allSatisfy(\.isHexDigit))
        let file = namespace.appending(path: cid.uuidString).appending(path: asset.uuidString)
        try Data("corrupt cache".utf8).write(to: file)
        let recovered = try await store.downloadImage(id, asset)
        XCTAssertEqual(recovered.0, png)
        let requests = await peer.base.requests.filter { $0 == "GET \(path)" }
        XCTAssertEqual(requests.count, 2)

        var fresh = credential
        fresh.invitation.secret = String(repeating: "0", count: 64)
        let unconfirmed = RemoteStore(client: peer, imageCache: cache, loadHost: { fresh })
        await expectFailure { _ = try await unconfirmed.downloadImage(id, asset) }
        let prior = await cache.read(.init(credential), cid, assetKey(asset))
        XCTAssertNil(prior)
    }

    func testValidationAndGlobalByteBudget() async throws {
        let cache = cache(limit: png.count), (store, peer, host) = try await setup(cache)
        for (type, encoded) in [("image/jpeg", png.base64EncodedString()), ("image/gif", png.base64EncodedString()),
                                ("image/png", "not base64"), ("image/png", ""),
                                ("image/png", String(repeating: "A", count: ((RemoteImageCache.imageLimit + 2) / 3) * 4 + 1))] {
            peer.image = .object(["mediaType": .string(type), "data": .string(encoded)])
            await expectFailure { _ = try await store.downloadImage(id, asset) }
            let missing = await cache.read(.init(host), cid, assetKey(asset))
            XCTAssertNil(missing)
        }
        let jpeg = Data([255, 216, 255, 224])
        peer.image = .object(["mediaType": .string("image/jpeg"), "data": .string(jpeg.base64EncodedString())])
        let saved = try await store.downloadImage(id, asset)
        XCTAssertEqual(saved.0, jpeg); XCTAssertEqual(saved.1, "image/jpeg")
        let other = try self.host(key: 42)
        _ = try await cache.store(ImagePeer(png).image, .init(other), cid, assetKey(asset))
        let evicted = await cache.read(.init(host), cid, assetKey(asset)), present = await cache.read(.init(other), cid, assetKey(asset))
        XCTAssertNil(evicted); XCTAssertEqual(present?.0, png)
    }
}
