import AppKit

@MainActor struct ToolRunHistoryTests {
    func projectsHistory() throws {
        func call(_ id: String, _ name: String) -> ToolCall { .init(id: id, name: name, arguments: "{}") }
        func result(_ call: ToolCall, _ outcome: String = "completed") -> Message {
            .init(role: .tool, text: "", toolResult: .init(call: call, text: "Result", outcome: outcome))
        }
        let read = call("read", "read_file"), search = call("search", "search_text"), list = call("list", "list_files")
        let show = call("show", "show_file"), inspect = call("inspect", "inspect_file")
        let plan = Message(role: .assistant, text: "", toolCalls: [read, list, search, inspect, show, call("unentered", "shell")])
        let pending = Message(role: .tool, text: "", pendingTool: .init(call: read))
        let readResult = result(read), searchResult = result(search)
        var history = [plan, pending, readResult, result(list), searchResult, result(inspect)]
        func rows(active: Bool = false, open: Set<UUID> = []) -> [TranscriptItem] {
            TranscriptItem.project(history, turnActive: active, expandedRuns: open)
        }
        try expect(rows(active: true).isEmpty)
        var publication = ToolResult(call: show, text: "Published", outcome: "completed")
        publication.shownImage = .init(title: "Chart", summary: "Published", preferredHeight: 320, attachment: nil)
        let artifact = Message(role: .tool, text: "Published", toolResult: publication)
        history.append(artifact)
        let collapsed = rows(active: true)
        guard collapsed.count == 2, case .run(let id, 5, false) = collapsed[0], collapsed[1] == .message(artifact) else {
            throw CheckFailure(description: "All five finalized calls should count, with the published image outside")
        }
        let open = rows(open: [id])
        let groupedCalls = open.compactMap { row -> ToolCall? in
            if case .card(_, let call, _, _, _) = row { return call }; return nil
        }
        try expect(groupedCalls == [read, list, search, inspect, show] && open.last == .message(artifact))
        history.removeAll { $0.id == pending.id }
        try expect(rows(open: [id]) == open)
        history = [plan, readResult]
        guard case .run(let singleID, 1, false) = rows().first,
              case .card(_, read, readResult, true, true) = rows(open: [singleID]).last else {
            throw CheckFailure(description: "A single finalized call should get a disclosure")
        }
        for outcome in ["interrupted", "failed", "denied", "not_executed"] {
            let unsuccessful = result(inspect, outcome)
            history = [plan, readResult, unsuccessful, searchResult]
            let closed = rows(active: true)
            guard closed.count == 1, case .run(let group, 3, false) = closed[0],
                  case .card(_, inspect, unsuccessful, false, false) = rows(active: true, open: [group])[2] else {
                throw CheckFailure(description: "An unsuccessful call should stay inspectable inside the run: \(outcome)")
            }
        }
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
