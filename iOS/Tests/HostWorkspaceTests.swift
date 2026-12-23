import Foundation
import XCTest
import ExecRemote
@testable import ExecRemoteStore

private func checkpoint(catalog: String = "1", session: String = "1", epoch: String = "original",
                        unopened: String = "1") -> RemoteChangeNotification {
    .init(epoch: epoch, catalog: catalog, conversations: ["session": session, "unopened": unopened])
}

@MainActor private final class WorkspacePersistence {
    var saved: SavedHosts
    var failsWrites = false
    var connections: [String] = []

    init(_ saved: SavedHosts) { self.saved = saved }

    func save(_ next: SavedHosts) throws {
        if failsWrites { throw RemoteFailure("Directory write failed.") }
        saved = next
    }
}

/// Reuse the request fake, but record cross-host lifetimes and the directory at handshake entry.
@MainActor private final class WorkspacePeer: RemoteTransport {
    let record: SavedHost
    let base = FakeTransport()
    private let persistence: WorkspacePersistence
    private var library: RemoteJSON = .object([:])
    private var notices: AsyncThrowingStream<RemoteChangeNotification, Error>.Continuation?
    private(set) var notice = checkpoint()
    private(set) var handshake: (credential: PairedHost, saved: SavedHosts)?
    var reportedType: RemoteHostType?
    var isSubscribed: Bool { notices != nil }
    var isConnected: Bool { get async { await base.isConnected } }

    init(_ record: SavedHost, persistence: WorkspacePersistence) {
        self.record = record
        self.persistence = persistence
    }

    func connect(_ host: PairedHost) async throws -> RemoteHostType? {
        persistence.connections.append("connect \(record.name)")
        handshake = (host, persistence.saved)
        _ = try await base.connect(host)
        return reportedType
    }

    func disconnect() async {
        await base.disconnect()
        persistence.connections.append("disconnect \(record.name)")
        await stopChanges()
    }

    func changes() async throws -> AsyncThrowingStream<RemoteChangeNotification, Error>? {
        guard notices == nil else { throw RemoteFailure("Duplicate test subscription.") }
        // Keep both the initial checkpoint and the follow-up test barrier, in order.
        let (stream, continuation) = AsyncThrowingStream<RemoteChangeNotification, Error>.makeStream()
        notices = continuation
        continuation.yield(notice)
        return stream
    }

    func stopChanges() async {
        notices?.finish()
        notices = nil
    }

    func emit(_ notice: RemoteChangeNotification) {
        self.notice = notice
        notices?.yield(notice)
    }

    func request(_ method: String, _ path: String, body: RemoteJSON?) async throws -> RemoteJSON {
        let response = try await base.request(method, path, body: body)
        return method == "GET" && path == "/v1/library" ? library : response
    }

    func setCatalog(_ title: String) async {
        await base.setSessions([.object(["id": .string("session"), "title": .string(title)]),
                                .object(["id": .string("unopened")])])
        library = .object(["settings": .object(["systemPrompt": .string(title)])])
    }

    func setTranscript(_ title: String) async {
        await base.setConversation(.object(["id": .string("session"), "title": .string(title), "messages": .array([])]))
    }

    func cacheReads(since offset: Int) async -> [String] {
        await base.requests.dropFirst(offset).filter {
            $0.hasPrefix("GET /v1/conversations") || $0 == "GET /v1/library"
        }
    }
}

@MainActor final class HostWorkspaceTests: XCTestCase {
    private struct Fixture {
        let workspace: HostWorkspace
        let persistence: WorkspacePersistence
        let a: WorkspacePeer
        let b: WorkspacePeer
    }

    func testSwitchingKeepsOneTransportAndRestoresWarmHostWithoutCacheReads() async throws {
        let fixture = try await makeFixture()
        let (workspace, a, b) = (fixture.workspace, fixture.a, fixture.b)
        let storeA = try await start(fixture)
        await storeA.open("session").value
        storeA.drafts["session"] = "Draft A"

        await workspace.selectHost(b.record.id)
        let storeB = workspace.activeStore
        try await until { storeB.lastChangeNotification == b.notice }
        let aConnected = await a.isConnected, bConnected = await b.isConnected
        XCTAssertFalse(aConnected)
        XCTAssertTrue(bConnected)
        XCTAssertEqual(storeB.conversations.first?["title"].string, "B")
        XCTAssertEqual(storeB.library["settings"]["systemPrompt"].string, "B")
        XCTAssertNil(storeB.drafts["session"])
        await storeB.open("session").value
        storeB.drafts["session"] = "Draft B"

        let before = await a.base.requests.count
        await workspace.selectHost(a.record.id)
        try await until { a.isSubscribed }
        // A notice that only changes a nonresident revision is a safe barrier.
        let barrier = checkpoint(unopened: "2")
        a.emit(barrier)
        try await until { storeA.lastChangeNotification == barrier }

        let reads = await a.cacheReads(since: before)
        XCTAssertEqual(reads, [])
        XCTAssertEqual(fixture.persistence.connections, ["connect A", "disconnect A", "connect B", "disconnect B", "connect A"])
        XCTAssertTrue(workspace.activeStore === storeA)
        XCTAssertTrue(storeA.connected)
        XCTAssertFalse(storeB.connected)
        XCTAssertEqual(storeA.conversations.first?["title"].string, "A")
        XCTAssertEqual(storeA.library["settings"]["systemPrompt"].string, "A")
        XCTAssertEqual(storeA.selected, "session")
        XCTAssertEqual(storeA.snapshot["title"].string, "Transcript A")
        XCTAssertEqual(storeA.drafts["session"], "Draft A")
        XCTAssertEqual(storeB.drafts["session"], "Draft B")
    }

    func testClientLabelFollowsNextConnectionIncludingWarmHostSwitch() async throws {
        var preference: String?
        let fixture = try await makeFixture(clientLabel: { preference })
        let (workspace, a, b) = (fixture.workspace, fixture.a, fixture.b)
        let storeA = try await start(fixture)
        XCTAssertEqual(a.handshake?.credential.deviceName, ClientLabel.fallback)

        preference = "  Travel 📱  "
        workspace.sceneChanged(.background)
        try await until { !a.isSubscribed && !storeA.connected }
        workspace.sceneChanged(.active)
        try await until { storeA.lastChangeNotification == a.notice }
        XCTAssertEqual(a.handshake?.credential.deviceName, "Travel 📱")
        XCTAssertEqual(a.handshake?.credential.devicePrivateKey, a.record.credential.devicePrivateKey)

        preference = "Office"
        XCTAssertTrue(storeA.connected)
        XCTAssertEqual(a.handshake?.credential.deviceName, "Travel 📱")
        await workspace.selectHost(b.record.id)
        try await until { b.isSubscribed }
        XCTAssertEqual(b.handshake?.credential.deviceName, "Office")
        XCTAssertEqual(b.handshake?.credential.devicePrivateKey, b.record.credential.devicePrivateKey)

        preference = "Return"
        await workspace.selectHost(a.record.id)
        try await until { a.isSubscribed }
        XCTAssertTrue(workspace.activeStore === storeA)
        XCTAssertEqual(a.handshake?.credential.deviceName, "Return")
        XCTAssertEqual(a.handshake?.credential.devicePrivateKey, a.record.credential.devicePrivateKey)
        XCTAssertEqual(storeA.host?.deviceName, a.record.credential.deviceName)
        XCTAssertEqual(fixture.persistence.saved.hosts.map(\.credential.deviceName),
                       [a.record.credential.deviceName, b.record.credential.deviceName])
    }

    func testReturningHostRefreshesChangedRevisionsAndCatchesUpAfterEpochChange() async throws {
        let fixture = try await makeFixture()
        let (workspace, a, b) = (fixture.workspace, fixture.a, fixture.b)
        let store = try await start(fixture)
        await store.open("session").value

        let updates: [(notice: RemoteChangeNotification, catalog: String?, transcript: String?)] = [
            (checkpoint(catalog: "2"), "Updated catalog", nil),
            (checkpoint(catalog: "2", session: "2"), nil, "Updated transcript"),
            (checkpoint(catalog: "2", session: "2", epoch: "restarted"), "Restarted catalog", "Restarted transcript")
        ]
        var catalog = "A", transcript = "Transcript A"
        for update in updates {
            await workspace.selectHost(b.record.id)
            try await until { b.isSubscribed }
            let before = await a.base.requests.count
            var expected: [String] = []
            if let title = update.catalog {
                await a.setCatalog(title)
                catalog = title
                expected += ["GET /v1/conversations", "GET /v1/library"]
            }
            if let title = update.transcript {
                await a.setTranscript(title)
                transcript = title
                expected.append("GET /v1/conversations/session/sync")
            }
            a.emit(update.notice)
            await workspace.selectHost(a.record.id)
            try await until { store.lastChangeNotification == update.notice }

            let reads = await a.cacheReads(since: before)
            XCTAssertEqual(reads.sorted(), expected.sorted(), "\(update.notice)")
            XCTAssertEqual(store.conversations.first?["title"].string, catalog)
            XCTAssertEqual(store.library["settings"]["systemPrompt"].string, catalog)
            XCTAssertEqual(store.snapshot["title"].string, transcript)
        }
    }

    func testReturningHostBlocksStaleDeleteUntilCatalogIsCurrent() async throws {
        let fixture = try await makeFixture()
        let (workspace, a, b) = (fixture.workspace, fixture.a, fixture.b)
        let store = try await start(fixture)
        let original = try XCTUnwrap(store.conversations.first)
        XCTAssertTrue(store.canDeleteConversation(original))
        await workspace.selectHost(b.record.id)
        await a.base.setSessions([.object(["id": .string("session"), "title": .string("Now running"),
                                         "operation": .object(["state": .string("running")])])])
        await a.base.holdNextRequest("GET", "/v1/conversations")
        let updated = checkpoint(catalog: "2", session: "2")
        a.emit(updated)

        await workspace.selectHost(a.record.id)
        try await until { await a.base.waitingForRequest }
        XCTAssertTrue(store.connected)
        XCTAssertEqual(store.conversations.first?["title"].string, "A")
        XCTAssertFalse(store.canDeleteConversation(original))
        await store.deleteConversation("session")
        let requests = await a.base.requests
        XCTAssertFalse(requests.contains("DELETE /v1/conversations/session"))

        await a.base.releaseRequest()
        try await until { store.lastChangeNotification == updated }
        XCTAssertTrue(store.canModifyHost)
        XCTAssertEqual(store.conversations.first?["title"].string, "Now running")
        // A current, running session can be deleted after confirmation. The
        // earlier stale attempt must not be replayed as part of catching up.
        let current = try XCTUnwrap(store.conversations.first)
        XCTAssertEqual(current["operation"]["state"].string, "running")
        XCTAssertTrue(store.canDeleteConversation(current))
        let caughtUp = await a.base.requests
        XCTAssertFalse(caughtUp.contains("DELETE /v1/conversations/session"))
        await store.deleteConversation(current.id)
        let confirmed = await a.base.requests
        XCTAssertEqual(confirmed.filter { $0 == "DELETE /v1/conversations/session" }.count, 1)
    }

    func testColdTranscriptOpenedDuringWarmReconnectLoadsEvenForUnchangedNotice() async throws {
        let fixture = try await makeFixture()
        let (workspace, a, b) = (fixture.workspace, fixture.a, fixture.b)
        let store = try await start(fixture)
        await workspace.selectHost(b.record.id)
        await a.base.setSnapshot(.object(["id": .string("unopened"), "title": .string("An unopened transcript"),
                                        "messages": .array([])]), for: "unopened")
        await a.base.holdNextConnection()
        let before = await a.base.requests.count
        await workspace.selectHost(a.record.id)
        try await until { await a.base.waitingForConnection }
        await store.open("unopened").value
        XCTAssertEqual(store.snapshot, .null)

        await a.base.releaseConnection()
        try await until { store.lastChangeNotification == a.notice }
        XCTAssertEqual(store.snapshot["title"].string, "An unopened transcript")
        let reads = await a.cacheReads(since: before)
        XCTAssertEqual(reads, ["GET /v1/conversations/unopened/sync"])
    }

    func testPendingCommandBlocksSwitchUntilAcknowledged() async throws {
        let fixture = try await makeFixture()
        let (workspace, a, b) = (fixture.workspace, fixture.a, fixture.b)
        let store = try await start(fixture)
        await a.base.holdNextRequest("PATCH", "/v1/library")
        let command = Task {
            await store.mutate("PATCH", "/v1/library", .object(["settings": .object(["systemPrompt": .string("New prompt")])]))
        }
        defer { command.cancel() }
        try await until { await a.base.waitingForRequest }

        XCTAssertFalse(workspace.canChangeHost)
        await workspace.pair("not an invitation")
        XCTAssertNil(store.error, "Do not even parse invitations during a pending command.")
        workspace.renameHost(b.record.id, to: "Not yet")
        await workspace.forgetHost(b.record.id)
        await workspace.selectHost(b.record.id)
        XCTAssertEqual(fixture.persistence.saved.hosts.map(\.name), ["A", "B"])
        XCTAssertTrue(workspace.activeStore === store)
        XCTAssertEqual(fixture.persistence.saved.selectedID, a.record.id)
        XCTAssertEqual(fixture.persistence.connections, ["connect A"])

        await a.base.releaseRequest()
        await command.value
        XCTAssertTrue(workspace.canChangeHost)
        await workspace.selectHost(b.record.id)
        try await until { b.isSubscribed }
        XCTAssertEqual(workspace.selectedHostID, b.record.id)
    }

    func testDirtySharedSettingsBlockPairing() async throws {
        let fixture = try await makeFixture()
        let store = try await start(fixture)
        store.showSettings()
        store.settings.prompt += " (edited)"
        XCTAssertFalse(fixture.workspace.canChangeHost)
        await fixture.workspace.pair("not an invitation")
        XCTAssertNil(store.error)
        XCTAssertTrue(store.settings.hasUnsavedChanges)
        XCTAssertTrue(store.settings.isPresented)
    }

    func testFailedSelectionWriteLeavesCurrentHostConnected() async throws {
        let fixture = try await makeFixture()
        let (workspace, a, b) = (fixture.workspace, fixture.a, fixture.b)
        let store = try await start(fixture)
        fixture.persistence.failsWrites = true

        await workspace.selectHost(b.record.id)

        XCTAssertEqual(store.error, "Directory write failed.")
        XCTAssertEqual(workspace.selectedHostID, a.record.id)
        XCTAssertEqual(fixture.persistence.saved.selectedID, a.record.id)
        XCTAssertTrue(workspace.activeStore === store)
        let connected = await a.isConnected
        XCTAssertTrue(connected)
        XCTAssertEqual(fixture.persistence.connections, ["connect A"])
    }

    func testPairAndRescanSavePendingCredentialBeforeHandshakeAndReuseExactKey() async throws {
        let fixture = try await makeFixture(savedHosts: false, clientLabel: { "  Pairing phone  " })
        let (workspace, a) = (fixture.workspace, fixture.a)
        workspace.sceneChanged(.active)
        var invitation = a.record.credential.invitation
        invitation.secret = String(repeating: "1", count: 64)
        a.reportedType = .mac
        var untrusted = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(invitation)) as? [String: Any])
        untrusted["hostType"] = "server"
        await workspace.pair(String(decoding: try JSONSerialization.data(withJSONObject: untrusted), as: UTF8.self))
        let store = workspace.activeStore
        try await until { store.lastChangeNotification == a.notice }

        let initial = try XCTUnwrap(a.handshake)
        let host = try XCTUnwrap(initial.saved.hosts.first)
        XCTAssertEqual(host.name, "Host")
        XCTAssertNil(host.effectiveHostType, "Never seed discovery from an invitation.")
        XCTAssertEqual(fixture.persistence.saved.hosts.first?.discoveredHostType, .mac)
        XCTAssertEqual(initial.saved.selectedID, host.id)
        XCTAssertEqual(initial.credential.deviceName, "Pairing phone")
        XCTAssertEqual(host.credential.deviceName, ClientLabel.fallback)
        XCTAssertEqual(fixture.persistence.saved.hosts.first?.credential.deviceName, ClientLabel.fallback)
        XCTAssertEqual(host.credential.devicePrivateKey, initial.credential.devicePrivateKey)
        XCTAssertEqual(host.credential.invitation.secret, invitation.secret)
        XCTAssertNil(fixture.persistence.saved.hosts.first?.credential.invitation.secret)
        workspace.setHostTypeOverride(.server, for: host.id)
        workspace.renameHost(host.id, to: "Office Mac")
        store.drafts["session"] = "Keep this draft"

        invitation.secret = String(repeating: "2", count: 64)
        await a.base.setFailConnections(true)
        await workspace.pair(String(decoding: try JSONEncoder().encode(invitation), as: UTF8.self))
        try await until { workspace.activeStore.showsConnectionFailure }

        let retry = try XCTUnwrap(a.handshake)
        XCTAssertEqual(retry.saved.hosts.map(\.id), [host.id])
        XCTAssertEqual(retry.saved.hosts.first?.name, "Office Mac")
        XCTAssertEqual(retry.saved.hosts.first?.discoveredHostType, .mac)
        XCTAssertEqual(retry.saved.hosts.first?.hostTypeOverride, .server)
        XCTAssertEqual(retry.saved.selectedID, host.id)
        XCTAssertEqual(retry.saved.hosts.first?.credential.devicePrivateKey, host.credential.devicePrivateKey)
        XCTAssertEqual(retry.credential.devicePrivateKey, host.credential.devicePrivateKey)
        XCTAssertEqual(retry.credential.invitation.secret, invitation.secret)
        XCTAssertEqual(retry.saved.hosts.first?.credential.invitation.secret, invitation.secret)
        XCTAssertEqual(fixture.persistence.saved.hosts.first?.credential.invitation.secret, invitation.secret)
        XCTAssertTrue(workspace.activeStore === store)
        XCTAssertEqual(store.drafts["session"], "Keep this draft")
    }

    func testHostTypeOverrideIsLocalAndSurvivesAReadyInFlight() async throws {
        let fixture = try await makeFixture()
        let (workspace, a, b) = (fixture.workspace, fixture.a, fixture.b)
        a.reportedType = .server
        await a.base.holdNextConnection()
        workspace.sceneChanged(.active)
        try await until { await a.base.waitingForConnection }
        workspace.setHostTypeOverride(.mac, for: a.record.id)
        workspace.setHostTypeOverride(.server, for: b.record.id)
        await a.base.releaseConnection()
        try await until { a.isSubscribed }

        XCTAssertEqual(fixture.persistence.saved.hosts.map(\.discoveredHostType), [.server, nil])
        XCTAssertEqual(fixture.persistence.saved.hosts.map(\.effectiveHostType), [.mac, .server])
        fixture.persistence.failsWrites = true
        workspace.setHostTypeOverride(nil, for: a.record.id)
        XCTAssertEqual(workspace.activeStore.error, "Directory write failed.")
        XCTAssertEqual(workspace.savedHosts.first?.hostTypeOverride, .mac)
        fixture.persistence.failsWrites = false
        workspace.setHostTypeOverride(nil, for: a.record.id)
        XCTAssertEqual(fixture.persistence.saved.hosts.map(\.hostTypeOverride), [nil, .server])
        XCTAssertEqual(workspace.savedHosts.map(\.effectiveHostType), [.server, .server])
        XCTAssertEqual(fixture.persistence.connections, ["connect A"])
        XCTAssertEqual(fixture.persistence.saved.selectedID, a.record.id)
    }

    func testDiscoveryUpdatesOnReconnectButMissingReportKeepsLastKnownType() async throws {
        let fixture = try await makeFixture()
        let (workspace, a, b) = (fixture.workspace, fixture.a, fixture.b)
        a.reportedType = .server
        _ = try await start(fixture)
        XCTAssertEqual(fixture.persistence.saved.hosts.first?.effectiveHostType, .server)
        for report: RemoteHostType? in [.mac, nil] {
            await workspace.selectHost(b.record.id)
            try await until { b.isSubscribed }
            a.reportedType = report
            await workspace.selectHost(a.record.id)
            try await until { a.isSubscribed }
            XCTAssertEqual(fixture.persistence.saved.hosts.map(\.effectiveHostType), [.mac, nil])
        }
    }

    func testRenameTargetsInactiveHostAndPersistsOnlyValidNames() async throws {
        let fixture = try await makeFixture()
        let (workspace, a, b) = (fixture.workspace, fixture.a, fixture.b)
        let store = try await start(fixture)

        workspace.renameHost(b.record.id, to: "  Office Mac\n")
        workspace.renameHost(b.record.id, to: "a")
        XCTAssertEqual(store.error, "Another host already uses that name.")
        workspace.renameHost(b.record.id, to: " \n")
        workspace.renameHost(UUID(), to: "Unknown")
        fixture.persistence.failsWrites = true
        workspace.renameHost(b.record.id, to: "Not saved")

        XCTAssertEqual(store.error, "Directory write failed.")
        XCTAssertEqual(workspace.savedHosts.map(\.name), ["A", "Office Mac"])
        XCTAssertEqual(fixture.persistence.saved.hosts.map(\.name), ["A", "Office Mac"])
        XCTAssertEqual(workspace.selectedHostID, a.record.id)
        XCTAssertEqual(fixture.persistence.saved.selectedID, a.record.id)
        XCTAssertTrue(workspace.activeStore === store)
        XCTAssertEqual(fixture.persistence.connections, ["connect A"])
    }

    func testForgettingUnopenedHostPurgesOnlyItsCacheAfterSuccessfulWrite() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = RemoteImageCache(root: root)
        // The selected Mac must remain selected even if it's not the first remaining entry.
        let first = try record("First", route: "c", keyByte: 3)
        let fixture = try await makeFixture(otherHosts: [first], imageCache: cache)
        let (workspace, a, b) = (fixture.workspace, fixture.a, fixture.b)
        let store = try await start(fixture)
        let cid = UUID(), key = RemoteImageCache.Key(messageID: "", source: .asset(UUID()))
        let png = Data([137, 80, 78, 71, 13, 10, 26, 10])
        let image = RemoteJSON.object(["data": .string(png.base64EncodedString()), "mediaType": .string("image/png")])
        let active = RemoteImageCache.Namespace(a.record.credential), forgotten = RemoteImageCache.Namespace(b.record.credential)
        for host in [active, forgotten] { _ = try await cache.store(image, host, cid, key) }

        fixture.persistence.failsWrites = true
        await workspace.forgetHost(b.record.id)
        XCTAssertEqual(store.error, "Directory write failed.")
        XCTAssertEqual(workspace.savedHosts.map(\.id), [first.id, a.record.id, b.record.id])
        let before = await cache.read(forgotten, cid, key)
        XCTAssertEqual(before?.0, png)

        fixture.persistence.failsWrites = false
        await workspace.forgetHost(b.record.id)
        await workspace.forgetHost(b.record.id) // A stale dismissal cannot forget the selected host.
        let removed = await cache.read(forgotten, cid, key), retained = await cache.read(active, cid, key)
        XCTAssertNil(removed)
        XCTAssertEqual(retained?.0, png)
        XCTAssertEqual(workspace.savedHosts.map(\.id), [first.id, a.record.id])
        XCTAssertEqual(fixture.persistence.saved.hosts.map(\.id), [first.id, a.record.id])
        XCTAssertEqual(workspace.selectedHostID, a.record.id)
        XCTAssertEqual(fixture.persistence.saved.selectedID, a.record.id)
        XCTAssertTrue(workspace.activeStore === store)
        XCTAssertTrue(store.connected && a.isSubscribed)
        XCTAssertEqual(fixture.persistence.connections, ["connect A"])
    }

    func testForgettingSelectedHostKeepsOtherHostThenForgettingLastEmptiesWorkspace() async throws {
        let fixture = try await makeFixture()
        let (workspace, a, b) = (fixture.workspace, fixture.a, fixture.b)
        let store = try await start(fixture)
        store.drafts["session"] = "Keep A"
        await workspace.selectHost(b.record.id)
        try await until { b.isSubscribed }

        await workspace.forgetHost(b.record.id)
        try await until { a.isSubscribed }
        XCTAssertEqual(workspace.savedHosts.map(\.id), [a.record.id])
        XCTAssertEqual(workspace.selectedHostID, a.record.id)
        XCTAssertEqual(fixture.persistence.saved.hosts.map(\.id), [a.record.id])
        XCTAssertEqual(fixture.persistence.saved.selectedID, a.record.id)
        XCTAssertTrue(workspace.activeStore === store)
        XCTAssertEqual(workspace.activeStore.drafts["session"], "Keep A")
        let forgottenConnected = await b.isConnected
        XCTAssertFalse(forgottenConnected)

        await workspace.forgetHost(a.record.id)
        XCTAssertTrue(workspace.savedHosts.isEmpty)
        XCTAssertNil(workspace.selectedHostID)
        XCTAssertTrue(fixture.persistence.saved.hosts.isEmpty)
        XCTAssertNil(fixture.persistence.saved.selectedID)
        XCTAssertNil(workspace.activeStore.host)
        XCTAssertTrue(workspace.activeStore.drafts.isEmpty)
        let lastConnected = await a.isConnected
        XCTAssertFalse(lastConnected)
    }

    private func makeFixture(savedHosts: Bool = true, otherHosts: [SavedHost] = [],
                             imageCache: RemoteImageCache? = nil, clientLabel: @escaping () -> String? = { nil }) async throws -> Fixture {
        let left = try record("A", route: "a", keyByte: 1), right = try record("B", route: "b", keyByte: 2)
        let persistence = WorkspacePersistence(savedHosts ? SavedHosts(hosts: otherHosts + [left, right], selectedID: left.id) : SavedHosts())
        let a = WorkspacePeer(left, persistence: persistence), b = WorkspacePeer(right, persistence: persistence)
        await a.setCatalog("A"); await a.setTranscript("Transcript A")
        await b.setCatalog("B"); await b.setTranscript("Transcript B")
        b.emit(checkpoint(epoch: "other-host"))
        let workspace = HostWorkspace(load: { persistence.saved }, save: persistence.save) { record, saveHost in
            let peer = record.credential.invitation.route == left.credential.invitation.route ? a : b
            return RemoteStore(client: peer, imageCache: imageCache, clientLabel: clientLabel,
                               loadHost: { record.credential }, saveHost: saveHost, hostIsActive: false)
        }
        addTeardownBlock {
            await a.base.releaseConnection()
            await a.base.releaseRequest()
            if await workspace.selectedHostID != nil { await workspace.activeStore.deactivateHost() }
        }
        return Fixture(workspace: workspace, persistence: persistence, a: a, b: b)
    }

    private func record(_ name: String, route: String, keyByte: UInt8) throws -> SavedHost {
        let invitation = try JSONDecoder().decode(PairingInvitation.self, from: JSONEncoder().encode(RemoteJSON.object([
            "version": .number(1), "relay": .string("wss://example.invalid"),
            "route": .string(String(repeating: route, count: 64)),
            "hostKey": .string(Data(repeating: keyByte, count: 32).base64EncodedString()),
            "expires": .number(Date().addingTimeInterval(3600).timeIntervalSince1970), "localDevelopment": .bool(false)
        ])))
        return SavedHost(name: name, credential: PairedHost(invitation: invitation, deviceName: "Workspace fixture"))
    }

    private func start(_ fixture: Fixture) async throws -> RemoteStore {
        let store = fixture.workspace.activeStore
        fixture.workspace.sceneChanged(.active)
        try await until { store.lastChangeNotification == fixture.a.notice }
        return store
    }

    private func until(_ condition: @MainActor () async -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await condition()) {
            guard ContinuousClock.now < deadline else {
                XCTFail("Workspace did not reach the expected state", file: file, line: line)
                throw RemoteFailure("Test synchronization failed.")
            }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}
