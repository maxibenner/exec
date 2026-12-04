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

    static func project(_ messages: [Message], expandedRuns: Set<UUID>, earlierToolCalls: Bool = false) -> [Self] {
        var rows: [Self] = []
        var owners: [String: UUID] = [:]
        typealias Entry = (owner: UUID, call: ToolCall, message: Message)
        var calls: [Entry] = []
        func flush() {
            // Appending results must not replace the live disclosure or close its cards.
            guard let anchor = calls.first else { return }
            defer { calls.removeAll(keepingCapacity: true) }
            let id = traceID("run", owner: anchor.owner, call: anchor.call.id)
            let expanded = expandedRuns.contains(id)
            rows.append(.run(id: id, count: calls.count, expanded: expanded))
            guard expanded else { return }
            for (i, entry) in calls.enumerated() {
                rows.append(.card(id: traceID("card", owner: entry.owner, call: entry.call.id), call: entry.call,
                                  message: entry.message, first: i == 0, last: i == calls.count - 1))
            }
        }
        for message in messages {
            if message.role == .tool, message.compaction == nil,
               let call = message.toolResult?.call ?? message.pendingTool?.call,
               !(call.name == "compact" && call.id.hasPrefix("compaction:")) {
                // A running call can already have a partial result (e.g. delegate).
                // Until finalized it belongs to the activity/approval surface only.
                guard let result = message.toolResult, message.pendingTool == nil,
                      message.status != .streaming, result.outcome != "running" else { continue }
                let entry: Entry = (owners[call.id] ?? message.id, call, message)
                if ["failed", "denied", "interrupted", "not_executed"].contains(result.outcome) {
                    calls.append(entry)
                    continue
                }
                switch ToolDisplayMetadata(name: call.name).transcriptStyle {
                case .activityOnly:
                    // A normal transcript elides directory listings. When explicitly cited,
                    // the very same completed result belongs in the earlier-calls disclosure.
                    if earlierToolCalls, call.name == "list_files" { calls.append(entry) }
                case .action: calls.append(entry)
                case .publication:
                    if message.isVisibleInTranscript {
                        flush()
                        rows.append(.message(message))
                    } else if result.outcome == "completed" {
                        // Window lists and older results with no typed artifact remain inspectable.
                        calls.append(entry)
                    }
                }
            } else {
                if message.isVisibleInTranscript {
                    flush()
                    rows.append(.message(message))
                }
                if message.role == .user { owners.removeAll(keepingCapacity: true) }
                if message.role == .assistant {
                    for call in message.toolCalls { owners[call.id] = message.id }
                }
            }
        }
        flush()
        return rows
    }

    /// Separate layout identities for the pill, detail and original artifact. Key
    /// by the persisted plan/call, not a transient pending ID or a row index.
    private static func traceID(_ kind: String, owner: UUID, call: String) -> UUID {
        let digest = SHA256.hash(data: Data("exec.tool-trace.\(kind):\(owner):\(call)".utf8))
        return digest.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
}
