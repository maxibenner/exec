import SwiftUI

@MainActor @Observable final class RemoteAccessSettings {
    static let defaultRelay = "wss://relay.numbersoffice.com"
    let api: AgentAPI
    var relay = defaultRelay
    private(set) var enabled = false
    private(set) var status: AgentJSON = .null
    private(set) var saving = false
    private(set) var loaded = false
    var error: String?
    private var revision = 0

    // A cold launch can paint the last confirmed switch position immediately.
    // Do not store live connection state, pairing data, or tentative changes.
    struct ToggleCache {
        let preferences: UserDefaults
        let profileName: String
        private var key: String { "remoteAccess.enabled.\(profileName)" }
        var enabled: Bool? { preferences.object(forKey: key) as? Bool }

        func store(_ value: Bool) {
            if enabled != value { preferences.set(value, forKey: key) }
        }
    }

    private let toggleCache: ToggleCache?
    private let hasSavedToggle: Bool
    var knowsTogglePosition: Bool { hasSavedToggle || loaded }

    init(api: AgentAPI, toggleCache: ToggleCache? = nil) {
        self.api = api
        self.toggleCache = toggleCache
        let saved = toggleCache?.enabled
        hasSavedToggle = saved != nil
        enabled = saved ?? false
    }

    var connection: String {
        guard enabled else { return "Disconnected" }
        if saving { return "Connecting" }
        switch status["connectionStatus"].string {
        case "connected": return "Connected"
        case "connecting": return "Connecting"
        case "relayNotFound": return "Relay not found"
        default: return "Disconnected"
        }
    }
    var connectionColor: Color {
        switch connection {
        case "Connected": .green
        case "Connecting": .yellow
        default: .red
        }
    }
    func refresh() async throws {
        guard !saving else { return }
        revision += 1
        let version = revision
        let value = try await api.get("/v1/remote")
        try Task.checkCancellation()
        guard version == revision, !saving else { return }
        apply(value, preservingRelayDraft: true)
    }
    private func apply(_ value: AgentJSON, preservingRelayDraft: Bool = false) {
        let updateRelay = !preservingRelayDraft || !loaded || relay == Self.address(status)
        if status != value { status = value }
        if enabled != value["enabled"].bool { enabled = value["enabled"].bool }
        if case let .bool(confirmed) = value["enabled"] { toggleCache?.store(confirmed) }
        let address = Self.address(value)
        if updateRelay, relay != address { relay = address }
        if !loaded { loaded = true }
    }
    private static func address(_ value: AgentJSON) -> String {
        let saved = value["relay"].string ?? ""
        return saved.isEmpty ? defaultRelay : saved
    }
    func save(enabled requested: Bool? = nil) async {
        guard loaded, !saving else { return }
        let targetEnabled = requested ?? enabled
        // Turning off must work even when the unfinished address is invalid.
        let address = requested == false ? Self.address(status) : relay.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetRelay = address.isEmpty ? Self.defaultRelay : address
        guard targetEnabled != status["enabled"].bool || targetRelay != Self.address(status) else {
            relay = targetRelay
            return
        }
        saving = true
        revision += 1
        enabled = targetEnabled
        error = nil
        defer { saving = false }
        do {
            let value = try await api.request("PUT", "/v1/remote", .object([
                "relay": .string(targetRelay), "enabled": .bool(targetEnabled),
                "localDevelopment": .bool(status["localDevelopment"].bool)
            ]))
            apply(value)
        } catch {
            // No mutation retry: reconcile an uncertain acknowledgement by reading state.
            self.error = error.localizedDescription
            let current = (try? await api.get("/v1/remote")) ?? status
            apply(current)
        }
    }
}
