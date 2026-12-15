import CryptoKit
import Foundation

/// Serve the real ChatLibrary locally. No profile, service process, credentials or model calls.
actor PreviewTransport: AgentTransport {
    private var snapshots: [UUID: AgentJSON] = [:]
    private var configuration = AgentLibraryConfiguration()

    init(_ samples: Samples) {
        configuration.folders = samples.folders.map { folder in
            AgentSessionFolder(id: folder.id, name: folder.name,
                               sessions: samples.sessions.filter { $0.folder == folder.id }.map(\.id))
        }
        for (index, session) in samples.sessions.enumerated() {
            let workspace = session.workspace.isEmpty ? nil : "/Preview/\(session.workspace)"
            configuration.order.append(session.id)
            snapshots[session.id] = Self.snapshot(session, workspace: workspace, daysAgo: index)
            if let title = session.child {
                let child = Session(title: title, question: "Check the sidebar spacing.",
                                    reply: "The title wraps at two lines. The workspace and date stay on one line below it.")
                configuration.order.append(child.id)
                snapshots[child.id] = Self.snapshot(child, workspace: workspace, parent: session.id, daysAgo: index)
            }
        }
    }

    private static func snapshot(_ session: Session, workspace: String?, parent: UUID? = nil, daysAgo: Int = 0) -> AgentJSON {
        let date = Date.now.addingTimeInterval(-86400 * Double(daysAgo))
        var metadata: [String: AgentJSON] = ["title": .string(session.title), "manuallyNamed": .bool(true),
                                              "activityAt": .number(date.timeIntervalSince1970 * 1000)]
        if let parent {
            metadata["parent"] = .object(["sessionId": .string(parent.uuidString),
                "operationId": .string(UUID().uuidString), "toolCallId": .string("review")])
        }
        func message(_ role: String, _ text: String) -> AgentJSON {
            .object(["id": .string(UUID().uuidString), "role": .string(role), "text": .string(text), "status": .string("complete")])
        }
        let messages = session.question.isEmpty ? [] : [message("user", session.question), message("assistant", session.reply)]
        return .object(["id": .string(session.id.uuidString), "model": .string("deepseek/preview"),
            "workspace": workspace.map(AgentJSON.string) ?? .null,
            "configuration": .object(["settings": .object(["systemPrompt": .string(""), "autoApprove": .bool(true)]),
                "instructionsFrozen": .bool(!messages.isEmpty), "workspaceInstructions": .null]),
            "metadata": .object(metadata), "messages": .array(messages), "pendingInput": .array([]),
            "operation": .null, "approval": .null, "activeToolCallID": .null, "storageError": .null])
    }

    func request(_ method: String, _ path: String, body: Data?) async throws -> Data {
        let route = String(path.prefix { $0 != "?" })
        let input = try body.map { try JSONDecoder().decode(AgentJSON.self, from: $0) } ?? .null
        let result: AgentJSON
        switch (method, route) {
        case ("GET", "/v1/providers"):
            result = .array([.object(["id": .string("deepseek"), "name": .string("Preview"), "connected": .bool(true), "manageable": .bool(false)])])
        case ("GET", "/v1/library"):
            return try JSONEncoder().encode(configuration)
        case ("PATCH", "/v1/library"):
            let invalid = AgentHTTPError(status: 400, message: "Invalid preview library organization")
            guard case .object(let patch) = input else { throw invalid }
            var next = configuration
            do {
                if let order = patch["order"] { next.order = try order.decoded([UUID].self) }
                if let folders = patch["folders"] {
                    next.folders = try folders.decoded([AgentSessionFolder].self)
                    for folder in next.folders {
                        for id in folder.sessions {
                            guard snapshots[id]?["metadata"]["parent"] == .null else { throw invalid }
                        }
                    }
                }
                let data = try JSONEncoder().encode(next)
                guard data.count <= 1024 * 1024 else { throw invalid }
                configuration = next
                return data
            } catch { throw invalid }
        case ("GET", "/v1/conversations"):
            let unlisted = Set(snapshots.keys).subtracting(configuration.order).sorted { $0.uuidString < $1.uuidString }
            result = .array((configuration.order + unlisted).compactMap { snapshots[$0] })
        case ("POST", "/v1/conversations"):
            let new = Session(title: "New Session")
            result = Self.snapshot(new, workspace: input["workspace"].string)
            snapshots[new.id] = result
            configuration.order.insert(new.id, at: 0)
        default:
            let parts = route.split(separator: "/")
            let offline = ExecError("This preview only supports organizing sample sessions.")
            guard parts.count >= 3, route.hasPrefix("/v1/conversations/"), let id = UUID(uuidString: String(parts[2])),
                  let value = snapshots[id] else { throw offline }
            switch (method, parts.last) {
            case ("GET", "sync"):
                let messages = value["messages"].array
                let prefix = try JSONEncoder().encode(Array(messages.dropLast()))
                let proof = SHA256.hash(data: prefix).map { String(format: "%02x", $0) }.joined()
                result = .object(["snapshot": value, "offset": .number(0), "total": .number(Double(messages.count)),
                                  "reset": .bool(true), "prefix": messages.isEmpty ? .null : .string(proof)])
            case ("GET", _) where parts.count == 3: result = value
            case ("PUT", "title"):
                guard case .object(var snapshot) = value, case .object(var metadata) = value["metadata"] else { throw offline }
                metadata["title"] = input["title"]
                snapshot["metadata"] = .object(metadata)
                result = .object(snapshot)
                snapshots[id] = result
            case ("DELETE", _) where parts.count == 3:
                snapshots = snapshots.filter { key, item in
                    key != id && item["metadata"]["parent"]["sessionId"].string != id.uuidString
                }
                configuration.order = configuration.order.filter { snapshots[$0] != nil }
                configuration.removeFolderMember(id)
                result = .object([:])
            default: throw offline
            }
        }
        return try JSONEncoder().encode(result)
    }

    nonisolated func events(_ method: String, _ path: String, body: Data?) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { $0.finish(throwing: AgentHTTPError(status: 404, message: "Offline preview")) }
    }
}
