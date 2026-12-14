import Foundation

/// A compact paste's byte offset and byte count in the message's verbatim UTF-8 text.
struct MessagePasteRange: Codable, Equatable, Sendable {
    let start: Int
    let length: Int
}

struct Message: Identifiable, Codable, Sendable, Equatable {
    enum Role: String, Codable, Sendable { case user, assistant, tool }
    enum Status: String, Codable, Sendable { case complete, streaming, interrupted, failed }
    let id: UUID
    let role: Role
    var text: String
    var status: Status = .complete
    var toolCalls: [ToolCall] = []
    var toolResult: ToolResult?
    // Transcript-only request state. Never added to provider history as an outcome.
    struct PendingTool: Codable, Sendable, Equatable {
        let call: ToolCall
        var isAwaitingApproval = false
    }
    var pendingTool: PendingTool?
    // App-owned activity, persisted only in the transcript, never model history.
    enum Compaction: String, Codable, Sendable { case manual, automatic }
    var compaction: Compaction?
    var images: [ImageAttachment]
    var files: [FileAttachment]
    var pasteRanges: [MessagePasteRange]

    init(id: UUID = UUID(), role: Role, text: String, status: Status = .complete,
         toolCalls: [ToolCall] = [], toolResult: ToolResult? = nil, images: [ImageAttachment] = [], files: [FileAttachment] = [],
         pendingTool: PendingTool? = nil, compaction: Compaction? = nil, pasteRanges: [MessagePasteRange] = []) {
        self.pasteRanges = pasteRanges
        self.id = id; self.role = role; self.text = text; self.status = status
        self.toolCalls = toolCalls; self.toolResult = toolResult; self.images = images; self.files = files
        self.pendingTool = pendingTool
        self.compaction = compaction
    }

    /// Classify the whole message for presentation without changing its Markdown or provider history.
    static func hasNonWhitespaceText(_ text: String) -> Bool {
        !text.allSatisfy(\.isWhitespace)
    }

    private enum CodingKeys: String, CodingKey {
        case id, role, text, status, toolCalls, toolResult, images, files, pendingTool, compaction, pasteRanges
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(role, forKey: .role)
        try values.encode(text, forKey: .text)
        try values.encode(status, forKey: .status)
        try values.encode(toolCalls, forKey: .toolCalls)
        try values.encodeIfPresent(toolResult, forKey: .toolResult)
        try values.encodeIfPresent(pendingTool, forKey: .pendingTool)
        try values.encodeIfPresent(compaction, forKey: .compaction)
        try values.encode(images, forKey: .images)
        try values.encode(files, forKey: .files)
        if !pasteRanges.isEmpty { try values.encode(pasteRanges, forKey: .pasteRanges) }
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        pasteRanges = try values.decodeIfPresent([MessagePasteRange].self, forKey: .pasteRanges) ?? []
        id = try values.decode(UUID.self, forKey: .id)
        role = try values.decode(Role.self, forKey: .role)
        text = try values.decode(String.self, forKey: .text)
        status = try values.decode(Status.self, forKey: .status)
        toolCalls = try values.decode([ToolCall].self, forKey: .toolCalls)
        toolResult = try values.decodeIfPresent(ToolResult.self, forKey: .toolResult)
        pendingTool = try values.decodeIfPresent(PendingTool.self, forKey: .pendingTool)
        compaction = try values.decodeIfPresent(Compaction.self, forKey: .compaction)
        images = try values.decodeIfPresent([ImageAttachment].self, forKey: .images) ?? []
        files = try values.decodeIfPresent([FileAttachment].self, forKey: .files) ?? []
        try FileAttachment.validate(files)
        try ImageAttachment.validate(images)
    }
}

struct ChatEffort: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let name: String
}

struct ChatModel: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let name: String
    var contextWindow: Int? = nil
    var efforts: [ChatEffort] = []
    var defaultEffort: String? = nil
    var acceptsImages: Bool? = nil
    var acceptsAudio: Bool? = nil
}

struct ContextUsage: Codable, Equatable, Sendable {
    let tokens: Int
    let limit: Int

    var percent: Int {
        guard limit > 0 else { return 0 }
        return Int(min(100, max(0, (Double(tokens) / Double(limit) * 100).rounded())))
    }
}

struct ProviderConnection: Identifiable, Equatable {
    enum Authentication { case browser, apiKey }
    static func validDisplayName(_ name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 128,
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return trimmed
    }

    let id: String
    let name: String
    let account: String?
    var manageable = true
    var needsReconnect = false
    // The service uses the base ID or a base ID with a generated account suffix.
    var kind: Kind? { Kind(rawValue: String(id.prefix { $0 != "-" })) }
    enum Kind: String {
        case deepseek, openai
        var name: String { self == .deepseek ? "DeepSeek" : "OpenAI" }
    }
    var authentication: Authentication = .browser
    var supportsImageGeneration = false
    var balanceIdentity: String? = nil
}

// UI depends only on this provider-neutral account/catalog interface.
// Conversation execution belongs exclusively to the Rust service.
@MainActor protocol ChatProvider: AnyObject {
    var api: AgentAPI { get }
    var connections: [ProviderConnection] { get }
    var account: String? { get }
    func refreshConnections() async throws
    func models() async throws -> [ChatModel]
    func connect(id: String, credential: String?, displayName: String?) async throws
    func rename(id: String, displayName: String) async throws
    func disconnect(id: String, stopRunning: Bool) async throws
    var hasBrowserAttempt: Bool { get }
    func requestConnectionCancellation()
    func isModelAvailable(_ model: String) -> Bool
    func providerID(for model: String) -> String?
}

/// The service has observed a terminal, unsuccessful browser attempt. A transport
/// error (unknown outcome) must not be treated as permission to start its replacement.
struct BrowserSignInEnded: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

extension ChatProvider {
    /// Match the search override submitted with conversation settings.
    func effectiveSearchModel(_ searchModel: String, for model: String) -> String? {
        !searchModel.isEmpty && providerID(for: searchModel) == providerID(for: model) ? searchModel : nil
    }
}

struct ExecError: LocalizedError, Sendable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
