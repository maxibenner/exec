import AppKit

@MainActor struct ThinkingIndicatorTests {
    func responseActivity() throws {
        guard case .object(var fields) = try AgentIntegrationTests.fixture(state: "running") else {
            throw CheckFailure(description: "Invalid thinking fixture")
        }
        let approval = fields["approval"]
        fields["approval"] = .null
        fields["activeToolCallID"] = .null
        fields["activeToolName"] = .null
        func visible() throws -> Bool {
            try AgentJSON.object(fields).decoded(AgentSnapshot.self).showsThinkingIndicator
        }
        func assistant(_ text: String, status: String) {
            fields["messages"] = .array([.object([
                "id": .string(UUID().uuidString), "role": .string("assistant"),
                "text": .string(text), "status": .string(status)
            ])])
        }
        assistant("", status: "streaming")
        try expect(visible()) // Initial reasoning placeholder.
        assistant(" \t\r\n\u{00A0}", status: "streaming")
        try expect(visible()) // Whitespace isn't visible output and must not reset the delay.
        assistant("\n\n    Answer", status: "streaming")
        try expect(!visible())
        assistant("Answer", status: "completed")
        try expect(visible()) // Between completed output and the next round.
        fields["activeToolCallID"] = .string("call")
        try expect(visible())
        fields["activeToolCallID"] = .null
        fields["activeToolName"] = .string("wait")
        try expect(visible())
        fields["activeToolName"] = .null
        fields["messages"] = .array([.object([
            "id": .string(UUID().uuidString), "role": .string("tool"),
            "text": .string("Partial result"), "outcome": .string("running")
        ])])
        try expect(visible()) // Hidden interim results do not suppress the footer.
        assistant("", status: "streaming")
        try expect(visible()) // Tool settled, next inference has no text yet.
        // Neither a pending approval nor a non-running operation may be overridden by argument generation.
        func suppressed() throws -> Bool {
            let snapshot = try AgentJSON.object(fields).decoded(AgentSnapshot.self)
            return !snapshot.showsThinkingIndicator && snapshot.toolActivityLabel == nil
        }
        fields["generatingToolArguments"] = .bool(true)
        fields["generatingIllustration"] = .bool(true)
        fields["approval"] = approval
        try expect(suppressed())
        fields["approval"] = .null
        for state in ["awaiting_approval", "cancelling", "completed", "failed", "interrupted"] {
            fields["operation"] = .object(["id": .string(UUID().uuidString), "state": .string(state)])
            try expect(suppressed())
        }
        fields["operation"] = .null
        try expect(suppressed())
    }

    func observesArgumentsAfterAtlantisParagraph() async throws {
        let id = AgentIntegrationTests.conversationID
        let paragraph = "I’ll add the history of Atlantis to the guide."
        guard case .object(var fields) = try snapshotJSON(text: paragraph),
              case .object(var assistant) = fields["messages"]?.array.first else {
            throw CheckFailure(description: "Invalid Atlantis fixture")
        }
        // A tool name without an entered call must not supply a specific label.
        fields["activeToolName"] = .string("edit_file")
        let transport = NotificationTestTransport()
        func publish(_ revision: String) async throws {
            try await transport.responses.reply(AgentAPI.path(id), .object(fields))
            try await transport.emit(.init(epoch: "test", catalog: "1", conversations: [id.uuidString.lowercased(): revision]))
        }
        try await publish("0")
        let store = ChatStore(provider: AgentAccounts(api: AgentAPI(transport: transport)))
        defer { store.closePresentation() }
        try await store.loadSession(id)
        let prose = store.messages
        try expect(prose.last?.text == paragraph && !store.showsThinkingIndicator && store.toolActivityLabel == nil)

        // The args revision arrives during an in-flight paragraph read. Its /sync suffix
        // has identical messages; only the header changes, and no later nudge should be needed.
        await transport.hold(AgentAPI.path(id, "/sync?after="))
        try await publish("1")
        try await SessionLifecycleTests.wait("in-flight paragraph refresh") { await transport.isHolding }
        fields["generatingToolArguments"] = .bool(true)
        try await publish("2")
        await transport.release()
        try await SessionLifecycleTests.wait("reasoning during edit arguments") { store.showsThinkingIndicator }
        try expect(store.messages == prose && store.toolActivityLabel == nil)

        let call = AgentJSON.object(["id": .string("edit"), "name": .string("edit_file"), "arguments": .object([
            "path": .string("guide.md"), "expected_revision": .string("new"), "old_text": .string(""), "new_text": .string("Atlantis")])])
        assistant["status"] = .string("completed")
        assistant["calls"] = .array([call])
        fields["messages"] = .array([.object(assistant)])
        fields["generatingToolArguments"] = .bool(false)
        fields["activeToolCallID"] = .string("edit")
        try await publish("3")
        try await SessionLifecycleTests.wait("entered edit") { store.toolActivityLabel == "Editing file" }
        try expect(store.showsThinkingIndicator && store.messages.last?.pendingTool?.call.id == "edit")

        fields["messages"] = .array([.object(assistant), .object([
            "id": .string(AgentIntegrationTests.toolID.uuidString), "role": .string("tool"), "callID": .string("edit"),
            "text": .string("Edited guide.md"), "outcome": .string("completed")])])
        fields["activeToolCallID"] = .null
        fields["activeToolName"] = .null
        fields["operation"] = .object(["id": .string(AgentIntegrationTests.operationID.uuidString), "state": .string("completed")])
        try await publish("4")
        try await SessionLifecycleTests.wait("terminal edit snapshot") { !store.busy }
        try expect(!store.showsThinkingIndicator && store.toolActivityLabel == nil && store.messages.last?.toolResult?.outcome == "completed")
    }

    func silenceAndBriefArgumentsStayHidden() async throws {
        guard case .object(var fields) = try snapshotJSON(text: "A visible streaming paragraph.") else {
            throw CheckFailure(description: "Invalid streaming fixture")
        }
        let store = ChatStore(provider: AgentAccounts(api: AgentAPI(transport: FakeAgentTransport())))
        defer { store.closePresentation() }
        func apply(_ generating: Bool?) throws {
            fields["generatingToolArguments"] = generating.map(AgentJSON.bool)
            try store.apply(AgentJSON.object(fields).decoded(AgentSnapshot.self))
        }
        try apply(nil) // A full snapshot from an older backend, with no further text or events.
        try await Task.sleep(for: .milliseconds(650))
        try expect(!store.showsThinkingIndicator)
        try apply(true)
        try expect(!store.showsThinkingIndicator) // Argument generation does not bypass the ordinary delay.
        try apply(false)
        try await Task.sleep(for: .milliseconds(650))
        try expect(!store.showsThinkingIndicator) // No delayed flash after the brief phase ends.
    }

    func illustrationIsOnlyLiveActivity() async throws {
        guard case .object(var fields) = try snapshotJSON(text: "I'll draw a chart.") else {
            throw CheckFailure(description: "Invalid illustration fixture")
        }
        let store = ChatStore(provider: AgentAccounts(api: AgentAPI(transport: FakeAgentTransport())))
        defer { store.closePresentation() }
        func apply() throws { try store.apply(AgentJSON.object(fields).decoded(AgentSnapshot.self)) }

        fields["activeToolName"] = .string("create_illustration")
        fields["generatingIllustration"] = .bool(true)
        try apply()
        try expect(!store.showsThinkingIndicator && store.toolActivityLabel == nil)
        let prose = store.messages
        // The paragraph is still marked streaming. Only a provider phase change starts this gap.
        fields["generatingIllustration"] = nil
        fields["responseGap"] = .bool(true)
        try apply()
        try expect(!store.showsThinkingIndicator)
        try await SessionLifecycleTests.wait("reasoning after commentary") { store.showsThinkingIndicator }
        try expect(store.toolActivityLabel == nil && store.messages == prose)

        // The function item starts before its argument bytes (or an executable call) arrive.
        fields["responseGap"] = nil
        fields["generatingToolArguments"] = .bool(true)
        fields["generatingIllustration"] = .bool(true)
        try apply()
        try expect(store.showsThinkingIndicator && store.toolActivityLabel == "Creating illustration" && store.messages == prose)
        try expect(store.toolActivity?.symbol == "chart.xyaxis.line")
        fields["activeToolCallID"] = .string("show")
        fields["activeToolName"] = .string("show_file") // Entered call outside the loaded page wins.
        try apply()
        try expect(store.toolActivityLabel == "Showing file" && store.toolActivity?.symbol == "rectangle.on.rectangle")

        fields["generatingToolArguments"] = nil
        fields["generatingIllustration"] = nil
        fields["activeToolCallID"] = .string("draw")
        fields["activeToolName"] = nil
        let call: AgentJSON = .object(["id": .string("draw"), "name": .string("create_illustration"), "arguments": .object([
            "path": .string("chart.html"), "expected_revision": .string("new"), "html": .string("<output>draft</output>")])])
        fields["messages"] = .array([.object(["id": .string(AgentIntegrationTests.assistantID.uuidString), "role": .string("assistant"),
                                             "text": .string(""), "calls": .array([call])])])
        try apply()
        try expect(store.showsThinkingIndicator && store.toolActivityLabel == "Creating illustration")
        try expect(!store.messages.contains(where: \.isVisibleInTranscript)) // No call-only assistant or pending tool row.
    }

    func activeShellContinuity() throws {
        guard case .object(var fields) = try snapshotJSON() else {
            throw CheckFailure(description: "Invalid activity fixture")
        }
        func call(_ id: String) -> AgentJSON {
            .object(["id": .string(id), "name": .string("shell"),
                     "arguments": .object(["description": .string("Check " + id)])])
        }
        fields["messages"] = .array([.object([
            "id": .string(AgentIntegrationTests.assistantID.uuidString), "role": .string("assistant"),
            "text": .string(""), "status": .string("completed"),
            "calls": .array([call("first"), call("active"), call("next")])
        ])])
        let store = ChatStore(provider: AgentAccounts(api: AgentAPI(transport: FakeAgentTransport())))
        defer { store.closePresentation() }
        func apply(_ id: AgentJSON) throws {
            fields["activeToolCallID"] = id
            try store.apply(AgentJSON.object(fields).decoded(AgentSnapshot.self))
        }
        try apply(.null)
        try expect(!store.showsThinkingIndicator && store.toolActivityLabel == nil)
        // A proposed name (even with an empty ID) must not bypass the delay.
        fields["activeToolName"] = .string("inspect_file")
        try apply(.string(""))
        try expect(!store.showsThinkingIndicator && store.toolActivityLabel == nil)
        // Header-only entry and handoff: neither call has a tool row or a
        // loaded argument dictionary. Don't wait out the pending reasoning gap.
        fields["activeToolName"] = .string("list_files")
        try apply(.string("list"))
        try expect(store.showsThinkingIndicator && store.toolActivityLabel == "Listing files")
        fields["activeToolName"] = .string("inspect_file")
        try apply(.string("inspect"))
        try expect(store.showsThinkingIndicator && store.toolActivityLabel == "Inspecting file")
        try apply(.string("active"))
        try expect(store.showsThinkingIndicator && store.toolActivityLabel == "Check active")
        try expect(store.toolActivity?.symbol == "terminal") // Matched shell call, not the stale inspect_file header.
        try apply(.null)
        try expect(store.showsThinkingIndicator && store.toolActivity == nil)
        try store.apply(snapshot(text: "Answer"))
        try expect(!store.showsThinkingIndicator)
    }

    func documentFooter() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let state = TranscriptState()
        let view = TranscriptScrollView(state: state)
        window.contentView = view
        defer { view.detach(); window.contentView = nil }
        let messages = [Message(role: .assistant, text: String(repeating: "Answer paragraph.\n\n", count: 80))]
        func update(_ visible: Bool, label: String? = nil, symbol: String? = nil) {
            view.update(messages: messages, jumpRequest: 0, bottomInset: 140, showsThinkingIndicator: visible,
                        activityLabel: label, activitySymbol: symbol)
            view.layoutSubtreeIfNeeded()
        }
        update(false)
        let originalHeight = view.documentView!.frame.height
        update(true)
        guard let footer = view.thinkingIndicatorFrame else {
            throw CheckFailure(description: "Missing transcript footer")
        }
        try expect(footer.minY == state.layout.totalHeight - 8 + view.topInset)
        try expect(footer.maxY < view.documentView!.frame.height - 140)
        try expect(view.documentView!.frame.height == originalHeight + 40)
        try expect(footer.height == 40 && footer.minX == (view.contentSize.width - state.layout.width) / 2)
        let origin = view.contentView.bounds.origin
        for label in ["Reading file", String(repeating: "A long tool description ", count: 40), nil] {
            update(true, label: label, symbol: label == nil ? nil : "doc.text")
            try expect(view.thinkingIndicatorFrame == footer)
            try expect(view.documentView!.frame.height == originalHeight + footer.height)
            try expect(view.contentView.bounds.origin == origin)
        }
        let oldY = footer.minY
        view.contentView.scroll(to: NSPoint(x: 0, y: 0))
        try expect(view.thinkingIndicatorFrame?.minY == oldY) // Document, not viewport coordinates.
        update(false)
        try expect(view.thinkingIndicatorFrame == nil)
        try expect(view.documentView!.frame.height == originalHeight)
    }

    func whitespaceOnlySteps() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let state = TranscriptState()
        let view = TranscriptScrollView(state: state)
        window.contentView = view
        defer { view.detach(); window.contentView = nil }

        let call = ToolCall(id: "edit", name: "edit_file", arguments: "{}")
        var result = ToolResult(call: call, text: "Edited Example.swift")
        result.edit = .init(path: "Example.swift", diff: "@@ -1 +1 @@\n-let value = 1\n+let value = 2")
        let edit = Message(role: .tool, text: result.text, toolResult: result)
        func update(_ messages: [Message], thinking: Bool) {
            view.update(messages: messages, jumpRequest: 0, bottomInset: 140, showsThinkingIndicator: thinking)
            view.layoutSubtreeIfNeeded()
        }
        update([edit], thinking: true)
        guard state.layout.ids.count == 1, let traceID = state.layout.ids.first, let footer = view.thinkingIndicatorFrame else {
            throw CheckFailure(description: "Expected the edit disclosure and reasoning footer")
        }
        try expect(footer.minY == view.topInset + state.layout.offsets[0] + state.layout.heights[0] + TranscriptLayout.spacing)
        var blank = Message(role: .assistant, text: " ")
        var next = Message(role: .assistant, text: "\n\n    ", status: .streaming)
        update([edit, blank, next], thinking: true)
        try expect(state.layout.ids == [traceID])
        try expect(view.thinkingIndicatorFrame == footer)

        // Those first four spaces become code indentation once text arrives.
        // An internal hard break, paragraph break, and nested code indent must also survive.
        next.text += "let value = 1\n\nFirst line.  \nSecond line.\n\n```swift\n    let nested = 2\n```"
        update([edit, blank, next], thinking: false)
        try expect(state.layout.ids == [traceID, next.id] && view.thinkingIndicatorFrame == nil)
        func text(in view: NSView) -> LinkedText.TextView? {
            (view as? LinkedText.TextView) ?? view.subviews.lazy.compactMap { text(in: $0) }.first
        }
        guard let rendered = view.documentView?.subviews.compactMap({ text(in: $0) })
            .first(where: { $0.string.contains("First line.") }) else {
            throw CheckFailure(description: "Missing streamed Markdown")
        }
        try expect(rendered.textStorage?.attribute(MarkdownText.codeSnippet, at: 0, effectiveRange: nil) != nil)
        try expect(rendered.string.contains("First line.\nSecond line."))
        try expect(rendered.string.contains("    let nested = 2"))

        blank.status = .failed
        update([edit, blank], thinking: false)
        try expect(state.layout.ids == [traceID] && view.thinkingIndicatorFrame == nil)
    }

    private func snapshotJSON(text: String = "", state: String = "running",
                              operationID: UUID = AgentIntegrationTests.operationID) throws -> AgentJSON {
        guard case .object(var fields) = try AgentIntegrationTests.fixture(state: state) else {
            throw CheckFailure(description: "Invalid thinking fixture")
        }
        fields["approval"] = .null
        fields["operation"] = .object(["id": .string(operationID.uuidString), "state": .string(state)])
        fields["messages"] = .array([.object([
            "id": .string(AgentIntegrationTests.assistantID.uuidString), "role": .string("assistant"),
            "text": .string(text), "status": .string("streaming")
        ])])
        return .object(fields)
    }

    private func snapshot(text: String = "", state: String = "running",
                          operationID: UUID = AgentIntegrationTests.operationID) throws -> AgentSnapshot {
        try snapshotJSON(text: text, state: state, operationID: operationID).decoded(AgentSnapshot.self)
    }

    func delayLifecycle() async throws {
        _ = NSApplication.shared
        let store = ChatStore(provider: AgentAccounts(api: AgentAPI(transport: FakeAgentTransport())))
        defer { store.closePresentation() }
        func mount() -> TranscriptScrollView {
            let view = TranscriptScrollView(state: TranscriptState())
            view.frame.size = NSSize(width: 700, height: 500)
            view.update(messages: store.messages, jumpRequest: 0, showsThinkingIndicator: store.showsThinkingIndicator)
            return view
        }

        try store.apply(snapshot())
        let first = mount()
        try expect(first.thinkingIndicatorFrame == nil)
        try await Task.sleep(for: .milliseconds(300))
        first.detach() // Navigation does not close the session or reset its gap.
        try store.apply(snapshot(text: "\n  ")) // Whitespace delivered in the background must not restart the delay.
        try await Task.sleep(for: .milliseconds(300))
        let returned = mount()
        try expect(returned.thinkingIndicatorFrame != nil)
        returned.detach()
        let again = mount() // Already eligible on return: no additional 0.5-second delay.
        try expect(again.thinkingIndicatorFrame != nil)
        again.detach()
        first.update(messages: [], jumpRequest: 0, showsThinkingIndicator: true)
        try expect(first.thinkingIndicatorFrame == nil) // Late updates cannot revive old views.

        try store.apply(snapshot(text: "Output"))
        try expect(!store.showsThinkingIndicator) // Activity hides synchronously.
        try store.apply(snapshot())
        try await Task.sleep(for: .milliseconds(300))
        try store.apply(snapshot(text: "More output"))
        try store.apply(snapshot()) // A real new gap needs the full delay.
        try await Task.sleep(for: .milliseconds(300))
        try expect(!store.showsThinkingIndicator) // Cancelled task cannot publish into this gap.
        try await Task.sleep(for: .milliseconds(300))
        try expect(store.showsThinkingIndicator)

        try store.apply(snapshot(operationID: UUID()))
        try expect(!store.showsThinkingIndicator) // New operation, even if terminal state was skipped.
        try store.apply(snapshot(state: "interrupted"))
        try await Task.sleep(for: .milliseconds(600))
        try expect(!store.showsThinkingIndicator)
        try store.apply(snapshot())
        store.closePresentation() // Session teardown, unlike navigation, cancels pending publication.
        try await Task.sleep(for: .milliseconds(600))
        try expect(!store.showsThinkingIndicator)
    }

    func backgroundObservation() async throws {
        let transport = FakeAgentTransport()
        let path = AgentAPI.path(AgentIntegrationTests.conversationID)
        try await transport.reply(path, snapshotJSON())
        let store = ChatStore(provider: AgentAccounts(api: AgentAPI(transport: transport)))
        defer { store.closePresentation() }
        try await store.loadSession(AgentIntegrationTests.conversationID)
        // No transcript and no getter read until after the delay.
        try await Task.sleep(for: .milliseconds(600))
        try expect(store.showsThinkingIndicator)
        try await transport.reply(path, snapshotJSON(text: "Background output"))
        for _ in 0..<200 {
            if store.messages.last?.text == "Background output" { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        try expect(store.messages.last?.text == "Background output")
        try expect(!store.showsThinkingIndicator)
        try await transport.reply(path, snapshotJSON())
        for _ in 0..<200 {
            if store.messages.last?.text == "" { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        try expect(store.messages.last?.text == "")
        try expect(!store.showsThinkingIndicator)
        try await Task.sleep(for: .milliseconds(600))
        try expect(store.showsThinkingIndicator)
    }
}
