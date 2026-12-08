import Foundation
@preconcurrency import WebRTC

struct DirectFrames {
    static let chunk = 16_384
    static let limit = 1 << 20
    private var partial = Data()

    static func encode(_ text: String, emit: (Data) throws -> Void) throws {
        guard text.utf8.count <= limit else { throw RemoteFailure("Direct frame too large.") }
        var rest = Data(text.utf8)[...]
        repeat {
            let payload = rest.prefix(chunk)
            rest = rest.dropFirst(payload.count)
            var packet = Data([rest.isEmpty ? 1 : 0])
            packet.append(payload)
            try emit(packet)
        } while !rest.isEmpty
    }

    mutating func append(_ packet: Data) throws -> String? {
        guard let flag = packet.first, flag <= 1, packet.count <= Self.chunk + 1,
              flag == 1 || packet.count > 1, partial.count + packet.count - 1 <= Self.limit else {
            throw RemoteFailure("Invalid direct frame.")
        }
        partial.append(packet.dropFirst())
        guard flag == 1 else { return nil }
        defer { partial = Data() }
        guard let text = String(data: partial, encoding: .utf8) else { throw RemoteFailure("Invalid direct text.") }
        return text
    }
}

// State and native calls are serialized on queue. Delegate methods only enqueue work:
// never wait for the queue on a libwebrtc signaling thread.
final class DirectPeer: NSObject, RelaySocket, @unchecked Sendable {
    private static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        return RTCPeerConnectionFactory()
    }()
    private let queue = DispatchQueue(label: "ExecRemote.DirectPeer")
    private var connection: RTCPeerConnection?
    private var channel: RTCDataChannel?
    private var failure: (any Error)?
    private var offering: CheckedContinuation<String, Error>?
    private var opening: CheckedContinuation<Void, Error>?
    private var reader: CheckedContinuation<String, Error>?
    private var localSet = false, remoteSet = false
    private var frames = DirectFrames()
    private var inbox: [String] = []
    private var inboxBytes = 0

    static func offer() async throws -> (DirectPeer, String) {
        let peer = DirectPeer()
        let deadline = DispatchTime.now() + .seconds(3)
        let sdp: String = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiter in
                peer.queue.async { peer.beginOffer(waiter, deadline: deadline) }
            }
        } onCancel: { peer.close() }
        return (peer, sdp)
    }

    private func beginOffer(_ waiter: CheckedContinuation<String, Error>, deadline: DispatchTime) {
        if let failure { waiter.resume(throwing: failure); return }
        offering = waiter
        queue.asyncAfter(deadline: deadline) { [weak self] in
            if self?.offering != nil { self?.stop(RemoteFailure("Direct offer timed out.")) }
        }
        let config = RTCConfiguration()
        config.iceServers = []
        config.sdpSemantics = .unifiedPlan
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let dc = RTCDataChannelConfiguration()
        dc.isOrdered = true // Default retransmit and lifetime limits are unset (reliable).
        connection = Self.factory.peerConnection(with: config, constraints: constraints, delegate: self)
        guard let connection, let channel = connection.dataChannel(forLabel: "exec-v1", configuration: dc) else {
            stop(RemoteFailure("Cannot create direct channel.")); return
        }
        self.channel = channel
        channel.delegate = self
        connection.offer(for: constraints) { [weak self] sdp, error in
            guard let self else { return }
            queue.async { [self] in
                guard offering != nil else { return }
                guard let sdp, error == nil else { stop(error ?? RemoteFailure("Cannot create direct offer.")); return }
                connection.setLocalDescription(sdp) { [weak self] error in
                    guard let self else { return }
                    queue.async { [self] in
                        if let error { stop(error); return }
                        localSet = true
                        finishOfferIfReady()
                    }
                }
            }
        }
    }

    private func finishOfferIfReady() {
        guard let waiter = offering, localSet, connection?.iceGatheringState == .complete,
              let sdp = connection?.localDescription?.sdp else { return }
        offering = nil
        waiter.resume(returning: sdp)
    }

    func accept(answer: String) async throws {
        let deadline = DispatchTime.now() + .seconds(5)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, Error>) in
                queue.async { [self] in
                    if let failure { waiter.resume(throwing: failure); return }
                    guard let connection, opening == nil, !remoteSet else {
                        waiter.resume(throwing: RemoteFailure("Unexpected direct answer.")); return
                    }
                    opening = waiter
                    guard answer.utf8.count <= 64 * 1024 else { stop(RemoteFailure("Direct answer too large.")); return }
                    queue.asyncAfter(deadline: deadline) { [weak self] in
                        if self?.opening != nil { self?.stop(RemoteFailure("Direct channel open timed out.")) }
                    }
                    connection.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: answer)) { [weak self] error in
                        guard let self else { return }
                        queue.async { [self] in
                            if let error { stop(error); return }
                            remoteSet = true
                            checkChannel()
                        }
                    }
                }
            }
        } onCancel: { self.close() }
    }

    private func checkChannel() {
        switch channel?.readyState {
        case .closing, .closed: stop(RemoteFailure("Direct channel closed."))
        case .open where remoteSet: opening?.resume(); opening = nil
        default: break
        }
    }

    func send(_ text: String) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                do {
                    if let failure { throw failure }
                    guard remoteSet, let channel, channel.readyState == .open else { throw RemoteFailure("Direct channel not open.") }
                    try DirectFrames.encode(text) { packet in
                        guard channel.bufferedAmount < 4 * DirectFrames.limit,
                              channel.sendData(RTCDataBuffer(data: packet, isBinary: true)) else {
                            let error = RemoteFailure("Direct send failed.")
                            stop(error) // Never append a later message to a partially sent frame.
                            throw error
                        }
                    }
                    waiter.resume()
                } catch { waiter.resume(throwing: error) }
            }
        }
    }

    func receive() async throws -> String {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiter in
                queue.async { [self] in
                    if let failure { waiter.resume(throwing: failure) }
                    else if !inbox.isEmpty {
                        let text = inbox.removeFirst()
                        inboxBytes -= text.utf8.count
                        waiter.resume(returning: text)
                    } else if reader != nil { waiter.resume(throwing: RemoteFailure("Concurrent direct receive.")) }
                    else { reader = waiter }
                }
            }
        } onCancel: { self.close() }
    }

    func close() { queue.async { self.stop(RemoteFailure("Direct connection closed.")) } }

    private func stop(_ error: any Error) {
        guard failure == nil else { return }
        failure = error
        offering?.resume(throwing: error); offering = nil
        opening?.resume(throwing: error); opening = nil
        reader?.resume(throwing: error); reader = nil
        frames = DirectFrames(); inbox.removeAll(); inboxBytes = 0
        channel?.delegate = nil; connection?.delegate = nil
        connection?.close(); channel = nil; connection = nil
    }
}

extension DirectPeer: RTCDataChannelDelegate, RTCPeerConnectionDelegate {
    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) { queue.async { self.checkChannel() } }
    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        queue.async { [self] in
            guard failure == nil else { return }
            do {
                guard buffer.isBinary else { throw RemoteFailure("Expected binary direct frame.") }
                guard let text = try frames.append(buffer.data) else { return }
                if let reader { self.reader = nil; reader.resume(returning: text) }
                else {
                    guard inbox.count < 64, inboxBytes + text.utf8.count <= 4 * DirectFrames.limit else {
                        throw RemoteFailure("Direct receive queue full.")
                    }
                    inbox.append(text); inboxBytes += text.utf8.count
                }
            } catch { stop(error) }
        }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {
        if newState == .complete { queue.async { self.finishOfferIfReady() } }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        if newState == .failed || newState == .closed { close() }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
        if newState == .failed || newState == .closed { close() }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) { close() }
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
}
