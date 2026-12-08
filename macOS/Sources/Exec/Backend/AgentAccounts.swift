import AppKit
import Observation

/// Account operations are service requests, never provider HTTP/authentication in Swift.
@MainActor @Observable final class AgentAccounts: ChatProvider {
    let api: AgentAPI
    private(set) var connections: [ProviderConnection] = []
    private var usableProviders: Set<String> = []
    private var attemptID: String?
    private var cancellationRequested = false
    private var cancellationSent = false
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
                connection.webSearch = .service("DeepSeek")
                connection.balanceIdentity = connected ? id : nil
            } else if connection.kind == .openai {
                connection.webSearch = .model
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
            return ChatModel(id: id, name: name, contextWindow: value["contextWindow"].number.map(Int.init),
                efforts: try value["efforts"].array.map { try $0.decoded(ChatEffort.self) },
                defaultEffort: value["defaultEffort"].string, acceptsImages: value["acceptsImages"] == .null ? nil : value["acceptsImages"].bool)
        }
    }
    func connect(id: String, credential: String?, displayName: String?) async throws {
        guard let connection = connections.first(where: { $0.id == id }), let kind = connection.kind else {
            throw ExecError("Unknown provider.")
        }
        cancellationRequested = false
        cancellationSent = false
        var fields: [String: AgentJSON] = [:]
        if let displayName { fields["display_name"] = .string(displayName) }
        if kind == .deepseek {
            fields["apiKey"] = .string(credential ?? "")
            _ = try await api.request("PUT", "/v1/providers/\(id)", .object(fields))
        } else {
            let response = try await api.request("POST", "/v1/providers/\(id)/connect", .object(fields))
            guard let attempt = response["attempt"]["id"].string ?? response["attempt"].string,
                  let address = response["authorizationUrl"].string, let url = URL(string: address), url.scheme == "https" else {
                throw ExecError("The backend returned an invalid sign-in challenge.")
            }
            attemptID = attempt
            defer { attemptID = nil }
            if cancellationRequested {
                await cancelConnection()
                throw ExecError("Sign-in was interrupted.")
            }
            guard openBrowser(url) else {
                await cancelConnection()
                throw ExecError("Could not open the sign-in page in your browser.")
            }
            while true {
                try Task.checkCancellation()
                let state = try await api.get("/v1/connection-attempt")
                guard state["id"].string == attempt else { throw ExecError("The sign-in attempt changed. Connect the provider again.") }
                switch state["state"].string {
                case "completed": break
                case "failed", "interrupted": throw ExecError(state["error"].string ?? "Sign-in was interrupted.")
                default: try await Task.sleep(for: .milliseconds(200)); continue
                }
                break
            }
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
    func cancelConnection() async {
        cancellationRequested = true
        guard let attemptID, !cancellationSent else { return }
        cancellationSent = true
        _ = try? await api.request("POST", "/v1/connection-attempt/cancel", .object(["operationID": .string(attemptID)]))
    }
}
