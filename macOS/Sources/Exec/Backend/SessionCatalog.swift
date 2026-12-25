import Foundation

/// The Rust service owns catalog/default persistence. Only window selection is local.
@MainActor final class SessionCatalog {
    let api: AgentAPI
    let preferences: UserDefaults
    private(set) var configuration = AgentLibraryConfiguration()
    private var write: Task<Void, Error>?
    private var writeFailure: Error?
    private var generation = 0
    init(api: AgentAPI, preferences: UserDefaults) { self.api = api; self.preferences = preferences }
    @discardableResult func restore() async throws -> Bool {
        // Refresh never waits on a caller's held write. A stale read must neither
        // replace an acknowledgement nor unlock an uncertain write.
        guard write == nil else { return false }
        let generation = self.generation
        // The backend rejects GET as Busy until its pending write settles. Only a
        // successful, still-current read can clear an uncertain mutation.
        let value = try await api.get("/v1/library").decoded(AgentLibraryConfiguration.self)
        try Task.checkCancellation()
        guard generation == self.generation else { return false }
        configuration = value
        writeFailure = nil
        return true
    }
    func list() async throws -> [SessionSummary] {
        // A malformed response is not a confirmed empty catalog (and must not purge caches).
        guard case let .array(entries) = try await api.get("/v1/conversations") else {
            throw ExecError("The backend returned an invalid session catalog.")
        }
        let summaries = try entries.map(SessionSummary.init)
        let order = configuration.order
        return summaries.sorted {
            let a = order.firstIndex(of: $0.id) ?? Int.max, b = order.firstIndex(of: $1.id) ?? Int.max
            return a == b ? $0.id.uuidString < $1.id.uuidString : a < b
        }
    }
    var selected: UUID? { preferences.string(forKey: "agentSelectedSession").flatMap(UUID.init(uuidString:)) }
    func select(_ id: UUID?) { preferences.set(id?.uuidString, forKey: "agentSelectedSession") }
    private func serializeWrite(_ operation: @escaping @MainActor () async throws -> Void) async throws {
        generation += 1
        let revision = generation
        let previous = write
        let next = Task { @MainActor in
            defer { if generation == revision { write = nil } }
            _ = try? await previous?.value
            try await operation()
        }
        write = next
        try await next.value
    }
    func update(_ change: @escaping @MainActor (inout AgentLibraryConfiguration) -> Void) async throws {
        try await serializeWrite { [self] in
            // Only an ambiguous write blocks later changes until an authoritative restore.
            if let writeFailure { throw writeFailure }
            var value = configuration
            change(&value)
            let before = try JSONDecoder().decode(AgentJSON.self, from: JSONEncoder().encode(configuration))
            let after = try JSONDecoder().decode(AgentJSON.self, from: JSONEncoder().encode(value))
            var patch: [String: AgentJSON] = [:]
            for field in ["automaticTitles", "defaultModel", "defaultDisabledTools", "defaultAskTools", "order", "folders"] where before[field] != after[field] { patch[field] = after[field] }
            var settings: [String: AgentJSON] = [:]
            for field in ["systemPrompt", "autoApprove", "effort", "searchModel"] where before["settings"][field] != after["settings"][field] { settings[field] = after["settings"][field] }
            if !settings.isEmpty { patch["settings"] = .object(settings) }
            if patch.isEmpty { return }
            do { configuration = try await api.request("PATCH", "/v1/library", .object(patch)).decoded(AgentLibraryConfiguration.self) }
            catch {
                // This endpoint validates before writing and reports rejection as HTTP 400.
                // Transport, storage and malformed acknowledgement failures may have committed.
                if (error as? AgentHTTPError)?.status != 400 { writeFailure = error }
                throw error
            }
        }
    }
    func rename(id: UUID, title: String) async throws {
        _ = try await api.request("PUT", AgentAPI.path(id, "/title"), .object(["title": .string(title)]))
    }
    func discardTemporary(id: UUID) async throws {
        _ = try await api.request("DELETE", AgentAPI.path(id, "/temporary"))
    }
    func delete(id: UUID) async throws {
        _ = try await api.request("DELETE", AgentAPI.path(id))
        // DELETE prunes membership on the service, but the subsequent list refresh
        // doesn't fetch the library. Invalidate older reads and prune after any pending ACK.
        try await serializeWrite { [self] in configuration.removeFolderMember(id) }
    }
}
