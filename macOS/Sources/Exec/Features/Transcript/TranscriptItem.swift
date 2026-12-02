import CryptoKit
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
        var indices: [String: Int] = [:]
        var runStart = 0
        func flush() {
            // Backfilling an older page can prepend calls to an already-open run.
            guard let last = calls.last else { return }
            let id = traceID("run", owner: last.owner, call: last.call.id)
            let expanded = expandedRuns.contains(id)
            var trace: [Self] = [.run(id: id, count: calls.count, expanded: expanded)]
            if expanded {
                for (i, entry) in calls.enumerated() {
                    trace.append(.card(id: traceID("card", owner: entry.owner, call: entry.call.id),
                                       call: entry.call, message: entry.message, first: i == 0, last: i == calls.count - 1))
                }
            }
            // Publications appear immediately; once the run ends, its history introduces them.
            rows.insert(contentsOf: trace, at: runStart)
            calls.removeAll(keepingCapacity: true)
            indices.removeAll(keepingCapacity: true)
        }
        for message in messages {
            if message.role == .tool, message.compaction == nil,
               let call = message.toolResult?.call ?? message.pendingTool?.call,
               !(call.name == "compact" && call.id.hasPrefix("compaction:")) {
                if calls.isEmpty { runStart = rows.endIndex }
                // Plans alone do not prove a call was entered. A pending card and its
                // result refer to the same entry, in the order the calls were entered.
                if let index = indices[call.id] {
                    if message.toolResult != nil { calls[index].message = message }
                } else {
                    indices[call.id] = calls.count
                    calls.append((owners[call.id] ?? message.id, call, message))
                }
                if message.isVisibleInTranscript { rows.append(.message(message)) }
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
