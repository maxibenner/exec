import Foundation

/// Same length, single changing tail; isolate the native path *before* AppKit layout.
@MainActor enum ProjectionBenchmark {
    private static let proof = String(repeating: "0", count: 64) // typed, already-decoded page fixture

    static func run(count: Int, trial: String) throws {
        let header = Data(#"{"id":"00000000-0000-4000-8000-000000000001","workspace":"/synthetic","model":"fixture","configuration":{"settings":{"systemPrompt":"","autoApprove":false},"instructionsFrozen":true},"metadata":{"manuallyNamed":false,"activityAt":0},"messages":[],"pendingInput":[],"operation":{"id":"00000000-0000-4000-8000-000000000002","state":"running","kind":"turn"}}"#.utf8)
        for tools in [false, true] {
            var snapshot = try JSONDecoder().decode(AgentSnapshot.self, from: header)
            func row(_ role: String, _ text: String, _ calls: [AgentCall]? = nil, result: String? = nil, id: UUID = UUID(), streaming: Bool = false) -> AgentMessage {
                AgentMessage(id: id, role: role, text: text, status: role == "assistant" ? (streaming ? "streaming" : "completed") : nil,
                             calls: calls, callID: result, outcome: result == nil ? nil : "completed", details: nil,
                             images: nil, files: nil, pasteRanges: nil)
            }
            for i in 0..<count/4 {
                snapshot.messages.append(row("user", "Question \(i)"))
                if tools {
                    let call = AgentCall(id: "call-\(i)", name: "read_file", arguments: .object(["path": .string("example.txt")]))
                    snapshot.messages.append(row("assistant", "", [call]))
                    snapshot.messages.append(row("tool", "Synthetic result", result: call.id))
                } else {
                    snapshot.messages.append(row("assistant", "Synthetic answer"))
                    snapshot.messages.append(row("user", "Follow-up"))
                }
                snapshot.messages.append(row("assistant", "Response", streaming: i == count/4 - 1))
            }
            var state = AgentTranscriptState(snapshot: snapshot, offset: 0, total: count, prefix: proof)
            let terminal = snapshot.messages[count - 1]
            func page(_ tail: AgentMessage) -> AgentSyncPage {
                var suffix = snapshot; suffix.messages = [tail]
                return AgentSyncPage(snapshot: suffix, offset: count - 1, total: count, reset: false, prefix: proof)
            }
            let repeats = 80
            let same = page(terminal)
            let updates = (0...repeats).map { page(row("assistant", "Updated tail \($0)", id: terminal.id, streaming: true)) }
            print("BEGIN mode=projection messages=\(count) tool_pairs=\(tools ? count/4 : 0) trial=\(trial) repeats=\(repeats)")
            let control = try ProcessCost()
            for _ in 0..<repeats {
                let update = try state.refreshed(same)
                precondition(!update.changed)
            }
            print("phase=unchanged", try ProcessCost().since(control).fields)
            var pending: [String: UUID] = [:]
            var merge = 0.0, native = 0.0, grouped = 0.0, latencies = [Double]()
            func project(_ page: AgentSyncPage) throws {
                let a = ProcessInfo.processInfo.systemUptime
                let (next, changed) = try state.refreshed(page)
                precondition(changed); state = next
                let b = ProcessInfo.processInfo.systemUptime
                let refs = state.snapshot.imageReferences
                let rows = try state.snapshot.transcript(images: [:], pendingIDs: &pending)
                let c = ProcessInfo.processInfo.systemUptime
                let items = TranscriptItem.project(rows, expandedRuns: [])
                let d = ProcessInfo.processInfo.systemUptime
                precondition(refs.isEmpty && rows.count == count && items.last?.visibleMessage?.text == page.snapshot.messages.last?.text)
                merge += b - a; native += c - b; grouped += d - c
            }
            try autoreleasepool { try project(updates[0]) } // warm before timing
            merge = 0; native = 0; grouped = 0
            let start = try ProcessCost()
            for p in updates.dropFirst() {
                let t = ProcessInfo.processInfo.systemUptime
                try autoreleasepool { try project(p) }
                latencies.append((ProcessInfo.processInfo.systemUptime - t) * 1000)
            }
            print("phase=changed", try ProcessCost().since(start).fields)
            let scale = 1000.0 / Double(repeats)
            let sorted = latencies.sorted()
            print(String(format: "per_update mean_merge_ms=%.3f mean_native_ms=%.3f mean_group_ms=%.3f end_to_end_p50_ms=%.3f end_to_end_p95_ms=%.3f",
                         merge * scale, native * scale, grouped * scale, sorted[(repeats - 1) / 2], sorted[Int(ceil(Double(repeats) * 0.95)) - 1]))
        }
    }

}
