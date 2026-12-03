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
        guard collapsed.count == 2, case .run(let id, 2, false) = collapsed[0], collapsed[1] == .message(artifact) else {
            throw CheckFailure(description: "Only the read and search should count before the publication")
        }
        let open = rows(open: [id])
        guard open.count == 4, case .card(_, read, readResult, true, false) = open[1],
              case .card(_, search, searchResult, false, true) = open[2] else {
            throw CheckFailure(description: "Each read and search needs its own expandable card")
        }
        history.removeAll { $0.id == pending.id }
        try expect(rows(open: [id]) == open)
        history = [plan, readResult, result(list)]
        let single = rows()
        guard single.count == 1, case .run(let singleID, 1, false) = single[0] else {
            throw CheckFailure(description: "A single visible action should start behind a collapsed badge")
        }
        let singleOpen = rows(open: [singleID])
        guard singleOpen.count == 2, singleOpen[0] == .run(id: singleID, count: 1, expanded: true),
              case .card(_, read, readResult, true, true) = singleOpen[1] else {
            throw CheckFailure(description: "Opening the single-action badge should reveal the read card")
        }
        history = [plan, result(list), result(inspect)]
        try expect(rows().isEmpty)
        for outcome in ["interrupted", "failed", "denied", "not_executed"] {
            let unsuccessful = result(inspect, outcome)
            history = [plan, readResult, result(list), unsuccessful, searchResult, artifact]
            let closed = rows(active: true)
            guard closed.count == 2, case .run(let group, 3, false) = closed[0], closed[1] == .message(artifact),
                  case .card(_, inspect, unsuccessful, false, false) = rows(open: [group])[2] else {
                throw CheckFailure(description: "Only visible actions and the unsuccessful call belong in the badge: \(outcome)")
            }
            history.removeLast() // A failure remains inspectable even before the next visible boundary.
            try expect(rows(active: true) == [.run(id: group, count: 3, expanded: false)])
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
