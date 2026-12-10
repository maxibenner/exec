import CryptoKit
import ExecTranscript
import Foundation

/// Display rows only. A tool's pending/result message and its standalone publication
/// (if any) stay intact in history. Neither a plan nor a blank assistant step is a row.
enum TranscriptItem: Equatable {
    case message(Message)
    case run(id: UUID, count: Int, expanded: Bool)
    case card(id: UUID, call: ToolCall, message: Message, first: Bool, last: Bool)

    var id: UUID {
        switch self {
        case .message(let message): message.id
        case .run(let id, _, _), .card(let id, _, _, _, _): id
        }
    }

    var visibleMessage: Message? {
        if case .message(let message) = self { message } else { nil }
    }

    var spacingAfter: CGFloat {
        switch self {
        case .run(_, _, expanded: true): 8
        case .card(_, _, _, _, last: false): 0
        default: TranscriptLayout.spacing
        }
    }

    var readHeightHint: CGFloat? {
        guard let widget = visibleMessage?.toolResult?.visual, widget.publicationID == id,
              !widget.liveSources.isEmpty else { return nil }
        return CGFloat(widget.preferredHeight)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case let (.message(a), .message(b)): a.hasSameRowContent(as: b)
        case let (.run(a, n, x), .run(b, m, y)): a == b && n == m && x == y
        case let (.card(a, c, m, f, l), .card(b, d, n, g, k)):
            a == b && c == d && f == g && l == k && m.hasSameRowContent(as: n)
        default: false
        }
    }

    static func project(_ messages: [Message], expandedRuns: Set<UUID>, earlierToolCalls: Bool = false) -> [Self] {
        Array(TranscriptProjection(messages, expandedRuns: expandedRuns, earlierToolCalls: earlierToolCalls))
    }
}

extension Message {
    // Native selection, copy and investigation ranges address the actual code units.
    // Canonically equivalent strings can have different lengths and byte offsets.
    func hasSameRowContent(as other: Self) -> Bool {
        guard self == other else { return false }
        var a = text, b = other.text
        return a.withUTF8 { lhs in b.withUTF8 { rhs in
            lhs.count == rhs.count && (lhs.isEmpty || lhs.baseAddress == rhs.baseAddress ||
                memcmp(lhs.baseAddress!, rhs.baseAddress!, lhs.count) == 0)
        } }
    }
}

/// The clip keeps the committed snapshot during rubber-banding. Keep a compact row map
/// into each authoritative array, not another history-sized array of full message payloads.
struct TranscriptProjection: RandomAccessCollection {
    private enum Row {
        case message(Int)
        case run(id: UUID, count: Int, expanded: Bool)
        case card(id: UUID, index: Int, first: Bool, last: Bool)
    }

    let messages: [Message]
    let editCardDefaults: [UUID: Bool]
    private let rows: [Row]
    var startIndex: Int { rows.startIndex }
    var endIndex: Int { rows.endIndex }
    subscript(index: Int) -> TranscriptItem {
        switch rows[index] {
        case .message(let i): return .message(messages[i])
        case .run(let id, let count, let expanded): return .run(id: id, count: count, expanded: expanded)
        case .card(let id, let i, let first, let last):
            // Only finalized tool results produce cards in this immutable snapshot.
            let message = messages[i].projectedToolMessage!
            return .card(id: id, call: message.toolResult!.call, message: message, first: first, last: last)
        }
    }

    /// Check the full visible values, not just row IDs, once. Ordinary rows can compare
    /// their source messages directly without constructing pairs of large enum payloads.
    func commonPrefixLength(with next: Self) -> Int {
        let count = Swift.min(self.count, next.count)
        for i in 0..<count {
            if case .message(let a) = rows[i], case .message(let b) = next.rows[i] {
                if !messages[a].hasSameRowContent(as: next.messages[b]) { return i }
            } else if self[i] != next[i] { return i }
        }
        return count
    }

    init(_ messages: [Message] = [], expandedRuns: Set<UUID> = [], earlierToolCalls: Bool = false) {
        self.messages = messages
        var rows: [Row] = []
        var editCardDefaults: [UUID: Bool] = [:]
        var owners: [String: UUID] = [:]
        typealias Entry = (owner: UUID, call: ToolCall, index: Int)
        var calls: [Entry] = []
        func flush() {
            // Appending results must not replace the live disclosure or close its cards.
            guard let anchor = calls.first else { return }
            defer { calls.removeAll(keepingCapacity: true) }
            let id = Self.traceID("run", owner: anchor.owner, call: anchor.call.id)
            let expanded = expandedRuns.contains(id)
            rows.append(.run(id: id, count: calls.count, expanded: expanded))
            for (i, entry) in calls.enumerated() {
                let hasDiff = messages[entry.index].toolResult?.edit != nil
                guard expanded || hasDiff else { continue }
                let cardID = Self.traceID("card", owner: entry.owner, call: entry.call.id)
                if hasDiff { editCardDefaults[cardID] = expanded }
                if expanded {
                    rows.append(.card(id: cardID, index: entry.index, first: i == 0, last: i == calls.count - 1))
                }
            }
        }
        for index in messages.indices {
            guard let message = messages[index].projectedToolMessage else { continue }
            if message.role == .tool {
                // A running call can already have a partial result (e.g. delegate).
                // Until finalized it belongs to the activity/approval surface only.
                guard let result = message.toolResult, message.pendingTool == nil,
                      message.status != .streaming, result.outcome != "running" else { continue }
                let call = result.call
                let entry: Entry = (owners[call.id] ?? message.id, call, index)
                if ["failed", "denied", "interrupted", "not_executed"].contains(result.outcome) {
                    calls.append(entry)
                    continue
                }
                let target: String?
                if call.name == "take_screenshot" {
                    struct Capture: Decodable { let target: String }
                    target = (try? CodingTools.decode(Capture.self, call))?.target
                } else {
                    target = nil
                }
                switch ToolDisplayMetadata(name: call.name).transcriptStyle(target: target) {
                case .activityOnly:
                    // A normal transcript elides directory listings. When explicitly cited,
                    // the very same completed result belongs in the earlier-calls disclosure.
                    if earlierToolCalls, call.name == "list_files" { calls.append(entry) }
                case .action: calls.append(entry)
                case .publication:
                    if message.isVisibleInTranscript {
                        flush()
                        rows.append(.message(index))
                    } else if result.outcome == "completed" {
                        // Older results without a typed artifact remain inspectable.
                        calls.append(entry)
                    }
                }
            } else {
                if message.isVisibleInTranscript {
                    flush()
                    rows.append(.message(index))
                }
                if message.role == .user { owners.removeAll(keepingCapacity: true) }
                if message.role == .assistant {
                    for call in message.toolCalls { owners[call.id] = message.id }
                }
            }
        }
        flush()
        self.rows = rows
        self.editCardDefaults = editCardDefaults
    }

    /// Separate layout identities for the pill, detail and original artifact. Key
    /// by the persisted plan/call, not a transient pending ID or a row index.
    private static func traceID(_ kind: String, owner: UUID, call: String) -> UUID {
        let digest = SHA256.hash(data: Data("exec.tool-trace.\(kind):\(owner):\(call)".utf8))
        return digest.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
}

private extension Message {
    /// Keep older transcript-only markers readable without changing stored history.
    var projectedToolMessage: Self? {
        guard compaction != nil else { return self }
        let outcome: String, fallback: String
        switch status {
        case .streaming: return nil
        case .complete: (outcome, fallback) = ("completed", "Conversation history compacted.")
        case .interrupted: (outcome, fallback) = ("interrupted", "Compaction interrupted.")
        case .failed: (outcome, fallback) = ("failed", "Compaction failed.")
        }
        let call = ToolCall(id: "compaction:\(id.uuidString.lowercased())", name: "compact", arguments: "{}")
        let body = Self.hasNonWhitespaceText(text) ? text : fallback
        return Message(id: id, role: .tool, text: body, status: status,
                       toolResult: .init(call: call, text: body, outcome: outcome))
    }
}
