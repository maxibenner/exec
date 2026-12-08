import XCTest
import ExecRemote
@testable import ExecRemoteStore

@MainActor private final class ImagePeer: RemoteTransport {
    let base = FakeTransport()
    var image: RemoteJSON
    init(_ data: Data) { image = .object(["data": .string(data.base64EncodedString()), "mediaType": .string("image/png")]) }
    var isConnected: Bool { get async { await base.isConnected } }
    func connect(_ host: PairedHost) async throws { try await base.connect(host) }
    func disconnect() async { await base.disconnect() }
    func request(_ method: String, _ path: String, body: RemoteJSON?) async throws -> RemoteJSON {
        let response = try await base.request(method, path, body: body)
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

    func testFailedDeleteKeepsBytesButConfirmedDeletePurgesAndRejectsLateReply() async throws {
        let cache = cache(), (store, peer, host) = try await setup(cache), first = UUID()
        _ = try await store.downloadImage(id, first)
        await peer.base.failNext("DELETE", "/v1/conversations/\(id)", disconnect: false)
        await store.deleteConversation(id)
        let retained = await cache.read(.init(host), cid, first)
        XCTAssertEqual(retained?.0, png)
        let download = try await heldDownload(store, peer)
        await store.deleteConversation(id)
        await peer.base.releaseRequest()
        await expectFailure { _ = try await download.value }
        for image in [first, asset] {
            let deleted = await cache.read(.init(host), cid, image)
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
            let deleted = await cache.read(.init(host), cid, image)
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
        let stale = await cache.read(.init(host), cid, asset)
        XCTAssertNil(stale)
        _ = try await store.downloadImage(id, first)
        store.replaceCredential(host)
        let removed = await cache.read(.init(host), cid, first)
        XCTAssertNil(removed)
        await store.connect(); _ = try await store.downloadImage(id, first)
        await store.forget()
        let forgotten = await cache.read(.init(host), cid, first)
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
        let prior = await cache.read(.init(credential), cid, asset)
        XCTAssertNil(prior)
    }

    func testValidationAndGlobalByteBudget() async throws {
        let cache = cache(limit: png.count), (store, peer, host) = try await setup(cache)
        for (type, encoded) in [("image/jpeg", png.base64EncodedString()), ("image/gif", png.base64EncodedString()),
                                ("image/png", "not base64"), ("image/png", ""),
                                ("image/png", String(repeating: "A", count: ((RemoteImageCache.imageLimit + 2) / 3) * 4 + 1))] {
            peer.image = .object(["mediaType": .string(type), "data": .string(encoded)])
            await expectFailure { _ = try await store.downloadImage(id, asset) }
            let missing = await cache.read(.init(host), cid, asset)
            XCTAssertNil(missing)
        }
        let jpeg = Data([255, 216, 255, 224])
        peer.image = .object(["mediaType": .string("image/jpeg"), "data": .string(jpeg.base64EncodedString())])
        let saved = try await store.downloadImage(id, asset)
        XCTAssertEqual(saved.0, jpeg); XCTAssertEqual(saved.1, "image/jpeg")
        let other = try self.host(key: 42)
        _ = try await cache.store(ImagePeer(png).image, .init(other), cid, asset)
        let evicted = await cache.read(.init(host), cid, asset), present = await cache.read(.init(other), cid, asset)
        XCTAssertNil(evicted); XCTAssertEqual(present?.0, png)
    }
}
