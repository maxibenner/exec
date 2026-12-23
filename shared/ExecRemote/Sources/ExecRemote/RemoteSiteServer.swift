import Foundation
import Network

/// One ephemeral IPv4 loopback origin per local web view. The reader is already
/// bound to the conversation and publication; HTTP never sees those identifiers.
@MainActor public final class RemoteSiteServer {
    public typealias Reader = @Sendable (_ path: String?, _ offset: UInt64, _ length: UInt32) async throws -> Data
    private let read: Reader
    private var listener: NWListener?
    private var opening: CheckedContinuation<UInt16, Error>?
    private var waiting: [NWConnection] = []
    private var active: [ObjectIdentifier: (NWConnection, Task<Void, Never>)] = [:]

    public init(read: @escaping Reader) { self.read = read }

    public func start() async throws -> URL {
        let entry = try await SiteHTTP.chunk(nil, offset: 0, length: 0, read: read)
        try Task.checkCancellation()
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                guard let self, self.listener != nil else { connection.cancel(); return }
                self.waiting.append(connection)
                self.startWaiting()
            }
        }
        listener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                switch state {
                case .ready:
                    guard let port = self.listener?.port else { return }
                    self.opening?.resume(returning: port.rawValue)
                    self.opening = nil
                case .failed(let error), .waiting(let error):
                    self.opening?.resume(throwing: error)
                    self.opening = nil
                    self.stop()
                default: break
                }
            }
        }
        let port = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                opening = continuation
                listener.start(queue: .main)
            }
        } onCancel: { Task { @MainActor in self.stop() } }
        guard !Task.isCancelled, self.listener != nil,
              let url = URL(string: "http://127.0.0.1:\(port)\(entry.metadata.path)", encodingInvalidCharacters: false) else {
            stop()
            throw URLError(.badURL)
        }
        return url
    }

    public func stop() {
        listener?.cancel()
        listener = nil
        opening?.resume(throwing: CancellationError())
        opening = nil
        for connection in waiting { connection.cancel() }
        waiting.removeAll()
        for (connection, task) in active.values {
            task.cancel()
            connection.cancel()
        }
        active.removeAll()
    }

    private func startWaiting() {
        guard let port = listener?.port else { return }
        while active.count < 6, !waiting.isEmpty {
            let connection = waiting.removeFirst(), id = ObjectIdentifier(connection)
            connection.start(queue: .global(qos: .userInitiated))
            let task = Task { [weak self, read] in
                await SiteHTTP.serve(connection, port: port.rawValue, read: read)
                self?.active.removeValue(forKey: id)
                self?.startWaiting()
            }
            active[id] = (connection, task)
        }
    }
}
