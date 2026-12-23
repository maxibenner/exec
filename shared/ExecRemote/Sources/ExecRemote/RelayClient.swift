import Foundation
import CryptoKit

/// Appearance metadata only; never used to authorize requests or infer capabilities.
public enum RemoteHostType: String, Codable, CaseIterable, Sendable {
    case mac, server
}

public struct PairingInvitation: Codable, Sendable {
    public let version: Int
    public let relay: String
    public let route: String
    public let hostKey: String
    public var secret: String?
    public let expires: Double
    public let localDevelopment: Bool

    public static func parse(_ text: String) throws -> Self {
        guard text.utf8.count < 4096, let data = text.data(using: .utf8) else { throw RemoteFailure("Invalid pairing invitation.") }
        let invitation = try JSONDecoder().decode(Self.self, from: data)
        try invitation.validate()
        guard invitation.expires > Date().timeIntervalSince1970, invitation.secret?.count == 64 else { throw RemoteFailure("This invitation has expired. Create a new pairing invitation on the host.") }
        return invitation
    }
    public func validate() throws {
        guard version == 1, route.count == 64, route.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let key = Data(base64Encoded: hostKey), key.count == 32,
              let url = URLComponents(string: relay), let host = url.host,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.isEmpty || url.path == "/" else { throw RemoteFailure("Invalid pairing invitation.") }
        let octets = host.split(separator: ".").compactMap { UInt8($0) }
        let privateIPv4 = octets.count == 4 && (octets[0] == 127 || octets[0] == 10 || (octets[0] == 192 && octets[1] == 168) || (octets[0] == 172 && (16...31).contains(octets[1])))
        let privateHost = host == "localhost" || host == "[::1]" || host == "::1" || privateIPv4
        guard url.scheme == "wss" || (localDevelopment && url.scheme == "ws" && privateHost) else { throw RemoteFailure("Production relays require wss://. Local development is limited to private networks.") }
    }
}
public struct PairedHost: Codable, Sendable {
    public var invitation: PairingInvitation
    public let devicePrivateKey: Data
    public var deviceName: String
    public init(invitation: PairingInvitation, deviceName: String) {
        self.invitation = invitation
        self.devicePrivateKey = Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        self.deviceName = deviceName
    }
}

/// RFC 9180 authenticated HPKE; sequence counters are owned by CryptoKit.
/// Wire handshake v2 binds responses to both the host challenge and the client's
/// fresh encapsulated key. Invitation format v1 and persistent identities remain valid.
struct SecureChannel {
    static let version = 2
    private var sender: HPKE.Sender
    private var recipient: HPKE.Recipient?
    private let privateKey: Curve25519.KeyAgreement.PrivateKey
    private let hostKey: Curve25519.KeyAgreement.PublicKey
    private let responseInfo: Data
    private static let suite = HPKE.Ciphersuite.Curve25519_SHA256_ChachaPoly
    init(host: PairedHost, challenge: String) throws {
        guard challenge.count == 64, challenge.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let hostBytes = Data(base64Encoded: host.invitation.hostKey) else { throw RemoteFailure("Invalid host handshake.") }
        privateKey = try .init(rawRepresentation: host.devicePrivateKey)
        hostKey = try .init(rawRepresentation: hostBytes)
        sender = try HPKE.Sender(recipientKey: hostKey, ciphersuite: Self.suite,
            info: Data("exec-remote-v2:client:\(challenge)".utf8), authenticatedBy: privateKey)
        responseInfo = Data("exec-remote-v2:host:\(challenge):\(sender.encapsulatedKey.base64EncodedString())".utf8)
    }
    mutating func seal(_ value: RemoteJSON, initial: Bool = false, upload: Bool = false) throws -> RemoteJSON {
        let encoder = JSONEncoder()
        if upload { encoder.outputFormatting = .withoutEscapingSlashes }
        return try seal(encoder.encode(value), initial: initial)
    }
    mutating func seal(_ plaintext: Data, initial: Bool = false) throws -> RemoteJSON {
        var packet: [String: RemoteJSON] = ["ciphertext": .string(try sender.seal(plaintext).base64EncodedString())]
        if initial {
            packet["encapsulatedKey"] = .string(sender.encapsulatedKey.base64EncodedString())
            packet["publicKey"] = .string(privateKey.publicKey.rawRepresentation.base64EncodedString())
        }
        return .object(packet)
    }
    mutating func open(_ packet: RemoteJSON) throws -> RemoteJSON {
        try JSONDecoder().decode(RemoteJSON.self, from: openBytes(packet))
    }
    mutating func openBytes(_ packet: RemoteJSON) throws -> Data {
        guard case .object(let fields) = packet,
              Set(fields.keys).isSubset(of: Set(["ciphertext", "encapsulatedKey", "publicKey"])),
              packet["publicKey"] == .null,
              let encrypted = packet["ciphertext"].string.flatMap({ Data(base64Encoded: $0) }) else { throw RemoteFailure("Invalid encrypted response.") }
        if recipient == nil {
            guard let enc = packet["encapsulatedKey"].string.flatMap({ Data(base64Encoded: $0) }) else { throw RemoteFailure("Missing host identity proof.") }
            recipient = try HPKE.Recipient(privateKey: privateKey, ciphersuite: Self.suite,
                info: responseInfo, encapsulatedKey: enc, authenticatedBy: hostKey)
        } else if packet["encapsulatedKey"] != .null { throw RemoteFailure("Unexpected handshake.") }
        return try recipient!.open(encrypted)
    }
}

private final class RelaySessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
}

// Internal transport seam: tests exercise real HPKE without network traffic.
protocol RelaySocket: Sendable {
    func send(_ text: String) async throws
    func receive() async throws -> String
    func close()
}

private final class WebSocketTransport: RelaySocket, Sendable {
    let task: URLSessionWebSocketTask
    init(session: URLSession, url: URL) {
        task = session.webSocketTask(with: url)
        task.maximumMessageSize = 1024 * 1024
        task.resume()
    }
    func send(_ text: String) async throws { try await task.send(.string(text)) }
    func receive() async throws -> String {
        guard case .string(let text) = try await task.receive() else { throw RemoteFailure("Invalid relay frame.") }
        return text
    }
    func close() { task.cancel(with: .goingAway, reason: nil) }
}

// Cancellation must become visible before its actor cleanup task can run.
// The locked dispatch claim is the boundary after which commands drain, never retry.
private final class RelayRequestCancellation: @unchecked Sendable {
    private enum State { case queued, cancelled, dispatched }
    private let lock = NSLock()
    private var state = State.queued
    func cancel() { lock.withLock { if state == .queued { state = .cancelled } } }
    func claimDispatch() -> Bool {
        lock.withLock {
            guard state == .queued else { return false }
            state = .dispatched
            return true
        }
    }
}

// Keep native peer creation injectable without exposing it in the public API.
struct RelayPeerOffer: Sendable {
    let socket: any RelaySocket
    let sdp: String
    let accept: @Sendable (String) async throws -> Void

    static func prepare() async throws -> Self {
        let (peer, sdp) = try await DirectPeer.offer()
        return Self(socket: peer, sdp: sdp, accept: { try await peer.accept(answer: $0) })
    }
}

/// One ordered API pump and sequential requests. Nothing is retried.
public actor RelayClient {
    private let makeSocket: @Sendable (URL) -> any RelaySocket
    private let prepareOffer: @Sendable () async throws -> RelayPeerOffer
    private var relay: (any RelaySocket)?
    private var relayMonitor: Task<Void, Never>?
    private let beforeDispatch: @Sendable () -> Void
    private var socket: (any RelaySocket)?
    private var channel: SecureChannel?
    private var generation = UUID()
    private var connecting = false
    private var pump: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private let livenessTimeout: Duration
    private let requestTimeout: Duration
    private var lastAuthenticatedTraffic = ContinuousClock.now
    private var supportsChanges = false
    private var supportsUploads = false
    private var supportsStreamedFiles = false
    private static let uploadChunk = 128 * 1024

    private struct Upload {
        enum Source { case base64(Data), file(RemoteUploadFile) }
        let source: Source
        var streaming: Bool { if case .file = source { true } else { false } }
        var offset = 0
        var ack: Int?
        var sending = false
    }

    private enum Payload: Sendable { case json(RemoteJSON), site(Data) }
    private struct Pending {
        let id: String
        let value: Data
        let siteRead: Bool
        var continuation: CheckedContinuation<Payload, Error>?
        let observationID: UUID?
        let cancellation: RelayRequestCancellation
        var upload: Upload?
        // Upload staging cannot have effects; only the final handoff can dispatch.
        var dispatched = false
        let replyLimit: Int
        var bytes = Data()
        var status: Int?
    }
    private var active: Pending?
    private var queue: [Pending] = [] // bounded, FIFO; never carried across connections
    // A site may have any number of dependencies. Only one chunk per HTTP
    // reader is queued here; yield to interactive commands between chunks.
    private var siteQueue: [Pending] = []
    var queuedRequestCount: Int { queue.count + siteQueue.count } // internal deterministic test synchronization
    private struct Observation {
        let id: UUID
        let continuation: AsyncThrowingStream<RemoteChangeNotification, Error>.Continuation
        var ready = false
    }
    private var observation: Observation?
    // Once opted in, keep opening/discarding notices even after a consumer cancels.
    private var optedIn = false

    public init() {
        livenessTimeout = .seconds(70)
        requestTimeout = .seconds(45)
        prepareOffer = RelayPeerOffer.prepare
        beforeDispatch = {}
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil; configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 30
        let session = URLSession(configuration: configuration, delegate: RelaySessionDelegate(), delegateQueue: nil)
        makeSocket = { WebSocketTransport(session: session, url: $0) }
    }
    init(livenessTimeout: Duration = .seconds(70), requestTimeout: Duration = .seconds(45), beforeDispatch: @escaping @Sendable () -> Void = {}, prepareOffer: @escaping @Sendable () async throws -> RelayPeerOffer = RelayPeerOffer.prepare, makeSocket: @escaping @Sendable (URL) -> any RelaySocket) {
        precondition(livenessTimeout > .zero && requestTimeout > .zero)
        self.livenessTimeout = livenessTimeout
        self.requestTimeout = requestTimeout
        self.beforeDispatch = beforeDispatch
        self.prepareOffer = prepareOffer
        self.makeSocket = makeSocket
    }
    deinit {
        relayMonitor?.cancel(); relay?.close()
        socket?.close(); pump?.cancel(); timeout?.cancel(); watchdog?.cancel()
        observation?.continuation.finish()
    }

    var usesDirectTransport: Bool { isConnected && relay != nil }
    public var isConnected: Bool { socket != nil && channel != nil }
    public func disconnect() { endConnection(RemoteFailure("Disconnected. Pending requests were not retried.")) }

    private func endConnection(_ error: any Error) {
        generation = UUID()
        relayMonitor?.cancel(); relayMonitor = nil; relay?.close(); relay = nil
        socket?.close(); socket = nil; channel = nil; connecting = false
        pump?.cancel(); pump = nil; timeout?.cancel(); timeout = nil
        watchdog?.cancel(); watchdog = nil; supportsChanges = false; supportsUploads = false; supportsStreamedFiles = false
        if let request = active {
            request.continuation?.resume(throwing: request.dispatched ? error : Self.notDispatched(error))
        }
        active = nil
        let waiting = queue + siteQueue; queue.removeAll(); siteQueue.removeAll()
        for request in waiting { request.continuation?.resume(throwing: Self.notDispatched(error)) }
        observation?.continuation.finish(throwing: error); observation = nil; optedIn = false
    }
    private func fail(_ error: any Error, generation expected: UUID) {
        guard generation == expected else { return }
        endConnection(error)
    }
    private func expireHandshake(generation expected: UUID) {
        guard connecting else { return }
        fail(Self.interrupted, generation: expected)
    }
    private func expireRequest(_ id: String, generation expected: UUID) {
        guard active?.id == id else { return }
        fail(Self.interrupted, generation: expected)
    }
    // Only subscribed connections promise idle heartbeats (old hosts do not).
    // One timer per generation, not one Task per token. Request deadlines continue
    // to govern active commands, even if they began near the idle deadline.
    private func startWatchdog() {
        guard watchdog == nil else { return }
        let expected = generation
        watchdog = Task { [weak self] in
            while let delay = await self?.livenessDelay(generation: expected) {
                do { try await Task.sleep(for: delay) } catch { return }
            }
        }
    }
    private func livenessDelay(generation expected: UUID) -> Duration? {
        guard generation == expected, optedIn else { return nil }
        if active != nil { return livenessTimeout }
        let remaining = livenessTimeout - lastAuthenticatedTraffic.duration(to: .now)
        guard remaining > .zero else {
            fail(Self.interrupted, generation: expected)
            return nil
        }
        return remaining
    }
    private static var interrupted: RemoteFailure {
        RemoteFailure("Connection interrupted. The request may have taken effect. It was not retried.", kind: .uncertain)
    }
    private static func notDispatched(_ error: any Error) -> RemoteFailure {
        if let failure = error as? RemoteFailure, failure.kind == .notDispatched { return failure }
        return RemoteFailure("Connection ended before the request was sent. It was not retried.", kind: .notDispatched)
    }

    /// Returns only this authenticated handshake's recognized host type, if any.
    @discardableResult
    public func connect(_ host: PairedHost) async throws -> RemoteHostType? {
        try Task.checkCancellation()
        guard !connecting, active == nil else { throw RemoteFailure("A request is still in progress.") }
        disconnect()
        try host.invitation.validate()
        guard let url = URL(string: host.invitation.relay.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/v1/client/" + host.invitation.route) else { throw RemoteFailure("Invalid relay URL.") }
        let socket = makeSocket(url), expected = generation
        self.relay = socket; connecting = true
        let deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(25)) } catch { return }
            await self?.expireHandshake(generation: expected)
        }
        defer { deadline.cancel() }
        do {
            return try await withTaskCancellationHandler {
                // The handshake owns receives until the pump starts; never two readers.
                let challenge = try await Self.receive(socket)
                guard generation == expected else { throw CancellationError() }
                guard challenge["version"].number == Double(SecureChannel.version), let nonce = challenge["challenge"].string else { throw RemoteFailure("Incompatible relay connection. Update both the agent and client; handshake v2 is required.") }
                var channel = try SecureChannel(host: host, challenge: nonce)
                let hello: RemoteJSON = .object(["name": .string(host.deviceName), "invitation": .optional(host.invitation.secret)])
                try await socket.send(Self.text(channel.seal(hello, initial: true)))
                guard generation == expected else { throw CancellationError() }
                let ready = try channel.open(await Self.receive(socket))
                try Task.checkCancellation()
                guard generation == expected else { throw CancellationError() }
                guard case .object(let fields) = ready, fields["ready"] == .bool(true), fields["version"]?.number == Double(SecureChannel.version) else { throw RemoteFailure("Pairing was rejected.") }
                // Authenticated opt-in only. Missing means no change support;
                // never probe its allowlist (which may return 403 before lookup).
                // Ignore new unrelated fields but reject malformed capabilities.
                if let capability = fields["changeNotifications"] {
                    guard case .bool(let enabled) = capability else { throw Self.interrupted }
                    supportsChanges = enabled
                }
                if let capability = fields["attachmentUploads"] {
                    guard case .bool(let enabled) = capability else { throw Self.interrupted }
                    supportsUploads = enabled
                }
                if let capability = fields["streamedFileUploads"] {
                    guard case .bool(let enabled) = capability else { throw Self.interrupted }
                    supportsStreamedFiles = enabled
                }
                if let capability = fields["directWebRTC"] {
                    guard case .bool(let enabled) = capability else { throw Self.interrupted }
                    if enabled {
                        try await negotiate(relay: socket, channel: &channel, generation: expected)
                    }
                }
                try checkHandshake(expected)
                let selected = self.socket ?? socket
                if self.socket == nil { self.relay = nil } // transfer ownership to the API pump
                self.socket = selected
                self.channel = channel; connecting = false
                pump = Task { [weak self] in
                    do {
                        while !Task.isCancelled {
                            let packet = try await Self.receive(selected)
                            guard let self else { return }
                            guard try await self.accept(packet, generation: expected) else { return }
                        }
                    } catch { await self?.fail(Self.interrupted, generation: expected) }
                }
                return fields["hostType"]?.string.flatMap(RemoteHostType.init(rawValue:))
            } onCancel: {
                socket.close()
                Task { await self.fail(CancellationError(), generation: expected) }
            }
        } catch {
            fail(Self.interrupted, generation: expected)
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            throw RemoteFailure("Could not connect or authenticate. Handshake v2 requires an updated agent and client. Check that the agent and relay are running; create a new invitation if this device is not paired.")
        }
    }

    private func checkHandshake(_ expected: UUID) throws {
        try Task.checkCancellation()
        guard generation == expected else { throw CancellationError() }
    }

    private func negotiate(relay: any RelaySocket, channel: inout SecureChannel, generation expected: UUID) async throws {
        // Preparation is the only pre-answer fallback. Once an offer leaves, both
        // sides must agree on selection before either can start dispatching API frames.
        guard let offer = try? await prepareOffer() else { return }
        do { try checkHandshake(expected) } catch { offer.socket.close(); throw error }
        socket = offer.socket // owned even while accept is waiting for open
        try await relay.send(Self.text(channel.seal(.object(["transportOffer": .string(offer.sdp)]))))
        try checkHandshake(expected)
        let answer = try channel.open(await Self.receive(relay))
        try checkHandshake(expected)
        guard case .object(let fields) = answer, fields.count == 1,
              let value = fields["transportAnswer"] else { throw Self.interrupted }

        // No more frames are legal on the relay after the answer if direct wins.
        var direct = false
        switch value {
        case .null: break
        case .string(let sdp):
            do { try await offer.accept(sdp); direct = true } catch { }
        default: throw Self.interrupted
        }
        try checkHandshake(expected)
        if direct {
            relayMonitor = Task { [weak self] in
                _ = try? await relay.receive()
                await self?.fail(Self.interrupted, generation: expected)
            }
        } else {
            offer.socket.close(); socket = nil
        }
        try await relay.send(Self.text(channel.seal(.object(["transportSelect": .string(direct ? "direct" : "relay")]))))
    }

    public func request(_ method: String, _ path: String, body: RemoteJSON? = nil) async throws -> RemoteJSON {
        do {
            guard case let .json(result) = try await perform(method, path, body: body) else { throw Self.interrupted }
            return result
        } catch let rejection as APIRejection { throw rejection.failure }
    }

    /// Keep a private file reference in the queue, not its contents. The host
    /// acknowledges raw byte offsets; only one bounded transport frame is live.
    public func uploadFile(_ conversationID: String, name: String, file: RemoteUploadFile) async throws -> RemoteJSON {
        try Task.checkCancellation()
        guard isConnected else { throw RemoteFailure("Connect to the agent first.", kind: .notDispatched) }
        guard supportsStreamedFiles else { throw RemoteFailure("Update the agent on the host to upload files.", kind: .notDispatched) }
        let path = "/v1/conversations/\(conversationID)/files"
        guard Self.isUpload("POST", path), !name.isEmpty, name.utf8.count <= 1024 else {
            throw RemoteFailure("Invalid file upload.", kind: .notDispatched)
        }
        guard queue.count < 64 else { throw RemoteFailure("Too many pending requests.", kind: .notDispatched) }
        let id = UUID().uuidString.lowercased()
        let start = RemoteJSON.object(["id": .string(id), "filePath": .string(path), "name": .string(name), "size": .number(Double(file.size))])
        do {
            let reply = try await enqueue(id, start, upload: Upload(source: .file(file)), replyLimit: Self.replyLimit("POST", path))
            guard case let .json(result) = reply else { throw Self.interrupted }
            return result
        } catch let rejection as APIRejection { throw rejection.failure }
    }

    /// Only this read uses a non-JSON success body. Keep offsets as UInt64 on
    /// the wire (RemoteJSON.number is a Double), and encode the entry path as null.
    public func siteRead(_ conversation: UUID, messageID: UUID, path: String?, offset: UInt64, length: UInt32) async throws -> Data {
        struct Body: Encodable {
            let messageId: String
            let path: RemoteJSON
            let offset: UInt64
            let length: UInt32
        }
        struct Command: Encodable {
            let id: String
            let method = "POST"
            let path: String
            let body: Body
        }
        try Task.checkCancellation()
        guard isConnected else { throw RemoteFailure("Connect to the agent first.", kind: .notDispatched) }
        guard length <= 256 * 1024 else { throw RemoteFailure("Invalid site chunk length.", kind: .notDispatched) }
        let command = Command(id: UUID().uuidString.lowercased(), path: "/v1/conversations/\(conversation.uuidString.lowercased())/site-read",
                              body: Body(messageId: messageID.uuidString.lowercased(), path: .optional(path), offset: offset, length: length))
        do {
            let reply = try await enqueue(command.id, command, siteRead: true, replyLimit: 512 * 1024)
            guard case let .site(data) = reply else { throw Self.interrupted }
            return data
        } catch let rejection as APIRejection { throw rejection.failure }
    }

    /// Opt in only when authenticated ready advertises support; otherwise no probe.
    /// An explicit 404/405 also means unsupported, but a generic 403 remains an error.
    /// One consumer per client. Await stopChanges() after cancelling the old owner
    /// before replacing it. Neither operation cancels an accepted API command.
    public func changes() async throws -> AsyncThrowingStream<RemoteChangeNotification, Error>? {
        try Task.checkCancellation()
        guard isConnected else { throw RemoteFailure("Connect to the agent first.", kind: .notDispatched) }
        guard supportsChanges else { return nil }
        guard observation == nil else { throw RemoteFailure("Changes are already being observed.") }
        let id = UUID()
        let (stream, continuation) = AsyncThrowingStream<RemoteChangeNotification, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        observation = Observation(id: id, continuation: continuation)
        continuation.onTermination = { [weak self] _ in Task { await self?.endObservation(id) } }
        do {
            _ = try await perform("GET", "/v1/changes/subscribe", observationID: id)
            try Task.checkCancellation()
            return stream
        } catch {
            endObservation(id)
            if Task.isCancelled { throw CancellationError() }
            if let rejection = error as? APIRejection {
                if rejection.status == 404 || rejection.status == 405 { return nil }
                throw rejection.failure
            }
            throw error
        }
    }
    /// Ownership teardown boundary; does not close the socket or stop draining notices.
    public func stopChanges() {
        if let id = observation?.id { endObservation(id) }
    }
    private func endObservation(_ id: UUID) {
        guard observation?.id == id else { return }
        let continuation = observation?.continuation
        observation = nil
        continuation?.finish()
    }

    private static func isUpload(_ method: String, _ path: String) -> Bool {
        guard method == "POST" else { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count == 5 && parts[0].isEmpty && parts[1] == "v1" && parts[2] == "conversations"
            && parts[3].utf8.count == 36 && UUID(uuidString: String(parts[3])) != nil
            && (parts[4] == "files" || parts[4] == "images")
    }

    private static func replyLimit(_ method: String, _ path: String) -> Int {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        if method == "GET", parts.count == 6, parts[0].isEmpty, parts[1] == "v1", parts[2] == "conversations",
           UUID(uuidString: String(parts[3])) != nil, parts[4] == "images", UUID(uuidString: String(parts[5])) != nil {
            return (MessageImageLimits.bytes + 2) / 3 * 4 + 4096
        }
        return 32 * 1024 * 1024
    }

    private func perform(_ method: String, _ path: String, body: RemoteJSON? = nil, observationID: UUID? = nil) async throws -> Payload {
        try Task.checkCancellation()
        guard isConnected else { throw RemoteFailure("Connect to the agent first.", kind: .notDispatched) }
        guard queue.count < 64 else { throw RemoteFailure("Too many pending requests.", kind: .notDispatched) }
        guard !path.hasSuffix("/site-read") else { throw RemoteFailure("Use a site read for this endpoint.", kind: .notDispatched) }
        let id = UUID().uuidString.lowercased()
        let value: RemoteJSON
        let upload: Upload?
        if Self.isUpload(method, path) {
            guard supportsUploads else {
                throw RemoteFailure("Update the agent on the host to upload attachments.", kind: .notDispatched)
            }
            // Never retain an arbitrary queue of multi-megabyte attachments.
            guard active?.upload == nil, !queue.contains(where: { $0.upload != nil }) else {
                throw RemoteFailure("Another attachment upload is pending.", kind: .notDispatched)
            }
            guard case .object(let fields) = body, fields.count == 2,
                  let name = fields["name"]?.string, name.utf8.count <= 1024,
                  let base64 = fields["base64"]?.string else {
                throw RemoteFailure("Invalid attachment upload.", kind: .notDispatched)
            }
            let utf8 = base64.utf8, size = utf8.count
            let byteLimit = MessageAttachmentLimits.bytes
            guard size <= (byteLimit + 2) / 3 * 4 else {
                throw RemoteFailure("The attachment exceeds \(byteLimit >> 20) MiB.", kind: .notDispatched)
            }
            let padding = utf8.suffix(2).reversed().prefix(while: { $0 == 61 }).count
            guard size.isMultiple(of: 4), size / 4 * 3 - padding <= byteLimit,
                  utf8.dropLast(padding).allSatisfy({
                      (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 43 || $0 == 47
                  }) else {
                throw RemoteFailure("Invalid attachment data or size (\(byteLimit >> 20) MiB maximum).", kind: .notDispatched)
            }
            upload = Upload(source: .base64(Data(utf8)))
            value = .object(["id": .string(id), "uploadPath": .string(path), "name": .string(name), "size": .number(Double(size))])
        } else {
            upload = nil
            value = .object(["id": .string(id), "method": .string(method), "path": .string(path), "body": body ?? .null])
        }
        return try await enqueue(id, value, observationID: observationID, upload: upload, replyLimit: Self.replyLimit(method, path))
    }

    private func enqueue(_ id: String, _ value: some Encodable, observationID: UUID? = nil, upload: Upload? = nil,
                         siteRead: Bool = false, replyLimit: Int) async throws -> Payload {
        let expected = generation
        let data: Data
        do { data = try JSONEncoder().encode(value) }
        catch { throw RemoteFailure("Could not encode the request. It was not sent.", kind: .notDispatched) }
        guard data.count <= 196_608 else { throw RemoteFailure("The request is too large.", kind: .notDispatched) }
        let cancellation = RelayRequestCancellation()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let pending = Pending(id: id, value: data, siteRead: siteRead, continuation: continuation, observationID: observationID,
                                      cancellation: cancellation, upload: upload, replyLimit: replyLimit)
                if siteRead { siteQueue.append(pending) } else { queue.append(pending) }
                startNext()
            }
        } onCancel: {
            cancellation.cancel() // synchronous, even while accept/startNext owns the actor
            Task { await self.cancelRequest(id, generation: expected) }
        }
    }
    private func cancelRequest(_ id: String, generation expected: UUID) {
        guard generation == expected else { return }
        if let index = queue.firstIndex(where: { $0.id == id }) {
            queue.remove(at: index).continuation?.resume(throwing: CancellationError())
        } else if let index = siteQueue.firstIndex(where: { $0.id == id }) {
            siteQueue.remove(at: index).continuation?.resume(throwing: CancellationError())
        } else if active?.id == id {
            // Detach the caller, but drain the accepted reply and advance HPKE.
            let continuation = active?.continuation
            active?.continuation = nil
            continuation?.resume(throwing: CancellationError())
        }
    }
    private func startNext() {
        guard active == nil, socket != nil else { return }
        while !queue.isEmpty || !siteQueue.isEmpty {
            beforeDispatch() // synchronous race-test seam; no suspension before sealing
            let candidate = queue.isEmpty ? siteQueue.removeFirst() : queue.removeFirst()
            guard candidate.cancellation.claimDispatch() else {
                candidate.continuation?.resume(throwing: CancellationError())
                continue
            }
            active = candidate
            break
        }
        guard let request = active else { return }
        sendFrame(ack: request.upload == nil ? nil : 0)
    }

    private func sendFrame(_ uploadChunk: RemoteJSON? = nil, ack: Int?) {
        guard let socket, let request = active else { return }
        let expected = generation, id = request.id
        do {
            // Commit the sender context BEFORE suspension. Never copy it across await.
            let startsRequest = uploadChunk == nil
            let packet = try uploadChunk.map { try channel!.seal($0, upload: true) } ?? channel!.seal(request.value)
            let text = try Self.text(packet)
            active!.upload?.ack = ack
            active!.upload?.sending = true
            Task { [weak self] in
                await self?.send(text, id: id, socket: socket, generation: expected, final: ack == nil, startsRequest: startsRequest)
            }
        } catch {
            // HPKE may have advanced locally, but this frame never reached the socket.
            fail(RemoteFailure("Could not encode or encrypt the request. It was not sent.", kind: .notDispatched), generation: expected)
        }
    }

    private func send(_ text: String, id: String, socket: any RelaySocket, generation expected: UUID, final: Bool, startsRequest: Bool) async {
        guard generation == expected, active?.id == id else { return }
        if startsRequest || active!.upload?.streaming == true {
            // File uploads have an idle deadline, not a whole-file deadline.
            timeout?.cancel()
            let deadline = active!.upload == nil ? requestTimeout : .seconds(120)
            timeout = Task { [weak self] in
                do { try await Task.sleep(for: deadline) } catch { return }
                await self?.expireRequest(id, generation: expected)
            }
        }
        if final {
            // From this handoff onward even a failed send can follow remote effects.
            active!.dispatched = true
            active!.upload = nil
        }
        do { try await socket.send(text) }
        catch { fail(Self.interrupted, generation: expected); return }
        guard generation == expected, active?.id == id, !final else { return }
        active!.upload?.sending = false
        advanceUpload()
    }

    private func advanceUpload() {
        guard let request = active, let upload = request.upload,
              upload.ack == nil, !upload.sending else { return }
        let data: String, end: Int, size: Int
        switch upload.source {
        case .base64(let base64):
            size = base64.count
            end = min(upload.offset + Self.uploadChunk, size)
            data = String(decoding: base64[upload.offset..<end], as: UTF8.self)
        case .file(let file):
            size = file.size
            let length = min(Self.uploadChunk / 4 * 3, size - upload.offset)
            end = upload.offset + length
            do {
                guard request.continuation != nil else { throw CancellationError() }
                data = try file.chunk(at: upload.offset, length: length).base64EncodedString()
            } catch {
                active!.continuation = nil
                request.continuation?.resume(throwing: error)
                sendFrame(.object(["abortUpload": .string(request.id)]), ack: nil)
                return
            }
        }
        active!.upload!.offset = end
        sendFrame(.object(["id": .string(request.id), "offset": .number(Double(upload.offset)), "uploadData": .string(data)]),
                  ack: end == size ? nil : end)
    }

    private struct APIRejection: Error {
        let status: Int
        let failure: RemoteFailure
    }
    private struct Reply: Decodable {
        let id: String
        let status: Int
        let body: String
        let done: Bool
    }
    /// Runs on the actor, without suspension: every encrypted frame advances the same
    /// recipient context, including notices, API rejections and abandoned requests.
    private func accept(_ packet: RemoteJSON, generation expected: UUID) throws -> Bool {
        guard generation == expected, channel != nil else { return false }
        let bytes = try channel!.openBytes(packet)
        lastAuthenticatedTraffic = .now
        if bytes.first == 0 {
            // Authentication and ordering are shared with JSON control messages.
            // Site success = 0, request UUID, final flag, raw body chunk.
            guard active?.siteRead == true, bytes.count >= 38, bytes[37] <= 1,
                  let id = String(bytes: bytes[1..<37], encoding: .ascii) else { throw Self.interrupted }
            return try append(Reply(id: id, status: 200, body: "", done: bytes[37] == 1), chunk: bytes.dropFirst(38))
        }
        let value = try JSONDecoder().decode(RemoteJSON.self, from: bytes)
        guard case .object(let fields) = value else { throw Self.interrupted }
        if let notification = fields["notification"] {
            guard optedIn, fields.count == 1 else { throw Self.interrupted }
            let change = try notification.decoded(RemoteChangeNotification.self)
            if observation?.ready == true { observation?.continuation.yield(change) }
            return true
        }
        if let ack = fields["uploadAck"] {
            guard fields.count == 2, let request = active, request.id == fields["id"]?.string,
                  let offset = request.upload?.ack, ack == .number(Double(offset)) else { throw Self.interrupted }
            active!.upload!.ack = nil
            advanceUpload()
            return true
        }
        guard Set(fields.keys) == Set(["id", "status", "body", "done"]) else { throw Self.interrupted }
        let reply = try value.decoded(Reply.self)
        guard !(active?.siteRead == true && reply.status == 200),
              let chunk = Data(base64Encoded: reply.body) else { throw Self.interrupted }
        return try append(reply, chunk: chunk)
    }

    private func append(_ reply: Reply, chunk: Data) throws -> Bool {
        // The streaming service can reject a filename or run out of disk while
        // the client is still waiting for its next chunk acknowledgement.
        guard active?.dispatched == true || (active?.upload?.streaming == true && reply.status >= 400),
              UUID(uuidString: reply.id) != nil, reply.id == active!.id,
              (100...599).contains(reply.status), active!.status == nil || active!.status == reply.status,
              chunk.count <= 48 * 1024,
              reply.done || !chunk.isEmpty, active!.bytes.count + chunk.count <= active!.replyLimit else { throw Self.interrupted }
        active!.bytes.append(chunk); active!.status = reply.status
        guard reply.done else { return true }
        let completed = active!
        // Decode API errors leniently: old 404/405 responses can have empty/non-JSON bodies.
        // Successful malformed responses are protocol failures, not capability fallback.
        let result: Result<Payload, Error>
        if completed.siteRead && reply.status == 200 {
            result = .success(.site(completed.bytes))
        } else if !completed.siteRead && (200..<300).contains(reply.status) {
            let body = try JSONDecoder().decode(RemoteJSON.self, from: completed.bytes)
            if let id = completed.observationID {
                let initial = try body.decoded(RemoteChangeNotification.self)
                optedIn = true
                startWatchdog()
                if observation?.id == id {
                    observation?.ready = true
                    observation?.continuation.yield(initial)
                }
            }
            result = .success(.json(body))
        } else {
            let body = try? JSONDecoder().decode(RemoteJSON.self, from: completed.bytes)
            // Status alone says nothing about effects (including 409 storage recovery).
            // Only an authenticated, explicitly recognized no-effect marker is definite.
            let kind: RemoteFailure.Kind = body?["delivery"].string == "rejected" ? .rejected : .uncertain
            let message = body?["error"].string ?? "Request failed (HTTP \(reply.status)). Inspect agent state before continuing."
            result = .failure(APIRejection(status: reply.status, failure: RemoteFailure(message, kind: kind, statusCode: reply.status)))
        }
        timeout?.cancel(); timeout = nil; active = nil
        completed.continuation?.resume(with: result)
        startNext()
        return true
    }
    private static func text(_ value: RemoteJSON) throws -> String {
        String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
    }
    private static func receive(_ socket: any RelaySocket) async throws -> RemoteJSON {
        let text = try await socket.receive()
        guard text.utf8.count <= 1024 * 1024 else { throw RemoteFailure("Invalid relay frame.") }
        return try JSONDecoder().decode(RemoteJSON.self, from: Data(text.utf8))
    }
}

/// Decoded-byte budget for photos and the legacy JSON attachment endpoint only.
public enum MessageAttachmentLimits {
    public static let bytes = 32 * 1024 * 1024
}

public enum MessageImageLimits {
    public static let bytes = MessageAttachmentLimits.bytes
    public static let count = 600
    public static func maxSide(for count: Int) -> Int { count >= 15 ? 4096 : 8192 }
}
