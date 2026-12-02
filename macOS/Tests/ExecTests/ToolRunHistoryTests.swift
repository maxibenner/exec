import AppKit

@MainActor struct ToolRunHistoryTests {
    func projectsHistory() throws {
        let read = ToolCall(id: "read", name: "read_file", arguments: "{}")
        let show = ToolCall(id: "show", name: "show_file", arguments: "{}")
        let unused = ToolCall(id: "not-entered", name: "shell", arguments: "{}")
        let user = Message(role: .user, text: "Draw a chart")
        let plan = Message(role: .assistant, text: "I'll check.", toolCalls: [read, unused])
        let pending = Message(role: .tool, text: "", pendingTool: .init(call: read))
        let result = Message(role: .tool, text: "", toolResult: .init(call: read, text: "Read output", outcome: "completed"))
        let showPlan = Message(role: .assistant, text: "  ", toolCalls: [show])
        var publication = ToolResult(call: show, text: "Published", outcome: "completed")
        publication.shownImage = .init(title: "Chart", summary: "Published", preferredHeight: 320, attachment: nil)
        let artifact = Message(role: .tool, text: "Published", toolResult: publication)
        let blank = Message(role: .assistant, text: "\n", status: .streaming)
        var history = [user, plan, pending, result, showPlan, artifact, blank]
        func rows(active: Bool, open: Set<UUID> = []) -> [TranscriptItem] {
            TranscriptItem.project(history, turnActive: active, expandedRuns: open)
        }
        // No premature pill during the blank inference gap (even without a visible footer).
        try expect(rows(active: true) == [.message(user), .message(plan), .message(artifact)])
        let terminal = rows(active: false)
        guard terminal.last == .message(artifact), case .run(let id, 2, false) = terminal.dropLast().last else {
            throw CheckFailure(description: "A tool-only terminal turn needs one collapsed two-call trace before its chart")
        }
        let reply = Message(role: .assistant, text: "Here's the chart.", status: .streaming)
        history.append(reply)
        let first = rows(active: true, open: [id])
        try expect(first.count == 7 && Set(first.map(\.id)).count == 7)
        try expect(first.prefix(3) == [.message(user), .message(plan), .run(id: id, count: 2, expanded: true)])
        guard case .card(_, read, result, first: true, last: false) = first[3],
              case .card(_, show, artifact, first: false, last: true) = first[4] else {
            throw CheckFailure(description: "Expected each original call and its settled result, in order")
        }
        try expect(first.suffix(2) == [.message(artifact), .message(reply)])
        history.removeAll { $0.id == pending.id } // Cold history doesn't contain the temporary pending row.
        try expect(rows(active: false, open: [id]) == first)
        history.removeAll { $0.id == result.id || $0.id == plan.id } // Older page not loaded yet.
        try expect(rows(active: false, open: [id]).contains(.run(id: id, count: 1, expanded: true)))

        let nextPlan = Message(role: .assistant, text: "", toolCalls: [read])
        let next = Message(role: .tool, text: "", toolResult: .init(call: read, text: "Error", outcome: "failed"))
        history += [nextPlan, next]
        try expect(rows(active: true).last == .message(reply))
        history.append(Message(role: .user, text: "Next turn"))
        let ended = rows(active: true)
        guard case .run(let nextID, 1, false) = ended[ended.count - 2] else {
            throw CheckFailure(description: "A new user turn must seal a tool-only run")
        }
        try expect(nextID != id && ended.last == .message(history.last!))
    }

    func expandsInPlace() async throws {
        _ = NSApplication.shared
        NSApp.finishLaunching()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 420),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.orderFront(nil)
        let state = TranscriptState()
        let calls = (0..<80).map { ToolCall(id: "call-\($0)", name: "shell", arguments: #"{"command":"pwd"}"#) }
        let plan = Message(role: .assistant, text: "", toolCalls: calls)
        let reply = Message(role: .assistant, text: "Done.")
        let history = (0..<40).map { Message(role: .user, text: "Turn \($0)") } + [plan] + calls.map {
            Message(role: .tool, text: "", toolResult: .init(call: $0, text: "Output", outcome: "completed"))
        } + [reply]
        func mount() -> TranscriptScrollView {
            let view = TranscriptScrollView(state: state)
            window.contentView = view
            view.update(messages: history, jumpRequest: 0)
            return view
        }
        var view = mount()
        defer { view.detach(); window.orderOut(nil); window.contentView = nil }
        func clickHeader(_ index: Int) async throws {
            view.layoutSubtreeIfNeeded()
            let document = view.documentView!
            let y = state.layout.offsets[index] + view.topInset + 10
            let x = (view.contentSize.width - state.layout.width) / 2 + 28
            let point = document.convert(NSPoint(x: x, y: y), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
                window.sendEvent(event)
            }
            try await Task.sleep(for: .milliseconds(50))
            view.layoutSubtreeIfNeeded()
        }
        let collapsed = state.layout.ids, pillIndex = collapsed.count - 2
        let anchor = state.layout.anchor(at: view.contentView.bounds.minY)
        try await clickHeader(pillIndex)
        let expanded = state.layout.ids
        try expect(expanded.count == collapsed.count + calls.count && expanded.last == reply.id)
        try expect(!state.followsLatest && state.layout.anchor(at: view.contentView.bounds.minY) == anchor)
        try expect(view.mountedRowCount < calls.count / 2)
        let card = pillIndex + 1, headerHeight = state.layout.heights[card]
        try await clickHeader(card)
        try expect(state.expanded[expanded[card]] == true && state.layout.heights[card] > headerHeight)
        view.detach()
        view = mount()
        try expect(state.layout.ids == expanded && state.layout.heights[card] > headerHeight)
        try await clickHeader(pillIndex)
        try expect(state.layout.ids == collapsed && state.layout.anchor(at: view.contentView.bounds.minY) == anchor)
    }
}
