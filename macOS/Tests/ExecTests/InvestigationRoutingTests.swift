import AppKit

@MainActor struct InvestigationRoutingTests {
    func routesMountedText() throws {
        _ = NSApplication.shared
        let state = TranscriptState()
        let user = Message(role: .user, text: "User")
        let reply = Message(role: .assistant, text: "Reply")
        let shell = ToolCall(id: "shell", name: "shell", arguments: #"{"command":"pwd"}"#)
        let search = ToolCall(id: "search", name: "web_search", arguments: "{}")
        let read = ToolCall(id: "read", name: "read_file", arguments: #"{"path":"file"}"#)
        let source = WebSearchResult.Source(title: "Same", url: "https://example.com/")
        let result = WebSearchResult(query: "Search", answer: "Answer", sources: [source, source])
        let shellMessage = Message(role: .tool, text: "", toolResult: .init(call: shell, text: "pwd"))
        let searchMessage = Message(role: .tool, text: "", toolResult: .init(call: search, text: "", webSearch: result))
        let readMessage = Message(role: .tool, text: "", toolResult: .init(call: read, text: "Revision: rev\n1: code"))
        let plan = Message(role: .assistant, text: "", toolCalls: [shell, search, read])
        let messages = [user, plan, shellMessage, searchMessage, readMessage, reply]
        guard case .run(let run, _, _) = TranscriptItem.project(messages, expandedRuns: [])[1] else {
            throw CheckFailure(description: "Missing tool run")
        }
        state.expandedRuns = [run]
        let cards = TranscriptItem.project(messages, expandedRuns: [run]).compactMap { item -> UUID? in
            guard case .card(let id, _, _, _, _) = item else { return nil }
            state.expanded[id] = true
            return id
        }
        try expect(cards.count == 3)

        let view = TranscriptScrollView(state: state)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 900),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        defer { view.detach(); window.contentView = nil }
        view.update(messages: messages, jumpRequest: 0)
        let expected: [UUID: Set<String>] = [
            user.id: ["body"], reply.id: ["body"], cards[0]: ["tool.input.Command", "tool.output"],
            cards[1]: ["tool.search.answer", "tool.search.citation.1", "tool.search.citation.2"],
            cards[2]: ["tool.file"]
        ]
        func mountedText(in view: NSView) -> [LinkedText.TextView] {
            if let text = view as? LinkedText.TextView { return [text] }
            return view.subviews.flatMap { mountedText(in: $0) }
        }
        func checkAddresses() throws {
            view.layoutSubtreeIfNeeded()
            var actual: [UUID: Set<String>] = [:]
            for text in mountedText(in: view) {
                guard let scope = text.investigationScope, scope.controller === state.investigations else {
                    throw CheckFailure(description: "Unrouted transcript text")
                }
                try expect(actual[scope.messageID, default: []].insert(scope.surface).inserted)
                if scope.surface == "tool.file" {
                    try expect(text.layoutManager is InvestigationLayoutManager && text.string == "code")
                }
            }
            try expect(actual == expected)
        }
        try checkAddresses()
        view.toggleToolRun(run)
        // A cold snapshot has the persisted tool UUIDs rather than the live pending-row UUIDs.
        let restored = messages.map { message in
            message.role == .tool ? Message(role: .tool, text: message.text, toolResult: message.toolResult) : message
        }
        view.update(messages: restored, jumpRequest: 0)
        view.toggleToolRun(run)
        try checkAddresses()
    }
}
