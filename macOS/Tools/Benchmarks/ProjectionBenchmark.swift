import CryptoKit
import Foundation

/// Same length, single changing tail; isolate the native path *before* AppKit layout.
@MainActor enum ProjectionBenchmark {
    private struct Offline: AgentTransport {
        func request(_ method: String, _ path: String, body: Data?) async throws -> Data { preconditionFailure("Unexpected request") }
        func events(_ method: String, _ path: String, body: Data?) -> AsyncThrowingStream<Data, Error> { preconditionFailure("Unexpected subscription") }
    }
    private static func store() -> ChatStore {
        ChatStore(provider: AgentAccounts(api: AgentAPI(transport: Offline())),
                  sleepPrevention: .init(begin: { NSObject() }, end: { _ in }))
    }

    static func run(count: Int, trial: String) throws {
        let header = Data(#"{"id":"00000000-0000-4000-8000-000000000001","workspace":"/synthetic","model":"fixture","configuration":{"settings":{"systemPrompt":"","autoApprove":false},"instructionsFrozen":true},"metadata":{"manuallyNamed":false,"activityAt":0},"messages":[],"pendingInput":[],"operation":{"id":"00000000-0000-4000-8000-000000000002","state":"running","kind":"turn"}}"#.utf8)
        for tools in [false, true] {
            var snapshot = try JSONDecoder().decode(AgentSnapshot.self, from: header)
            func row(_ role: String, _ text: String, call: String? = nil, result: String? = nil, id: UUID = UUID(), streaming: Bool = false) -> AgentJSON {
                var fields: [String: AgentJSON] = ["id": .string(id.uuidString.lowercased()), "role": .string(role), "text": .string(text)]
                if role == "assistant" { fields["status"] = .string(streaming ? "streaming" : "completed") }
                if let call { fields["calls"] = .array([.object(["id": .string(call), "name": .string("read_file"), "arguments": .object(["path": .string("example.txt")])])]) }
                if let result { fields["callID"] = .string(result); fields["outcome"] = .string("completed") }
                return .object(fields)
            }
            var wire: [AgentJSON] = []
            for i in 0..<count/4 {
                wire.append(row("user", "Question \(i)"))
                if tools {
                    wire.append(row("assistant", "", call: "call-\(i)"))
                    wire.append(row("tool", "Synthetic result", result: "call-\(i)"))
                } else {
                    wire.append(row("assistant", "Synthetic answer"))
                    wire.append(row("user", "Follow-up"))
                }
                wire.append(row("assistant", "Response", streaming: i == count/4 - 1))
            }
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            let proof = SHA256.hash(data: try encoder.encode(wire.dropLast())).map { String(format: "%02x", $0) }.joined()
            snapshot.messages = try AgentJSON.array(wire).decoded([AgentMessage].self)
            let initial = try AgentTranscriptState.initial(.init(snapshot: snapshot, offset: 0, total: count, reset: true, prefix: proof))
            let terminal = snapshot.messages[count - 1]
            func page(_ tail: AgentMessage) -> AgentSyncPage {
                var suffix = snapshot; suffix.messages = [tail]
                return AgentSyncPage(snapshot: suffix, offset: count - 1, total: count, reset: false, prefix: proof)
            }
            let repeats = 80
            let same = page(terminal)
            let updates = try (0...repeats).map { page(try row("assistant", "Updated 世界 👋 \($0)", id: terminal.id, streaming: true).decoded(AgentMessage.self)) }
            print("BEGIN mode=projection messages=\(count) tool_pairs=\(tools ? count/4 : 0) trial=\(trial) repeats=\(repeats)")
            let control = try ProcessCost()
            for _ in 0..<repeats {
                let update = try initial.refreshed(same)
                precondition(!update.changed && update.0.version === initial.version)
            }
            print("phase=unchanged", try ProcessCost().since(control).fields)
            // Same decoded AFTER pages in each arm. Only the control withholds
            // local projection provenance. No reset/cold-backfill work in either interval.
            let full = store(), reuse = store()
            defer { full.closePresentation(); reuse.closePresentation() }
            for fast in trial == "2" ? [true, false] : [false, true] {
                let target = fast ? reuse : full, mode = fast ? "reuse" : "full"
                var state = initial
                try target.apply(initial)
                var merge = 0.0, native = 0.0, grouped = 0.0, latencies = [Double]()
                func project(_ page: AgentSyncPage) throws {
                    let a = ProcessInfo.processInfo.systemUptime
                    let (next, changed) = try state.refreshed(page)
                    precondition(changed); state = next
                    let b = ProcessInfo.processInfo.systemUptime
                    // Model an existing display retaining the last value (real Array CoW).
                    let previous = target.messages
                    let change = fast ? try target.apply(next) : try target.apply(next.snapshot)
                    withExtendedLifetime(previous) {}
                    let c = ProcessInfo.processInfo.systemUptime
                    let items = TranscriptItem.project(target.messages, expandedRuns: [])
                    let d = ProcessInfo.processInfo.systemUptime
                    precondition(change == (fast ? .streamingText : .reconstructed))
                    let expected = page.snapshot.messages[0].text
                    precondition(target.messages.count == count && items.last?.visibleMessage?.text.utf8.elementsEqual(expected.utf8) == true)
                    merge += b - a; native += c - b; grouped += d - c
                }
                try autoreleasepool { try project(updates[0]) }
                merge = 0; native = 0; grouped = 0
                let start = try ProcessCost()
                for p in updates.dropFirst() {
                    let t = ProcessInfo.processInfo.systemUptime
                    try autoreleasepool { try project(p) }
                    latencies.append((ProcessInfo.processInfo.systemUptime - t) * 1000)
                }
                print("phase=changed path=\(mode) verified_updates=\(repeats)", try ProcessCost().since(start).fields)
                let scale = 1000.0 / Double(repeats), sorted = latencies.sorted()
                print(String(format: "per_update path=%@ mean_merge_ms=%.3f mean_native_ms=%.3f mean_group_ms=%.3f end_to_end_p50_ms=%.3f end_to_end_p95_ms=%.3f",
                             mode, merge * scale, native * scale, grouped * scale, sorted[(repeats - 1) / 2], sorted[Int(ceil(Double(repeats) * 0.95)) - 1]))
            }
            // Outside timing: compare ALL native messages (including call/result
            // bindings and IDs), not merely the last text or display row count.
            precondition(reuse.messages == full.messages && reuse.queuedMessages == full.queuedMessages)
            precondition(reuse.messages.filter { $0.toolResult != nil }.count == (tools ? count/4 : 0))
            precondition(TranscriptItem.project(reuse.messages, expandedRuns: []) == TranscriptItem.project(full.messages, expandedRuns: []))
            print("verified=full_native_and_grouped_equality")
        }
    }

}
