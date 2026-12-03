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

    static func project(_ messages: [Message], turnActive: Bool, expandedRuns: Set<UUID>) -> [Self] {
        var rows: [Self] = []
        var owners: [String: UUID] = [:]
        var calls: [(owner: UUID, call: ToolCall, message: Message)] = []
        func card(_ entry: (owner: UUID, call: ToolCall, message: Message), first: Bool = true, last: Bool = true) -> Self {
            .card(id: traceID("card", owner: entry.owner, call: entry.call.id), call: entry.call,
                  message: entry.message, first: first, last: last)
        }
        func flush() {
            guard let last = calls.last else { return }
            defer { calls.removeAll(keepingCapacity: true) }
            if calls.count > 1 {
                // Backfilling older calls must not reset an open group's disclosure.
                let id = traceID("run", owner: last.owner, call: last.call.id)
                let expanded = expandedRuns.contains(id)
                rows.append(.run(id: id, count: calls.count, expanded: expanded))
                guard expanded else { return }
            }
            for (i, entry) in calls.enumerated() {
                rows.append(card(entry, first: i == 0, last: i == calls.count - 1))
            }
        }
        for message in messages {
            if message.role == .tool, message.compaction == nil,
               let call = message.toolResult?.call ?? message.pendingTool?.call,
               !(call.name == "compact" && call.id.hasPrefix("compaction:")) {
                // Pending calls belong to the live indicator or approval surface, not history rows.
                guard let result = message.toolResult else { continue }
                let entry = (owners[call.id] ?? message.id, call, message)
                if ["failed", "denied", "interrupted", "not_executed"].contains(result.outcome) {
                    flush()
                    rows.append(card(entry))
                    continue
                }
                switch ToolDisplayMetadata(name: call.name).transcriptStyle {
                case .activityOnly: continue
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
        // Approvals, cancelling and the footer's debounce can all hide the spinner
        // without ending a tool-only gap. Only commit that tail once the turn ends.
        if !turnActive { flush() }
        return rows
    }

    /// Separate layout identities for the pill, detail and original artifact. Key
    /// by the persisted plan/call, not a transient pending ID or a row index.
    private static func traceID(_ kind: String, owner: UUID, call: String) -> UUID {
        let digest = SHA256.hash(data: Data("exec.tool-trace.\(kind):\(owner):\(call)".utf8))
        return digest.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
}
