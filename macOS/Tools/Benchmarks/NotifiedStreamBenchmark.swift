import CryptoKit
import AppKit
import SwiftUI

/// Same workload for old and new builds. Only the server is a fixture:
/// notices -> typed sync pages -> ChatStore -> observed, visible TranscriptView.
@MainActor enum NotifiedStreamBenchmark {
    private actor Wire: AgentTransport {
        let pages: [String: Data], suffix: String, updates: [Data], notices: [Data]
        nonisolated let stream: AsyncThrowingStream<Data, Error>
        let send: AsyncThrowingStream<Data, Error>.Continuation
        private var index = 0
        private(set) var reads = 0
        init(pages: [String: Data], suffix: String, updates: [Data], notices: [Data]) {
            self.pages = pages; self.suffix = suffix; self.updates = updates; self.notices = notices
            (stream, send) = AsyncThrowingStream.makeStream(bufferingPolicy: .bufferingNewest(1))
            send.yield(notices[0])
        }
        func advance(_ next: Int) { precondition(next == index + 1); index = next; send.yield(notices[next]) }
        func request(_ method: String, _ path: String, body: Data?) async throws -> Data {
            guard method == "GET", body == nil else { throw ExecError("Unexpected benchmark mutation") }
            if path == suffix { reads += 1; return updates[index] }
            guard let page = pages[path], index == 0 else { throw ExecError("Unexpected sync reset or route") }
            return page
        }
        nonisolated func events(_ method: String, _ path: String, body: Data?) -> AsyncThrowingStream<Data, Error> {
            guard method == "GET", path == "/v1/changes", body == nil else { preconditionFailure("Unexpected event route") }
            return stream
        }
    }

    private struct Display: View {
        let store: ChatStore, state: TranscriptState
        var body: some View { TranscriptView(messages: store.messages, state: state, images: store.conversationImages, bottomInset: 140) }
    }

    static func run(count: Int, trial: String) async throws {
        let id = UUID(), key = id.uuidString.lowercased(), path = AgentAPI.path(id, "/sync")
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let header: [String: AgentJSON] = ["id": .string(key), "model": .string("fixture"), "workspace": .string("/synthetic"),
            "configuration": .object(["settings": .object(["autoApprove": .bool(false), "systemPrompt": .string("")]), "instructionsFrozen": .bool(true)]),
            "metadata": .object(["manuallyNamed": .bool(false), "activityAt": .number(0)]), "pendingInput": .array([]),
            "operation": .object(["id": .string(UUID().uuidString), "state": .string("running"), "kind": .string("turn")])]
        let ids = (0..<count).map { _ in UUID().uuidString.lowercased() }
        let startText = "## Answer\n\nA **formatted** paragraph.\n\n```swift\nlet value = 42\n```\n\nContinuing:"
        func row(_ i: Int, text: String? = nil) -> AgentJSON {
            var fields: [String: AgentJSON] = ["id": .string(ids[i])]
            let call = "call-\(i/4)"
            switch i % 4 {
            case 0: fields["role"] = .string("user"); fields["text"] = .string("Question \(i)")
            case 1:
                fields["role"] = .string("assistant"); fields["status"] = .string("completed"); fields["text"] = .string("")
                fields["calls"] = .array([.object(["id": .string(call), "name": .string("read_file"), "arguments": .object(["path": .string("example.txt")])])])
            case 2:
                fields["role"] = .string("tool"); fields["text"] = .string("Synthetic file contents.")
                fields["callID"] = .string(call); fields["outcome"] = .string("completed")
            default:
                fields["role"] = .string("assistant"); fields["calls"] = .array([])
                fields["status"] = .string(i == count-1 ? "streaming" : "completed")
                fields["text"] = .string(text ?? (i == count-1 ? startText : "A **formatted** historical answer."))
            }
            return .object(fields)
        }
        let rows = ids.indices.map { row($0) }, proof = SHA256.hash(data: try encoder.encode(rows.dropLast())).map { String(format: "%02x", $0) }.joined()
        func page(_ slice: [AgentJSON], _ offset: Int, reset: Bool) throws -> Data {
            var snapshot = header; snapshot["messages"] = .array(slice)
            return try encoder.encode(AgentJSON.object(["snapshot": .object(snapshot), "offset": .number(Double(offset)), "total": .number(Double(count)),
                "reset": .bool(reset), "prefix": .string(proof)]))
        }
        var pages = [String: Data](), end = count
        while end > 0 {
            let begin = max(0, end - 32)
            pages[end == count ? path : "\(path)?before=\(ids[end])"] = try page(Array(rows[begin..<end]), begin, reset: end == count)
            end = begin
        }
        var text = startText, texts = [String](), updates = [Data](), notices = [Data]()
        for i in 0...80 {
            if i > 0 { text += " Additional **formatted** text, step-\(i)." }
            texts.append(text); updates.append(try page([row(count-1, text: text)], count-1, reset: false))
            notices.append(try encoder.encode(AgentJSON.object(["epoch": .string("fixture"), "catalog": .string("1"), "conversations": .object([key: .string(String(i))])])))
        }
        let wire = Wire(pages: pages, suffix: "\(path)?after=\(ids[count-1])&prefix=\(proof)", updates: updates, notices: notices)
        let store = ChatStore(provider: AgentAccounts(api: AgentAPI(transport: wire)), sleepPrevention: .init(begin: { NSObject() }, end: { _ in }))
        defer { store.closePresentation() }
        try await store.loadSession(id)
        let state = TranscriptState(), window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 1000, height: 760), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.title = "Notified streaming — synthetic data"; window.level = .floating
        window.contentView = NSHostingView(rootView: Display(store: store, state: state)); window.orderFrontRegardless()
        defer { window.close() }
        try await Task.sleep(for: .seconds(1))
        guard let scroll = state.scrollView, window.occlusionState.contains(.visible), store.messages.count == count else { throw ExecError("Missing visible fixture") }
        func displays(_ marker: String, in view: NSView) -> Bool {
            if let text = view as? NSTextView, text.string.contains(marker) { return true }
            return view.subviews.contains { displays(marker, in: $0) }
        }
        print("BEGIN mode=notified messages=\(count) tool_pairs=\(count/4) trial=\(trial) stream_ms=200")
        // The entire short fixture can fit in the viewport + overscan. Do not
        // label an in-view or still-mounted row an offscreen control.
        let hasOffscreenPhase = count >= 128
        if !hasOffscreenPhase { print("offscreen=not_applicable_short_history") }
        for visible in hasOffscreenPhase ? [true, false] : [true] {
            if !visible {
                state.followsLatest = false
                scroll.contentView.scroll(to: NSPoint(x: 0, y: (scroll.documentView!.bounds.height - scroll.contentSize.height) * 0.4))
                scroll.reflectScrolledClipView(scroll.contentView); try await Task.sleep(for: .milliseconds(500))
                guard !displays("step-40.", in: scroll) else { throw ExecError("Tail still mounted in offscreen control") }
            }
            let y = scroll.contentView.bounds.minY, reads = await wire.reads, start = try ProcessCost()
            for i in (visible ? 1...40 : 41...80) {
                await wire.advance(i); try await Task.sleep(for: .milliseconds(200))
                guard store.messages.last?.text == texts[i] else { throw ExecError("Missed notified update \(i)") }
            }
            let cost = try ProcessCost().since(start), actual = await wire.reads - reads
            let gap = max(0, scroll.documentView!.bounds.height - scroll.contentView.bounds.maxY), drift = abs(scroll.contentView.bounds.minY - y)
            guard actual == 40, window.occlusionState.contains(.visible), visible ? gap <= 1 && displays("step-40.", in: scroll) : drift <= 1 else {
                throw ExecError("Incomplete notified phase: reads=\(actual), gap=\(gap), drift=\(drift)")
            }
            print("phase=\(visible ? "notified_visible" : "notified_offscreen") reads=\(actual)", cost.fields, "anchor_error_pt=\(visible ? gap : drift)")
        }
        if hasOffscreenPhase {
            state.jumpToLatest(); try await Task.sleep(for: .milliseconds(500))
            guard displays("step-80.", in: scroll) else { throw ExecError("Offscreen tail did not render on return") }
        }
        print("END notified final_text_verified=true")
    }
}
