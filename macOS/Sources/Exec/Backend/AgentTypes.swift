import ExecTranscript
import CryptoKit
import Foundation

#if canImport(ExecRemote)
import ExecRemote
#endif

typealias AgentJSON = RemoteJSON

struct AgentSettings: Codable, Sendable, Equatable {
    var systemPrompt = ""
    var autoApprove = true
    var effort: String?
    var searchModel: String?
}
struct AgentLibraryConfiguration: Codable, Sendable {
    var automaticTitles = true
    var defaultModel: String?
    var defaultDisabledTools: [String] = ["shell"]
    var settings = AgentSettings()
    var order: [UUID] = []
    private enum CodingKeys: String, CodingKey { case automaticTitles, defaultModel, defaultDisabledTools, settings, order }
    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(automaticTitles, forKey: .automaticTitles)
        try values.encode(defaultModel, forKey: .defaultModel)
        try values.encode(defaultDisabledTools, forKey: .defaultDisabledTools)
        try values.encode(settings, forKey: .settings)
        try values.encode(order.map { $0.uuidString.lowercased() }, forKey: .order)
    }
}
extension AgentLibraryConfiguration {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        automaticTitles = try values.decode(Bool.self, forKey: .automaticTitles)
        defaultModel = try values.decodeIfPresent(String.self, forKey: .defaultModel)
        defaultDisabledTools = RemoteSessionCreation.migratedDisabledTools(
            try values.decodeIfPresent([String].self, forKey: .defaultDisabledTools) ?? ["shell"])
        settings = try values.decode(AgentSettings.self, forKey: .settings)
        order = try values.decode([UUID].self, forKey: .order)
    }
}
struct AgentImage: Codable, Sendable, Equatable {
    let id: UUID
    let name: String
    let mediaType: String
    let width: Int
    let height: Int
    let byteCount: Int
    let sha256: String
    private enum CodingKeys: String, CodingKey { case id, name, mediaType, width, height, byteCount, sha256 }
    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id.uuidString.lowercased(), forKey: .id)
        try values.encode(name, forKey: .name)
        try values.encode(mediaType, forKey: .mediaType)
        try values.encode(width, forKey: .width)
        try values.encode(height, forKey: .height)
        try values.encode(byteCount, forKey: .byteCount)
        try values.encode(sha256, forKey: .sha256)
    }
}
struct AgentFile: Codable, Sendable, Equatable {
    let id: UUID
    let name: String
    let path: String
    let byteCount: Int
    let sha256: String
}
struct AgentCall: Decodable, Sendable, Equatable {
    let id: String
    let name: String
    let arguments: AgentJSON
    func presentation() throws -> ToolCall {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return ToolCall(id: id, name: name, arguments: String(decoding: try encoder.encode(arguments), as: UTF8.self))
    }
}
struct AgentMessage: Decodable, Sendable, Equatable {
    let id: UUID
    let role: String
    let text: String
    let status: String?
    let calls: [AgentCall]?
    let callID: String?
    let outcome: String?
    let details: AgentJSON?
    let images: [AgentImage]?
    let files: [AgentFile]?
}
/// Only a settled, matching publication may create renderable content. Never
/// look up the latest session draft: check the exact bytes in this result.
struct FilePublication {
    let path, revision, title, summary: String
    let height: Int

    init?(call: AgentCall, result: AgentMessage) {
        let legacy = call.name == "show_html", key = legacy ? "name" : "path"
        guard legacy || call.name == "show_file", result.outcome == "completed",
              case .object(let args) = call.arguments,
              args.keys.allSatisfy({ [key, "revision", "title", "summary", "preferred_height"].contains($0) }),
              let path = args[key]?.string, Self.validPath(path), !legacy || path.hasSuffix(".html"),
              let revision = args["revision"]?.string, revision.wholeMatch(of: #/[0-9a-f]{64}/#) != nil,
              let title = args["title"]?.string, title.utf8.count <= 160,
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !title.unicodeScalars.contains(where: { $0.properties.generalCategory == .control || $0 == "\u{2028}" || $0 == "\u{2029}" }),
              let summary = args["summary"]?.string, summary.utf8.count <= 2048, !summary.utf8.contains(0),
              !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              summary.utf8.elementsEqual(result.text.utf8) else { return nil }
        switch args["preferred_height"] {
        case .number(let n) where (180...520).contains(n) && n.rounded() == n: height = Int(n)
        case nil, .null:
            guard !legacy else { return nil }
            height = 320
        default: return nil
        }
        self.path = path; self.revision = revision; self.title = title; self.summary = summary
    }

    static func validPath(_ path: String) -> Bool {
        guard path.utf8.count <= 255 else { return false }
        if path.hasPrefix("asset:") {
            let id = String(path.dropFirst(6))
            return id.utf8.count == 36 && UUID(uuidString: id) != nil
        }
        return path.wholeMatch(of: #/[A-Za-z0-9][A-Za-z0-9._-]*\.(html|svg)/#) != nil
    }

    func widget(details: AgentJSON) -> VisualWidget? {
        guard let type = details["type"].string, type == "html" || type == "svg", path.hasSuffix("." + type),
              details["version"].number == 1, details["name"].string?.utf8.elementsEqual(path.utf8) == true,
              details["revision"].string == revision,
              let source = details["source"].string, source.utf8.count <= 24 * 1024, !source.utf8.contains(0),
              !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              Self.digest(Data(source.utf8)) == revision else { return nil }
        return type == "svg" ? .svg(name: path, source: source, title: title, summary: summary, preferredHeight: height)
            : .document(name: path, source: source, title: title, summary: summary, preferredHeight: height)
    }

    func imageReference(details: AgentJSON) -> AgentImage? {
        guard details["type"].string == "shown_image", path.hasPrefix("asset:"),
              details["image"]["id"].string == String(path.dropFirst(6)),
              let image = try? details["image"].decoded(AgentImage.self), image.sha256 == revision,
              !image.name.isEmpty, image.name.utf8.count <= 256,
              !image.name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
              ["image/png", "image/jpeg"].contains(image.mediaType),
              (1...ImageAttachment.maximumTotalBytes).contains(image.byteCount),
              (1...8192).contains(image.width), (1...8192).contains(image.height), image.width * image.height <= 32_000_000
        else { return nil }
        return image
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

private extension AgentMessage {
    // Inspector text may contain sampled document content. Keep raw facts on
    // the backend DTO; project only bounded, non-content metadata into the UI.
    var privateInspectionText: String {
        switch outcome {
        case "completed":
            if let details, details["type"].string == "file_inspection", let image = try? details["image"].decoded(AgentImage.self),
               (1...8192).contains(image.width), (1...8192).contains(image.height) {
                return "Inspected privately (\(image.width) × \(image.height))."
            }
            return "Inspected privately."
        case "failed": return "File inspection failed."
        default: return ""
        }
    }
}
struct AgentOperation: Decodable, Sendable, Equatable {
    let id: UUID
    let state: String
    let kind: String?
    let error: String?
    var active: Bool { ["running", "awaiting_approval", "cancelling"].contains(state) }
    var completedTurnID: UUID? { state == "completed" && kind == "turn" && error == nil ? id : nil }

    init?(_ value: AgentJSON) {
        guard let id = value["id"].string.flatMap(UUID.init(uuidString:)),
              let state = value["state"].string else { return nil }
        self.id = id
        self.state = state
        kind = value["kind"].string
        error = value["error"].string
    }
}
struct AgentApproval: Decodable, Sendable, Equatable {
    let id: UUID
    let operationID: UUID
    let call: AgentCall
    let description: String
    let details: AgentJSON?
    let workspace: String
}
struct AgentConfiguration: Decodable, Sendable, Equatable {
    let settings: AgentSettings
    let instructionsFrozen: Bool
    let workspaceInstructions: String?
}
struct AgentSessionParent: Decodable, Equatable, Sendable {
    let sessionId: UUID
    let operationId: UUID
    let toolCallId: String
}
struct AgentMetadata: Decodable, Sendable, Equatable {
    private enum CodingKeys: String, CodingKey {
        case storedDisabledTools = "disabledTools", parent, title, manuallyNamed, activityAt
    }
    private let storedDisabledTools: [String]?
    var disabledTools: [String]? { storedDisabledTools.map(RemoteSessionCreation.migratedDisabledTools) }
    let parent: AgentSessionParent?
    let title: String?
    let manuallyNamed: Bool
    let activityAt: Double
}
struct AgentSnapshot: Decodable, Sendable, Equatable {
    let id: UUID
    let model: String
    let supportsCompaction: Bool?
    let workspace: String
    let configuration: AgentConfiguration
    let metadata: AgentMetadata
    var messages: [AgentMessage]
    let pendingInput: [AgentMessage]
    let operation: AgentOperation?
    let approval: AgentApproval?
    let activeToolCallID: String?
    let activeToolName: String?
    let generatingToolArguments: Bool?
    let generatingIllustration: Bool?
    let storageError: String?
    let contextUsage: ContextUsage?
}

extension AgentSnapshot {
    var completedTurnID: UUID? { storageError == nil ? operation?.completedTurnID : nil }

    var hasExecutingTool: Bool { activeToolCallID?.isEmpty == false }

    var showsThinkingIndicator: Bool {
        guard operation?.state == "running", approval == nil else { return false }
        // Arguments can stream after visible prose, before a tool has actually started.
        if hasExecutingTool || generatingToolArguments == true { return true }
        // Otherwise visible streaming text stays output, however long it is silent.
        return !messages.contains { $0.role == "assistant" && $0.status == "streaming" && Message.hasNonWhitespaceText($0.text) }
    }

    var toolActivityLabel: String? {
        guard operation?.state == "running", approval == nil else { return nil }
        guard let id = activeToolCallID, !id.isEmpty else {
            return ToolActivity.argumentGenerationLabel(generatingToolArguments: generatingToolArguments == true,
                                                        generatingIllustration: generatingIllustration == true)
        }
        for message in messages.reversed() where message.role == "assistant" {
            if let call = message.calls?.first(where: { $0.id == id }) {
                return ToolActivity.label(name: call.name, description: call.arguments["description"].string)
            }
        }
        return ToolActivity.label(name: activeToolName ?? "", description: nil)
    }

    func queuedMessages(images: [UUID: ImageAttachment]) -> [Message] {
        guard !pendingInput.isEmpty else { return [] }
        let promoted = Set(messages.map(\.id))
        return pendingInput.compactMap { message in
            guard message.role == "user", !promoted.contains(message.id) else { return nil }
            return userMessage(message, images: images)
        }
    }

    private func userMessage(_ message: AgentMessage, images: [UUID: ImageAttachment]) -> Message {
        Message(id: message.id, role: .user, text: message.text,
                images: (message.images ?? []).compactMap { images[$0.id] },
                files: (message.files ?? []).map { FileAttachment(id: $0.id, name: $0.name, path: $0.path) })
    }

    /// Reconcile tool cards by stable message ID; pending cards never run tools locally.
    func transcript(images: [UUID: ImageAttachment], pendingIDs: inout [String: UUID]) throws -> [Message] {
        var calls: [String: AgentCall] = [:]
        var resultIndices: [String: Int] = [:]
        for (index, message) in messages.enumerated() {
            if message.role == "tool", let callID = message.callID { resultIndices[callID] = index }
        }
        var result: [Message] = []
        var pendingAfter: [Int: [Message]] = [:]
        for (index, message) in messages.enumerated() {
            switch message.role {
            case "user":
                result.append(userMessage(message, images: images))
            case "assistant":
                let status: Message.Status = switch message.status {
                case "streaming": .streaming
                case "failed": .failed
                case "interrupted": .interrupted
                default: .complete
                }
                let plan = try (message.calls ?? []).map { call in
                    calls[call.id] = call
                    return try call.presentation()
                }
                result.append(Message(id: message.id, role: .assistant, text: message.text, status: status, toolCalls: plan))
                // Insert an entered/approval card after its preceding results, not before them.
                // A running delegate result already owns its row; future calls still have no card.
                var insertAfter = index
                for call in plan {
                    if let resultIndex = resultIndices[call.id] {
                        insertAfter = max(insertAfter, resultIndex)
                        continue
                    }
                    guard activeToolCallID == call.id || approval?.call.id == call.id else { continue }
                    let id = pendingIDs[call.id] ?? UUID()
                    pendingIDs[call.id] = id
                    pendingAfter[insertAfter, default: []].append(Message(id: id, role: .tool, text: "",
                        status: activeToolCallID == call.id ? .streaming : .complete,
                        pendingTool: .init(call: call, isAwaitingApproval: approval?.call.id == call.id)))
                }
            case "tool":
                guard let callID = message.callID, let original = calls[callID] else { throw ExecError("The backend returned an unmatched tool result.") }
                let call = try original.presentation()
                let isInspection = call.name == "inspect_file" || message.details?["type"].string == "file_inspection"
                let text = isInspection ? message.privateInspectionText : message.text
                var tool = ToolResult(call: call, text: text)
                tool.outcome = message.outcome
                if !isInspection, let details = message.details {
                    switch (call.name, details["type"].string) {
                    case ("show_file", _), ("show_html", _):
                        if let publication = FilePublication(call: original, result: message) {
                            tool.visual = publication.widget(details: details)
                            if let ref = publication.imageReference(details: details) {
                                // The cache can also contain earlier uploads. Match the bytes
                                // to this immutable publication, not just its UUID.
                                let attachment = images[ref.id].flatMap { image in
                                    image.mediaType == ref.mediaType && image.data.count == ref.byteCount &&
                                        FilePublication.digest(image.data) == ref.sha256 ? image : nil
                                }
                                tool.shownImage = .init(title: publication.title, summary: publication.summary,
                                                        preferredHeight: publication.height, attachment: attachment)
                            }
                        }
                    case ("read_html", _), ("write_html", _), ("inspect_html", _):
                        break // No other result shape can render a draft, including older snapshots.
                    case (_, "edit"):
                        tool.edit = .init(path: details["path"].string ?? "", diff: details["diff"].string ?? "")
                    case (_, "search"): tool.webSearch = try details["result"].decoded(WebSearchResult.self)
                    case (_, "page"): tool.pageText = details["content"]["text"].string
                    case (_, "visual"): tool.visual = VisualWidget.completed(call: call, outcome: message.outcome, version: details["version"].number)
                    case (_, "image"):
                        let reference = try details["image"].decoded(AgentImage.self)
                        switch details["origin"].string {
                        case "screenshot": tool.screenshot = images[reference.id]
                        case "imported": break // Previewed by Markdown, not a generated-image card.
                        default: tool.generatedImage = images[reference.id]
                        }
                    // Delegation details remain lossless in AgentMessage. Its text
                    // already contains the settled children in original task order.
                    default: break
                    }
                }
                let running = activeToolCallID == callID || message.outcome == "running"
                result.append(Message(id: pendingIDs[callID] ?? message.id, role: .tool, text: text,
                                      status: running ? .streaming : .complete, toolResult: tool))
            default: throw ExecError("The backend returned an unknown message role.")
            }
            if let pending = pendingAfter.removeValue(forKey: index) { result.append(contentsOf: pending) }
        }
        return result
    }
    var imageReferences: [AgentImage] {
        var refs = (messages + pendingInput).filter { $0.role == "user" }.flatMap { $0.images ?? [] }
        var calls: [String: AgentCall] = [:]
        for message in messages {
            if message.role == "assistant" {
                for call in message.calls ?? [] { calls[call.id] = call }
            }
            guard message.role == "tool", let id = message.callID, let call = calls[id], let details = message.details else { continue }
            switch call.name {
            case "inspect_file": break // Never hydrate inspector-only pixels, even for malformed markers.
            case "show_file":
                if details["type"].string == "shown_image", let publication = FilePublication(call: call, result: message),
                   let ref = publication.imageReference(details: details) { refs.append(ref) }
            default:
                if details["type"].string == "image", let ref = try? details["image"].decoded(AgentImage.self) { refs.append(ref) }
            }
        }
        return refs
    }
}
