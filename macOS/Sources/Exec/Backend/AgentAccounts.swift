import AppKit
import Observation

/// Account operations are service requests, never provider HTTP/authentication in Swift.
@MainActor @Observable final class AgentAccounts: ChatProvider {
    let api: AgentAPI
    private(set) var connections: [ProviderConnection] = []
    private var usableProviders: Set<String> = []
    private enum BrowserPhase { case idle, waiting, cancelling }
    private var browserPhase: BrowserPhase = .idle
    var hasBrowserAttempt: Bool { browserPhase != .idle }
    private let openBrowser: @MainActor (URL) -> Bool
    init(api: AgentAPI, openBrowser: @escaping @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
        self.api = api
        self.openBrowser = openBrowser
    }
    var account: String? { connections.first { $0.account != nil }?.account }
    func providerID(for model: String) -> String? { model.split(separator: "/", maxSplits: 1).first.map(String.init) }
    func isModelAvailable(_ model: String) -> Bool { providerID(for: model).map(usableProviders.contains) == true }
    func refreshConnections() async throws {
        try installConnections(await api.get("/v1/providers"))
    }
    private func installConnections(_ response: AgentJSON) throws {
        guard case .array(let statuses) = response else { throw ExecError("The backend returned an invalid provider list.") }
        let decoded = try statuses.map { value -> ProviderConnection in
            guard let id = value["id"].string, let name = value["name"].string else {
                throw ExecError("The backend returned an invalid provider connection.")
            }
            let blocked = value["blocked"].bool
            let manageable = value["manageable"] == .null || value["manageable"].bool
            let connected = value["connected"].bool && !blocked
            var connection = ProviderConnection(id: id, name: name, account: connected ? (value["email"].string ?? "") : nil,
                                                manageable: manageable, needsReconnect: blocked && manageable)
            if connection.kind == .deepseek {
                connection.authentication = .apiKey
                connection.balanceIdentity = connected ? id : nil
            } else if connection.kind == .openai {
                connection.supportsImageGeneration = true
            }
            return connection
        }
        usableProviders = Set(decoded.filter { $0.account != nil }.map(\.id))
        connections = decoded
    }
    func models() async throws -> [ChatModel] {
        try await api.get("/v1/models").array.map { value in
            guard let id = value["id"].string, let name = value["name"].string else { throw ExecError("The backend returned an invalid model.") }
            let acceptsAudio: Bool? = if case .bool(let flag) = value["acceptsAudio"] { flag } else { nil }
            return ChatModel(id: id, name: name, contextWindow: value["contextWindow"].number.map(Int.init),
                efforts: try value["efforts"].array.map { try $0.decoded(ChatEffort.self) },
                defaultEffort: value["defaultEffort"].string, acceptsImages: value["acceptsImages"] == .null ? nil : value["acceptsImages"].bool,
                acceptsAudio: acceptsAudio)
        }
    }
    func connect(id: String, credential: String?, displayName: String?) async throws {
        guard let connection = connections.first(where: { $0.id == id }), let kind = connection.kind else {
            throw ExecError("Unknown provider.")
        }
        guard browserPhase == .idle else { throw ExecError("A browser sign-in is already in progress.") }
        var fields: [String: AgentJSON] = [:]
        if let displayName { fields["display_name"] = .string(displayName) }
        if kind == .deepseek {
            fields["apiKey"] = .string(credential ?? "")
            _ = try await api.request("PUT", "/v1/providers/\(id)", .object(fields))
        } else {
            try await browserSignIn(id: id, fields: fields)
        }
        try await refreshConnections()
    }
    func rename(id: String, displayName: String) async throws {
        try installConnections(await api.request("PATCH", "/v1/providers/\(id)", .object(["display_name": .string(displayName)])))
    }
    func disconnect(id: String, stopRunning: Bool = false) async throws {
        do { _ = try await api.request("DELETE", "/v1/providers/\(id)", .object(["stopRunning": .bool(stopRunning)])) }
        catch { try? await refreshConnections(); throw error }
        try await refreshConnections()
    }
    func requestConnectionCancellation() {
        if browserPhase == .waiting { browserPhase = .cancelling }
    }

    private func browserSignIn(id: String, fields: [String: AgentJSON]) async throws {
        browserPhase = .waiting
        defer { browserPhase = .idle }
        let response = try await api.request("POST", "/v1/providers/\(id)/connect", .object(fields))
        guard let attempt = response["attempt"]["id"].string ?? response["attempt"].string else {
            throw ExecError("The backend returned an invalid sign-in challenge.")
        }
        func cancelAttempt() async throws {
            _ = try await api.request("POST", "/v1/connection-attempt/cancel", .object(["operationID": .string(attempt)]))
        }
        var cancellationSent = false
        do {
            if browserPhase == .waiting {
                guard let address = response["authorizationUrl"].string, let url = URL(string: address), url.scheme == "https" else {
                    throw ExecError("The backend returned an invalid sign-in challenge.")
                }
                guard openBrowser(url) else { throw ExecError("Could not open the sign-in page in your browser.") }
            }
            while true {
                try Task.checkCancellation()
                var cancellationError: Error?
                if browserPhase == .cancelling && !cancellationSent {
                    cancellationSent = true
                    do { try await cancelAttempt() } catch { cancellationError = error }
                }
                // A 202 only requests cancellation. A terminal result for this exact ID
                // releases the credential edit; a different ID is never ours to cancel.
                let state = try await api.get("/v1/connection-attempt")
                guard state["id"].string == attempt else { throw ExecError("The sign-in attempt changed. Connect the provider again.") }
                switch state["state"].string {
                case "completed": return
                case "failed", "interrupted": throw BrowserSignInEnded(message: state["error"].string ?? "Sign-in was interrupted.")
                case "running":
                    if let cancellationError { throw cancellationError }
                    try await Task.sleep(for: .milliseconds(200))
                default: throw ExecError("The backend returned an invalid sign-in state.")
                }
            }
        } catch let terminal as BrowserSignInEnded { throw terminal }
        catch {
            browserPhase = .cancelling
            if !cancellationSent { try? await cancelAttempt() }
            throw error
        }
    }
}
