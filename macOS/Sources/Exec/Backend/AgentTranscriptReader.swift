import Foundation

/// Decode each bounded wire page directly into its native types. Historical
/// messages never pass through RemoteJSON/JSONEncoder/JSONDecoder again.
struct AgentSyncPage: Decodable, Sendable {
    let snapshot: AgentSnapshot
    let offset: Int
    let total: Int
    let reset: Bool
    let prefix: String?

    func validate() throws {
        let validProof = prefix.map { proof in
            proof.utf8.count == 64 && proof.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
        }
        guard offset >= 0, total >= offset, snapshot.messages.count <= total - offset,
              total == 0 ? prefix == nil : (validProof == true && !snapshot.messages.isEmpty) else {
            throw ExecError("Invalid conversation page.")
        }
    }
}

struct AgentTranscriptState: Sendable {
    // A local identity for one immutable, merged value, NOT a wire cursor. A
    // consumer must have actually projected this predecessor. Keep no history chain.
    final class Version: Sendable { fileprivate init() {} }
    let version = Version()
    private let tailPredecessor: Version?
    let snapshot: AgentSnapshot
    let offset: Int
    let total: Int
    let prefix: String?

    func replacesStreamingText(of projected: Version?) -> Bool {
        guard let projected else { return false }
        return tailPredecessor === projected
    }

    static func initial(_ page: AgentSyncPage) throws -> Self {
        try page.validate()
        guard page.reset, page.offset + page.snapshot.messages.count == page.total else {
            throw ExecError("Invalid conversation page.")
        }
        return Self(tailPredecessor: nil, snapshot: page.snapshot, offset: page.offset, total: page.total, prefix: page.prefix)
    }

    func refreshed(_ page: AgentSyncPage) throws -> (Self, changed: Bool) {
        try page.validate()
        guard page.snapshot.id == snapshot.id else { throw ExecError("The backend returned a different conversation.") }
        if page.reset { return (try Self.initial(page), true) }
        guard let last = snapshot.messages.last, let overlap = page.snapshot.messages.first, overlap.id == last.id,
              page.offset == offset + snapshot.messages.count - 1,
              page.offset + page.snapshot.messages.count == page.total else {
            throw ExecError("Conversation updates are out of order. Refresh the conversation.")
        }
        // A single overlapping row excludes exactly the same prefix on both sides.
        // A different proof requires a reset, not a reconstruction from stale history.
        let oneRow = page.snapshot.messages.count == 1
        guard !oneRow || page.prefix == prefix else { throw ExecError("Conversation history changed without a reset.") }
        var header = snapshot; header.messages = []
        var incoming = page.snapshot; incoming.messages = []
        let sameHeader = header.matchesSyncValue(incoming)
        if oneRow, sameHeader, overlap == last { return (self, false) }

        let onlyStreamingText = oneRow && offset == 0 && sameHeader && header.operation?.state == "running" &&
            header.operation?.error == nil && header.storageError == nil && header.pendingInput.isEmpty &&
            header.approval == nil && header.activeToolCallID == nil && header.activeToolName == nil &&
            last.isPlainStreamingText && overlap.isPlainStreamingText && last.calls == overlap.calls
        incoming.messages = snapshot.messages
        incoming.messages.replaceSubrange((incoming.messages.count - 1)..., with: page.snapshot.messages)
        return (Self(tailPredecessor: onlyStreamingText ? version : nil, snapshot: incoming,
                     offset: offset, total: page.total, prefix: page.prefix), true)
    }

    func prepending(_ page: AgentSyncPage) throws -> Self {
        try page.validate()
        guard !page.reset, page.snapshot.id == snapshot.id,
              page.offset + page.snapshot.messages.count == offset, page.total >= total,
              !page.snapshot.messages.isEmpty else {
            throw ExecError("Conversation history changed. Refresh the conversation.")
        }
        var combined = snapshot
        combined.messages = page.snapshot.messages + snapshot.messages
        // Older reads may observe a later tail. Keep the ORIGINAL tail proof and
        // total, so the next refresh detects that change instead of blessing it.
        return Self(tailPredecessor: nil, snapshot: combined, offset: page.offset, total: total, prefix: prefix)
    }

    func refreshPath(_ base: String) -> String {
        guard let last = snapshot.messages.last, let prefix else { return base }
        return "\(base)?after=\(last.id.uuidString.lowercased())&prefix=\(prefix)"
    }
    func earlierPath(_ base: String) -> String? {
        guard offset > 0, let first = snapshot.messages.first else { return nil }
        return "\(base)?before=\(first.id.uuidString.lowercased())"
    }
}

/// One consumer; hidden resident sessions keep their lease and stay current.
actor AgentTranscriptReader {
    private let transport: any AgentTransport
    private let changes: AgentChangeBroker
    private let id: UUID
    private let path: String
    private var state: AgentTranscriptState?
    private var readGeneration: UInt64 = 0
    private var subscription: AgentChangeSubscription?
    private var legacyPolling = false
    private let sleep: @Sendable (Duration) async throws -> Void

    init(transport: any AgentTransport, id: UUID, path: String, changes: AgentChangeBroker? = nil,
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.transport = transport; self.id = id; self.path = path
        self.changes = changes ?? AgentChangeBroker(transport: transport)
        self.sleep = sleep
    }

    /// Initial subscription is established before the authoritative read. Changes
    /// received during ANY page read remain buffered for the next catchup.
    private func subscribe() async throws -> Bool {
        try Task.checkCancellation()
        guard subscription == nil else { return false }
        let subscription = await changes.subscribe(.conversation(id))
        self.subscription = subscription
        try await notification()
        return true
    }
    private func notification() async throws {
        guard let subscription else { throw CancellationError() }
        let signal = await Self.receive(subscription.stream)
        try Task.checkCancellation()
        guard let signal else { throw CancellationError() }
        if case .unsupported = signal { legacyPolling = true }
    }
    // AsyncStream's buffer belongs to the stream, not the iterator. Keep each
    // sequential receive local to the nonisolated executor (also works on macOS
    // 14, without the macOS 15-only next(isolation:) overload).
    private nonisolated static func receive(_ stream: AsyncStream<AgentChangeSubscription.Signal>) async -> AgentChangeSubscription.Signal? {
        var iterator = stream.makeAsyncIterator()
        return await iterator.next()
    }
    func close() {
        readGeneration &+= 1
        subscription?.close(); subscription = nil
    }

    func read() async throws -> AgentSnapshot { try await readState().snapshot }

    func readState() async throws -> AgentTranscriptState {
        do {
            _ = try await subscribe()
            return try await fetchState().state
        } catch {
            if Task.isCancelled { close() }
            throw error
        }
    }

    func next() async throws -> AgentSnapshot { try await nextState().snapshot }

    func nextState() async throws -> AgentTranscriptState {
        do {
            var catchUp = try await subscribe() || state == nil
            while true {
                if !catchUp {
                    if legacyPolling {
                        try await sleep(state?.snapshot.operation?.active == true ? .milliseconds(200) : .seconds(2))
                    } else { try await notification() }
                }
                let result = try await fetchState()
                if result.changed { return result.state }
                catchUp = false
            }
        } catch {
            if Task.isCancelled { close() }
            throw error
        }
    }

    private func fetchState() async throws -> (state: AgentTranscriptState, changed: Bool) {
        // Bind a response to the actual request across awaits, including backfill.
        // A newer read can be unchanged and therefore retain the SAME state.version.
        readGeneration &+= 1
        let generation = readGeneration, base = state
        let page = try await fetch(base?.refreshPath(path) ?? path)
        guard page.snapshot.id == id else { throw ExecError("The backend returned a different conversation.") }
        var (next, changed) = try base.map { try $0.refreshed(page) } ?? (AgentTranscriptState.initial(page), true)
        while let earlier = next.earlierPath(path) { next = try next.prepending(await fetch(earlier)) }
        // A reset may contain an edit even to canonically equivalent Unicode in
        // retained history. Honor the wire proof; never infer one from native rows.
        if page.reset { changed = next.prefix != base?.prefix || !next.snapshot.matchesSyncValue(base?.snapshot) }
        try Task.checkCancellation()
        guard generation == readGeneration else { throw ExecError("Conversation reads completed out of order.") }
        state = next
        return (next, changed)
    }
    private func fetch(_ path: String) async throws -> AgentSyncPage {
        let data = try await transport.request("GET", path, body: nil)
        try Task.checkCancellation()
        return try JSONDecoder().decode(AgentSyncPage.self, from: data)
    }
}
