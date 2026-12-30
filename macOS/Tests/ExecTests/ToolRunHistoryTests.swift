import SwiftUI

@MainActor struct ToolRunHistoryTests {
    func projectsHistory() throws {
        func call(_ id: String, _ name: String) -> ToolCall { .init(id: id, name: name, arguments: "{}") }
        func result(_ call: ToolCall, _ outcome: String = "completed") -> Message {
            .init(role: .tool, text: "", toolResult: .init(call: call, text: "Result", outcome: outcome))
        }
        let read = call("read", "read_file"), search = call("search", "search_text"), list = call("list", "list_files")
        let show = call("show", "show_file"), inspect = call("inspect", "inspect_file")
        let plan = Message(role: .assistant, text: "", toolCalls: [list, read, inspect, search, show, call("unentered", "shell")])
        let pending = Message(role: .tool, text: "", pendingTool: .init(call: read, isAwaitingApproval: true))
        let readResult = result(read), searchResult = result(search)
        var history = [plan, result(list), pending]
        func rows(open: Set<UUID> = []) -> [TranscriptItem] {
            TranscriptItem.project(history, expandedRuns: open)
        }
        try expect(rows().isEmpty)
        history[2] = result(read, "running")
        try expect(rows().isEmpty)
        history[2] = readResult
        history[2].status = .streaming // The executor still owns the call during cleanup.
        try expect(rows().isEmpty)
        history[2] = readResult
        let single = rows()
        guard single.count == 1, case .run(let id, 1, false) = single[0] else {
            throw CheckFailure(description: "The first finalized action should start a collapsed badge")
        }
        let singleOpen = rows(open: [id])
        guard singleOpen.count == 2, case .card(let readID, read, readResult, true, true) = singleOpen[1] else {
            throw CheckFailure(description: "Opening the single-action badge should reveal the read card")
        }
        history += [result(inspect), Message(role: .tool, text: "", pendingTool: .init(call: search))]
        try expect(rows(open: [id]) == singleOpen)
        history[history.count - 1] = searchResult
        let open = rows(open: [id])
        guard open.count == 3, open[0] == .run(id: id, count: 2, expanded: true),
              open[1] == .card(id: readID, call: read, message: readResult, first: true, last: false),
              case .card(_, search, searchResult, false, true) = open[2] else {
            throw CheckFailure(description: "The open disclosure should grow in place as results arrive")
        }
        for outcome in ["interrupted", "failed", "denied", "not_executed"] {
            let unsuccessful = result(inspect, outcome)
            history = [plan, result(list), readResult, unsuccessful, searchResult]
            let issues = rows(open: [id])
            guard issues.count == 4, issues[0] == .run(id: id, count: 3, expanded: true),
                  case .card(_, inspect, unsuccessful, false, false) = issues[2] else {
                throw CheckFailure(description: "An unsuccessful call should join the existing badge: \(outcome)")
            }
        }
        history = [plan, readResult, result(show)] // No typed publication: keep its result inspectable.
        try expect(rows() == [.run(id: id, count: 2, expanded: false)])
        var publication = ToolResult(call: show, text: "Published", outcome: "completed")
        publication.site = .init(messageID: UUID(), path: "$SESSION/chart.html", root: nil, preferredHeight: 320)
        let artifact = Message(role: .tool, text: "Published", toolResult: publication)
        let compact = call("compaction:summary", "compact")
        history = [plan, readResult, Message(role: .assistant, text: "", toolCalls: [compact]),
                   Message(role: .tool, text: "", status: .streaming, pendingTool: .init(call: compact))]
        try expect(rows(open: [id]) == singleOpen)
        history[history.count - 1] = result(compact)
        try expect(rows() == [.run(id: id, count: 2, expanded: false)])

        for boundary in [artifact, Message(role: .assistant, text: "Answer"), Message(role: .user, text: "Next")] {
            let nextPlan = Message(role: .assistant, text: "", toolCalls: [read])
            history = [plan, readResult, result(inspect), searchResult, boundary, nextPlan, result(read)]
            let split = rows(open: [id])
            guard split.count == 5, Array(split.prefix(3)) == open, split[3] == .message(boundary),
                  case .run(let nextID, 1, false) = split[4], nextID != id else {
                throw CheckFailure(description: "Visible output must separate runs even when a call ID is reused")
            }
        }

        // A tail edit isn't proof about the prefix. Include byte-distinct Unicode,
        // a metadata-only change, and an authoritative edit inside an open card.
        let question = Message(role: .user, text: "café")
        let tail = Message(role: .assistant, text: "Started", status: .streaming)
        let source = [question, plan, readResult, tail]
        let previous = TranscriptProjection(source, expandedRuns: [id])
        func changed(at expected: Int, _ change: (inout [Message]) -> Void) throws {
            var next = source
            next[3].text += " 👩🏽‍💻"
            change(&next)
            let projection = TranscriptProjection(next, expandedRuns: [id])
            try expect(previous.commonPrefixLength(with: projection) == expected)
            try expect(previous.last == .message(tail) && projection.last == .message(next[3]))
        }
        try changed(at: 3) { _ in }
        try changed(at: 0) { $0[0].text = "cafe\u{301}" }
        try changed(at: 0) { $0[0].pasteRanges = [.init(start: 0, length: 3)] }
        try changed(at: 2) { $0[2].toolResult?.pageText = "Corrected content" }
        let closed = TranscriptProjection(source, expandedRuns: [])
        try expect(previous.commonPrefixLength(with: closed) == 1)
    }

    func editCardExpansionOnArrival() throws {
        _ = NSApplication.shared
        let state = TranscriptState(), view = TranscriptScrollView(state: state)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 720, height: 480),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        defer { view.detach(); window.contentView = nil }
        func edit(_ id: String) -> Message {
            let call = ToolCall(id: id, name: "edit_file", arguments: "{}")
            return Message(role: .tool, text: "", toolResult: .init(call: call, text: "Edited file",
                edit: .init(path: "file", diff: "@@ -1 +1 @@\n-old\n+new")))
        }
        let first = edit("first"), second = edit("second"), third = edit("third")
        view.update(messages: [first], jumpRequest: 0)
        guard let run = state.layout.ids.first else { throw CheckFailure(description: "Missing tool run") }
        func cardExpansion() -> [Bool] { state.layout.ids.dropFirst().map { state.expanded[$0] == true } }
        view.toggleToolRun(run)
        view.update(messages: [first, second], jumpRequest: 0)
        try expect(cardExpansion() == [false, true])

        view.toggleToolRun(run)
        view.update(messages: [first, second, third], jumpRequest: 0)
        view.toggleToolRun(run)
        try expect(cardExpansion() == [false, true, false])

        // Manual choices win over both arrival defaults on the next projection.
        state.expanded[state.layout.ids[1]] = true
        state.expanded[state.layout.ids[2]] = false
        view.toggleToolRun(run)
        view.toggleToolRun(run)
        try expect(cardExpansion() == [true, false, false])
    }

    func recycledRowsDrawOnFirstDisplay() async throws {
        try await checkRecycledRow(expanded: false)
        try await checkRecycledRow(expanded: true)
    }

    private func checkRecycledRow(expanded: Bool) async throws {
        _ = NSApplication.shared
        let state = TranscriptState()
        state.followsLatest = false
        let earlier = (1...8).map { ToolCall(id: "earlier-\($0)", name: "shell", arguments: "{}") }
        let call = ToolCall(id: "next", name: "shell", arguments: "{}")
        func result(_ call: ToolCall, id: UUID = UUID()) -> Message {
            Message(id: id, role: .tool, text: "OK", toolResult: .init(call: call, text: "OK", outcome: "completed"))
        }
        // Reuse the detached host for either a new badge or the third card of an open run.
        let previous = expanded ? [
            ToolCall(id: "search", name: "search_text", arguments: "{}"),
            ToolCall(id: "read", name: "read_file", arguments: "{}")
        ] : []
        let plan = Message(role: .assistant, text: "One more check.", toolCalls: previous + [call])
        let history = [Message(role: .assistant, text: "", toolCalls: earlier)] + earlier.map { result($0) }
            + [plan] + previous.map { result($0) }
        let pending = Message(role: .tool, text: "", status: .streaming, pendingTool: .init(call: call))
        let done = result(call, id: pending.id)
        let items = TranscriptItem.project(history + [done], expandedRuns: [])
        guard case .run(let oldID, 8, false)? = items.first,
              case .run(let newID, let count, false)? = items.last, count == previous.count + 1 else {
            throw CheckFailure(description: "Expected two separate tool runs")
        }
        if expanded { state.expandedRuns.insert(newID) }

        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 700, height: 420),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        let root = NSHostingView(rootView: TranscriptView(messages: [], state: state))
        window.contentView = root
        defer { window.contentView = nil }
        func show(_ tail: Message, activity: String? = nil) {
            root.rootView = TranscriptView(messages: history + [tail], state: state,
                                           showsThinkingIndicator: true, activityLabel: activity)
            root.layoutSubtreeIfNeeded()
            window.display()
        }
        show(Message(role: .assistant, text: "Temporary row"))
        guard let scroll = state.scrollView, let doc = scroll.documentView else { throw CheckFailure(description: "No transcript") }
        let mounted = doc.subviews
        show(pending, activity: "Running shell")
        let initialIDs = state.layout.ids
        try expect(initialIDs.count == (expanded ? 5 : 2) && initialIDs.starts(with: [oldID, plan.id]))
        guard let recycled = mounted.first(where: { $0.superview == nil }), let before = scroll.thinkingIndicatorFrame else {
            throw CheckFailure(description: "Expected a detached row and an activity footer")
        }
        let origin = scroll.contentView.bounds.origin
        // Let SwiftUI process the detached host's empty root. Do not yield again before sampling.
        try await Task.sleep(for: .milliseconds(80))
        show(done)
        let layout = state.layout
        try expect(layout.ids.dropLast() == initialIDs[...] && scroll.contentView.bounds.origin == origin)
        try expect(layout.ids[2] == newID)
        func frame(_ index: Int) -> CGRect {
            CGRect(x: (doc.bounds.width - layout.width) / 2, y: layout.offsets[index] + scroll.topInset,
                   width: layout.width, height: layout.heights[index])
        }
        let tail = frame(layout.ids.count - 1)
        try expect(recycled.superview === doc && recycled.frame == tail)
        let gap: CGFloat = expanded ? TranscriptLayout.spacing : 0
        try expect(tail.minY == before.minY - gap && scroll.thinkingIndicatorFrame?.minY == tail.maxY + TranscriptLayout.spacing)
        let labels = expanded ? [(frame(2), "Ran 3 tools", 11), (tail, "Shell", 56)]
                              : [(frame(0), "Ran 8 tools", 11), (tail, "Ran 1 tool", 11)]
        for (row, label, inset) in labels {
            try expect(doc.visibleRect.contains(row))
            // Crop the words only: neither the outline nor the chevron counts as a painted label.
            let crop = CGRect(x: row.minX + CGFloat(inset), y: row.midY - 5, width: 46, height: 10)
            guard let bitmap = doc.bitmapImageRepForCachingDisplay(in: crop) else { throw CheckFailure(description: "No tool row bitmap") }
            doc.effectiveAppearance.performAsCurrentDrawingAppearance { doc.cacheDisplay(in: crop, to: bitmap) }
            var ink = 0
            for y in 0..<bitmap.pixelsHigh { for x in 0..<bitmap.pixelsWide {
                if let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB), c.alphaComponent > 0.55,
                   max(c.redComponent, c.greenComponent, c.blueComponent) < 0.4 { ink += 1 }
            } }
            guard ink >= 8 else { throw CheckFailure(description: "\(label) painted only \(ink) glyph pixels on first display") }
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
        let reply = Message(role: .assistant, text: "All tools finished.\n\nDone.")
        let results = calls.map {
            Message(role: .tool, text: "", toolResult: .init(call: $0, text: "Output", outcome: "completed"))
        }
        var history = (0..<40).map { Message(role: .user, text: "Turn \($0)") } + [plan, results[0]]
        func mount(thinking: Bool) -> TranscriptScrollView {
            let view = TranscriptScrollView(state: state)
            window.contentView = view
            view.update(messages: history, jumpRequest: 0, showsThinkingIndicator: thinking,
                        activityLabel: thinking ? "Running shell" : nil)
            return view
        }
        var view = mount(thinking: true)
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
        let collapsed = state.layout.ids, pillIndex = collapsed.count - 1
        let anchor = state.layout.anchor(at: view.contentView.bounds.minY)
        try await clickHeader(pillIndex)
        let first = state.layout.ids
        try expect(first.count == collapsed.count + 1)
        func expectFooterBelowCards() throws {
            let bottom = view.topInset + state.layout.offsets.last! + state.layout.heights.last!
            try expect(view.thinkingIndicatorFrame?.minY == bottom + TranscriptLayout.spacing)
        }
        try expectFooterBelowCards() // Activity while the next shell call is running.
        history.append(contentsOf: results.dropFirst())
        view.update(messages: history, jumpRequest: 0, showsThinkingIndicator: true)
        let active = state.layout.ids
        try expect(active.starts(with: first) && active.count == collapsed.count + calls.count)
        try expectFooterBelowCards() // Reasoning after the last result.
        history.append(reply)
        view.update(messages: history, jumpRequest: 0)
        let expanded = state.layout.ids
        try expect(expanded == active + [reply.id] && view.thinkingIndicatorFrame == nil)
        try expect(!state.followsLatest && state.layout.anchor(at: view.contentView.bounds.minY) == anchor)
        try expect(view.mountedRowCount < calls.count / 2)
        let card = pillIndex + 1, headerHeight = state.layout.heights[card]
        try await clickHeader(card)
        try expect(state.expanded[expanded[card]] == true && state.layout.heights[card] > headerHeight)
        view.detach()
        view = mount(thinking: false)
        try expect(state.layout.ids == expanded && state.layout.heights[card] > headerHeight)
        try await clickHeader(pillIndex)
        try expect(state.layout.ids == collapsed + [reply.id] && state.layout.anchor(at: view.contentView.bounds.minY) == anchor)
    }
}
