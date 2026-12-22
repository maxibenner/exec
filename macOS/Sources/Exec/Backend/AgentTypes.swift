import ExecTranscript
import CryptoKit
import Darwin
import Foundation

#if canImport(ExecRemote)
import ExecRemote
#endif

typealias AgentJSON = RemoteJSON

// Swift String equality ignores normalization differences. Wire text, call IDs,
// publication arguments and result details must survive the unchanged-page check verbatim.
private func sameBytes(_ lhs: String?, _ rhs: String?) -> Bool {
    guard let lhs, let rhs else { return lhs == nil && rhs == nil }
    return lhs.utf8.elementsEqual(rhs.utf8)
}

private func sameWireJSON(_ lhs: AgentJSON?, _ rhs: AgentJSON?) -> Bool {
    switch (lhs, rhs) {
    case (nil, nil), (.null, .null): true
    case let (.bool(a), .bool(b)): a == b
    case let (.number(a), .number(b)): a.bitPattern == b.bitPattern
    case let (.string(a), .string(b)): sameBytes(a, b)
    case let (.array(a), .array(b)): a.elementsEqual(b, by: sameWireJSON)
    case let (.object(a), .object(b)):
        a.count == b.count && a.allSatisfy { key, value in
            guard let index = b.index(forKey: key) else { return false }
            return sameBytes(key, b[index].key) && sameWireJSON(value, b[index].value)
        }
    default: false
    }
}

struct AgentSettings: Codable, Sendable, Equatable {
    var systemPrompt = ""
    var autoApprove = true
    var effort: String?
    var searchModel: String?
}
struct AgentSessionFolder: Codable, Equatable, Sendable, Identifiable {
    var id: UUID
    var name: String
    var sessions: [UUID]

    private enum CodingKeys: String, CodingKey { case id, name, sessions }
    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id.uuidString.lowercased(), forKey: .id)
        try values.encode(name, forKey: .name)
        try values.encode(sessions.map { $0.uuidString.lowercased() }, forKey: .sessions)
    }
}
struct AgentLibraryConfiguration: Codable, Sendable {
    var automaticTitles = true
    var defaultModel: String?
    var defaultDisabledTools: [String] = ["shell"]
    var settings = AgentSettings()
    var order: [UUID] = []
    var folders: [AgentSessionFolder] = []
    private enum CodingKeys: String, CodingKey { case automaticTitles, defaultModel, defaultDisabledTools, settings, order, folders }

    // Reject malformed organization as a unit rather than silently dropping entries
    // that would be lost on the next whole-array PATCH. Only the service knows the roots.
    private func validateOrganization() throws {
        guard order.count <= 10_000, Set(order).count == order.count else {
            throw ExecError("Invalid session order.")
        }
        guard folders.count <= 10_000 else { throw ExecError("Too many session folders.") }
        var ids = Set(order), members = Set<UUID>()
        for folder in folders {
            guard ids.insert(folder.id).inserted, folder.name.utf8.count <= 512,
                  folder.name.unicodeScalars.contains(where: { !$0.properties.isWhitespace }),
                  !folder.name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
                throw ExecError("Invalid session folder.")
            }
            for id in folder.sessions {
                guard members.insert(id).inserted, members.count <= 10_000 else {
                    throw ExecError("Invalid session folder membership.")
                }
            }
        }
    }

    mutating func removeFolderMember(_ id: UUID) {
        if let index = folders.firstIndex(where: { $0.sessions.contains(id) }) {
            folders[index].sessions.removeAll { $0 == id }
        }
    }

    func encode(to encoder: Encoder) throws {
        try validateOrganization()
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(automaticTitles, forKey: .automaticTitles)
        try values.encode(defaultModel, forKey: .defaultModel)
        try values.encode(defaultDisabledTools, forKey: .defaultDisabledTools)
        try values.encode(settings, forKey: .settings)
        try values.encode(order.map { $0.uuidString.lowercased() }, forKey: .order)
        try values.encode(folders, forKey: .folders)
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
        if values.contains(.folders) { folders = try values.decode([AgentSessionFolder].self, forKey: .folders) }
        try validateOrganization()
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
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && sameBytes(lhs.name, rhs.name) && sameBytes(lhs.mediaType, rhs.mediaType) &&
            lhs.width == rhs.width && lhs.height == rhs.height && lhs.byteCount == rhs.byteCount && sameBytes(lhs.sha256, rhs.sha256)
    }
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
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && sameBytes(lhs.name, rhs.name) && sameBytes(lhs.path, rhs.path) &&
            lhs.byteCount == rhs.byteCount && sameBytes(lhs.sha256, rhs.sha256)
    }
}
struct AgentCall: Decodable, Sendable, Equatable {
    let id: String
    let name: String
    let arguments: AgentJSON

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.matchesID(rhs.id) && sameBytes(lhs.name, rhs.name) && sameWireJSON(lhs.arguments, rhs.arguments)
    }

    fileprivate func matchesID(_ other: String?) -> Bool {
        other?.utf8.elementsEqual(id.utf8) == true
    }

    // The pending-row cache uses String keys. Keep ordinary ASCII keys, but
    // encode other wire IDs injectively instead of letting Swift normalize them.
    fileprivate var pendingRowKey: String {
        if id.utf8.allSatisfy({ $0 < 128 }), !id.hasPrefix("utf8:") { return id }
        return "utf8:" + Data(id.utf8).base64EncodedString()
    }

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
    let pasteRanges: [MessagePasteRange]?

    var isPlainStreamingText: Bool {
        role == "assistant" && status == "streaming" && calls?.isEmpty != false && callID == nil &&
            outcome == nil && details == nil && images == nil && files == nil && pasteRanges == nil
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && sameBytes(lhs.text, rhs.text) && sameBytes(lhs.role, rhs.role) && sameBytes(lhs.status, rhs.status) &&
            lhs.calls == rhs.calls && sameBytes(lhs.callID, rhs.callID) && sameBytes(lhs.outcome, rhs.outcome) &&
            sameWireJSON(lhs.details, rhs.details) && lhs.images == rhs.images && lhs.files == rhs.files && lhs.pasteRanges == rhs.pasteRanges
    }
}
/// Like the broker, resolve each result by ordinal after the last non-tool
/// message on this page. A provider ID alone is not a publication binding.
private struct RecordedToolResult {
    let call: AgentCall
    let result: AgentMessage
    let completedPlan: Bool

    var isInvestigationCard: Bool {
        guard completedPlan, result.outcome == "completed" else { return false }
        let kind = result.details?["type"].string
        switch call.name {
        case "read_file", "list_files", "search_text", "shell": return result.details == nil
        case "edit_file": return result.details == nil || kind == "edit"
        case "web_search": return result.details == nil || kind == "search"
        case "fetch_content": return result.details == nil || kind == "page"
        default: return false
        }
    }

    init?(_ messages: [AgentMessage], at index: Int, after lastNonTool: Int?) {
        guard let lastNonTool else { return nil }
        let plan = messages[lastNonTool], ordinal = index - lastNonTool - 1
        let result = messages[index]
        guard result.role == "tool", plan.role == "assistant", let calls = plan.calls,
              calls.indices.contains(ordinal), calls[ordinal].matchesID(result.callID) else { return nil }
        self.call = calls[ordinal]
        self.result = result
        self.completedPlan = plan.status == "completed"
    }
}

/// Only a settled, matching publication may create renderable content. Never
/// look up the latest session draft: check the exact bytes in this result.
struct FilePublication {
    let path, revision, title, summary: String
    let height: Int
    private let details: AgentJSON
    private let publicationID: UUID?
    private let liveSources: [VisualWidget.LiveSource]

    fileprivate init?(_ recorded: RecordedToolResult) {
        let call = recorded.call, result = recorded.result
        let legacy = call.name == "show_html", key = legacy ? "name" : "path"
        guard legacy || call.name == "show_file", result.outcome == "completed", let details = result.details,
              case .object(let args) = call.arguments,
              args.keys.allSatisfy({ (!legacy && $0 == "sources") || [key, "revision", "title", "summary", "preferred_height"].contains($0) }),
              let path = args[key]?.string, Self.validPath(path), !legacy || path.hasSuffix(".html"),
              let sources = Self.sources(args["sources"]), sources.isEmpty || (recorded.completedPlan && !legacy && path.hasSuffix(".html")),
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
        self.details = details; self.liveSources = sources
        self.publicationID = sources.isEmpty ? nil : result.id
    }

    private static func sources(_ value: AgentJSON?) -> [VisualWidget.LiveSource]? {
        switch value {
        case nil, .null: return []
        case .array(let items) where items.count <= VisualWidget.LiveSource.maxSources:
            var sources: [VisualWidget.LiveSource] = []
            for item in items {
                guard case .object(let fields) = item,
                      fields.keys.allSatisfy({ ["name", "kind", "source", "sha256", "refresh"].contains($0) }),
                      let name = fields["name"]?.string, name.utf8.allSatisfy({ $0 < 128 }),
                      name.wholeMatch(of: #/[A-Za-z][A-Za-z0-9_-]{0,31}/#) != nil,
                      !sources.contains(where: { $0.name == name }),
                      let kind = fields["kind"]?.string.flatMap(VisualWidget.LiveSource.Kind.init(rawValue:)),
                      let source = fields["source"]?.string,
                      kind != .script || source.hasPrefix("https://") || source.hasSuffix(".js"),
                      kind != .stream || (source.hasPrefix("https://") && !sources.contains { $0.kind == .stream }) else { return nil }
                let pin: String?
                switch fields["sha256"] {
                case nil, .null: pin = nil
                case .string(let digest) where kind == .script && digest.utf8.count == 64 && digest.wholeMatch(of: #/[0-9a-f]{64}/#) != nil:
                    pin = digest
                default: return nil
                }
                let refresh: Bool?
                switch fields["refresh"] {
                case nil, .null: refresh = nil
                case .bool(let value) where !value || kind.supportsRefresh: refresh = value
                default: return nil
                }
                if source.hasPrefix("asset:") {
                    guard kind == .image, refresh == false, source.utf8.count == 42,
                          UUID(uuidString: String(source.dropFirst(6))) != nil else { return nil }
                } else if !validSource(source) { return nil }
                sources.append(.init(name: name, kind: kind, source: source, sha256: pin, refresh: refresh))
            }
            return sources
        default: return nil
        }
    }

    private static func validSource(_ source: String) -> Bool {
        guard !source.isEmpty, source.utf8.count <= 2048 else { return false }
        if source.hasPrefix("https://") {
            // Syntactic checks only; never resolve a name here. Public DNS
            // addresses, redirects and actual reads are the server's decision.
            let authority = source.utf8.dropFirst(8).prefix { $0 != UInt8(ascii: "/") && $0 != UInt8(ascii: "?") }
            guard !authority.isEmpty, !authority.contains(UInt8(ascii: "@")),
                  source.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
                  !source.utf8.contains(UInt8(ascii: "\\")), !source.utf8.contains(UInt8(ascii: "#")),
                  let url = URLComponents(string: source), let host = url.host, validSourceHost(host), url.url != nil,
                  url.rangeOfPort == nil || url.port == 443 else { return false }
            return true
        }
        // Match the server's literal, portable filename grammar; do not
        // percent-decode, normalize, or consult the local filesystem.
        guard source.utf8.allSatisfy({ $0 < 128 }) else { return false }
        return source.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { part in
            guard (1...255).contains(part.utf8.count), part.first != ".", part.last != ".",
                  part.wholeMatch(of: #/[A-Za-z0-9_.-]+/#) != nil else { return false }
            let stem = part.prefix { $0 != "." }.uppercased()
            return stem.wholeMatch(of: #/AUX|CON|PRN|NUL|COM[1-9]|LPT[1-9]/#) == nil
        }
    }

    // Match content_fetch::public_url for reserved names and address literals.
    // inet_aton/inet_pton parse bytes only (no DNS or other network access).
    private static func validSourceHost(_ host: String) -> Bool {
        var name = host.lowercased()
        if name.hasPrefix("["), name.hasSuffix("]") { name = String(name.dropFirst().dropLast()) }
        let unsafe = CharacterSet.whitespacesAndNewlines.union(.controlCharacters).union(CharacterSet(charactersIn: "/\\?#@%[]"))
        guard !name.isEmpty, name.rangeOfCharacter(from: unsafe) == nil else { return false }
        if name.contains(":") {
            var ip = in6_addr()
            guard inet_pton(AF_INET6, name, &ip) == 1 else { return false }
            return withUnsafeBytes(of: ip) { b in
                b[0] & 0xE0 == 0x20 && !(b[0] == 0x20 && b[1] == 1 && (b[2] < 2 || (b[2] == 0x0D && b[3] == 0xB8)))
                    && !(b[0] == 0x20 && b[1] == 2) && !(b[0] == 0x3F && b[1] == 0xFF && b[2] & 0xF0 == 0)
            }
        }
        while name.last == "." { name.removeLast() }
        var ip = in_addr()
        if inet_aton(name, &ip) != 0 {
            return withUnsafeBytes(of: ip) { b in
                switch (b[0], b[1], b[2]) {
                case (0, _, _), (10, _, _), (100, 64...127, _), (127, _, _), (169, 254, _), (172, 16...31, _),
                     (192, 0, 0), (192, 0, 2), (192, 88, 99), (192, 168, _), (198, 18...19, _), (198, 51, 100),
                     (203, 0, 113), (224...255, _, _): false
                default: true
                }
            }
        }
        // A numeric final label denotes an IPv4 literal, not a DNS fallback
        // when the literal failed to parse (e.g. 999.999.999.999).
        guard let last = name.split(separator: ".").last, last.wholeMatch(of: #/[0-9]+|0x[0-9a-f]*/#) == nil else { return false }
        let reserved = ["localhost", "local", "internal", "home", "lan", "test", "invalid", "onion", "home.arpa"]
        return name.contains(".") && !reserved.contains { name == $0 || name.hasSuffix("." + $0) }
    }

    static func validPath(_ path: String) -> Bool {
        guard path.utf8.count <= 255, path.utf8.allSatisfy({ $0 < 128 }) else { return false }
        if path.hasPrefix("asset:") {
            let id = String(path.dropFirst(6))
            return id.utf8.count == 36 && UUID(uuidString: id) != nil
        }
        return path.wholeMatch(of: #/[A-Za-z0-9][A-Za-z0-9._-]*\.(html|svg)/#) != nil
    }

    var widget: VisualWidget? {
        guard let type = details["type"].string, type == "html" || type == "svg", path.hasSuffix("." + type),
              details["version"].number == 1, details["name"].string?.utf8.elementsEqual(path.utf8) == true,
              details["revision"].string == revision,
              let source = details["source"].string, source.utf8.count <= 256 * 1024, !source.utf8.contains(0),
              !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              Self.digest(Data(source.utf8)) == revision else { return nil }
        return type == "svg" ? .svg(name: path, source: source, title: title, summary: summary, preferredHeight: height)
            : .document(name: path, source: source, title: title, summary: summary, preferredHeight: height,
                        publicationID: publicationID, liveSources: liveSources)
    }

    var imageReference: AgentImage? {
        guard details["type"].string == "shown_image", path.hasPrefix("asset:"),
              details["image"]["id"].string == String(path.dropFirst(6)),
              let image = try? details["image"].decoded(AgentImage.self), image.sha256 == revision,
              !image.name.isEmpty, image.name.utf8.count <= 256,
              !image.name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
              ["image/png", "image/jpeg"].contains(image.mediaType),
              (1...ImageAttachment.maximumTotalBytes).contains(image.byteCount),
              (1...8192).contains(image.width), (1...8192).contains(image.height)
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
    let workspace: String?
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

    fileprivate func hasSameStrings(as other: Self) -> Bool {
        sameBytes(title, other.title) && sameBytes(parent?.toolCallId, other.parent?.toolCallId) &&
            (storedDisabledTools ?? []).elementsEqual(other.storedDisabledTools ?? [], by: sameBytes)
    }
}
struct AgentSnapshot: Decodable, Sendable, Equatable {
    let id: UUID
    let model: String
    let supportsCompaction: Bool?
    let workspace: String?
    let configuration: AgentConfiguration
    let metadata: AgentMetadata
    var messages: [AgentMessage]
    let pendingInput: [AgentMessage]
    let operation: AgentOperation?
    let approval: AgentApproval?
    let activeToolCallID: String?
    let activeToolName: String?
    let responseGap: Bool?
    let generatingToolArguments: Bool?
    let generatingIllustration: Bool?
    let storageError: String?
    let contextUsage: ContextUsage?
}

extension AgentSnapshot {
    // Structural equality covers all fields; additionally preserve the exact bytes
    // of header strings (particularly an active/awaiting tool's binding). Warm
    // reads call this on message-free headers, never on a retained message prefix.
    func matchesSyncValue(_ other: Self?) -> Bool {
        guard let other, self == other else { return false }
        let a = configuration.settings, b = other.configuration.settings
        return sameBytes(activeToolCallID, other.activeToolCallID) && sameBytes(activeToolName, other.activeToolName) &&
            sameBytes(model, other.model) && sameBytes(workspace, other.workspace) && metadata.hasSameStrings(as: other.metadata) &&
            sameBytes(configuration.workspaceInstructions, other.configuration.workspaceInstructions) &&
            sameBytes(a.systemPrompt, b.systemPrompt) && sameBytes(a.effort, b.effort) && sameBytes(a.searchModel, b.searchModel) &&
            sameBytes(operation?.state, other.operation?.state) && sameBytes(operation?.kind, other.operation?.kind) &&
            sameBytes(operation?.error, other.operation?.error) && sameBytes(storageError, other.storageError) &&
            sameBytes(approval?.description, other.approval?.description) && sameBytes(approval?.workspace, other.approval?.workspace) &&
            sameWireJSON(approval?.details, other.approval?.details)
    }

    var completedTurnID: UUID? { storageError == nil ? operation?.completedTurnID : nil }

    var hasExecutingTool: Bool { activeToolCallID?.isEmpty == false }

    var showsThinkingIndicator: Bool {
        guard operation?.state == "running", approval == nil else { return false }
        // A provider can finish commentary or start drafting a tool while the paragraph is still marked streaming.
        if hasExecutingTool || responseGap == true || generatingToolArguments == true { return true }
        // Otherwise visible streaming text stays output, however long it is silent.
        return !messages.reversed().contains { $0.role == "assistant" && $0.status == "streaming" && Message.hasNonWhitespaceText($0.text) }
    }

    var toolActivityLabel: String? {
        guard operation?.state == "running", approval == nil else { return nil }
        guard let id = activeToolCallID, !id.isEmpty else {
            return ToolActivity.argumentGenerationLabel(generatingToolArguments: generatingToolArguments == true,
                                                        generatingIllustration: generatingIllustration == true)
        }
        for message in messages.reversed() where message.role == "assistant" {
            if let call = message.calls?.first(where: { $0.matchesID(id) }) {
                return ToolActivity.label(name: call.name, description: call.arguments["description"].string,
                                          target: call.arguments["target"].string)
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
                files: (message.files ?? []).map {
                    var file = FileAttachment(id: $0.id, name: $0.name, path: $0.path)
                    if FileAttachment.isVideo(file.name) { file.previewSessionID = id }
                    return file
                },
                pasteRanges: message.pasteRanges ?? [])
    }

    /// Reconcile tool cards by stable message ID; pending cards never run tools locally.
    func transcript(images: [UUID: ImageAttachment], pendingIDs: inout [String: UUID],
                    investigationRow: (UUID, Int) -> Void = { _, _ in }) throws -> [Message] {
        var lastNonTool: Int?
        var result: [Message] = []
        var pendingAfter: [Int: [Message]] = [:]
        for (index, message) in messages.enumerated() {
            if message.role != "tool" { lastNonTool = index }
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
                let batch = message.calls ?? []
                let plan = try batch.map { try $0.presentation() }
                result.append(Message(id: message.id, role: .assistant, text: message.text, status: status, toolCalls: plan))
                // Insert an entered/approval card after its preceding results, not before them.
                // A running delegate result already owns its row; future calls still have no card.
                var insertAfter = index
                for (ordinal, call) in batch.enumerated() {
                    let resultIndex = index + 1 + ordinal
                    if messages.indices.contains(resultIndex), messages[resultIndex].role == "tool",
                       call.matchesID(messages[resultIndex].callID) {
                        insertAfter = resultIndex
                        continue
                    }
                    let active = call.matchesID(activeToolCallID), awaiting = call.matchesID(approval?.call.id)
                    guard active || awaiting else { continue }
                    let key = call.pendingRowKey, id = pendingIDs[key] ?? UUID()
                    pendingIDs[key] = id
                    pendingAfter[insertAfter, default: []].append(Message(id: id, role: .tool, text: "",
                        status: active ? .streaming : .complete,
                        pendingTool: .init(call: plan[ordinal], isAwaitingApproval: awaiting)))
                }
            case "tool":
                guard let recorded = RecordedToolResult(messages, at: index, after: lastNonTool) else {
                    throw ExecError("The backend returned an unmatched tool result.")
                }
                let call = try recorded.call.presentation()
                let isInspection = call.name == "inspect_file" || message.details?["type"].string == "file_inspection"
                let text = isInspection ? message.privateInspectionText : message.text
                var tool = ToolResult(call: call, text: text)
                tool.outcome = message.outcome
                if !isInspection, let details = message.details {
                    switch (call.name, details["type"].string) {
                    case ("show_file", _), ("show_html", _):
                        if let publication = FilePublication(recorded) {
                            tool.visual = publication.widget
                            if let ref = publication.imageReference {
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
                let running = recorded.call.matchesID(activeToolCallID) || message.outcome == "running"
                if !running, recorded.isInvestigationCard { investigationRow(message.id, result.count) }
                result.append(Message(id: pendingIDs[recorded.call.pendingRowKey] ?? message.id, role: .tool, text: text,
                                      status: running ? .streaming : .complete, toolResult: tool))
            default: throw ExecError("The backend returned an unknown message role.")
            }
            if let pending = pendingAfter.removeValue(forKey: index) { result.append(contentsOf: pending) }
        }
        return result
    }
    var imageReferences: [AgentImage] {
        var refs = (messages + pendingInput).filter { $0.role == "user" }.flatMap { $0.images ?? [] }
        var lastNonTool: Int?
        for (index, message) in messages.enumerated() {
            if message.role != "tool" { lastNonTool = index; continue }
            guard let recorded = RecordedToolResult(messages, at: index, after: lastNonTool), let details = message.details else { continue }
            switch recorded.call.name {
            case "inspect_file": break // Never hydrate inspector-only pixels, even for malformed markers.
            case "show_file":
                if details["type"].string == "shown_image", let publication = FilePublication(recorded),
                   let ref = publication.imageReference { refs.append(ref) }
            default:
                if details["type"].string == "image", let ref = try? details["image"].decoded(AgentImage.self) { refs.append(ref) }
            }
        }
        return refs
    }
}
