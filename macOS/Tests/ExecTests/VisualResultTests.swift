import Foundation

@MainActor struct VisualResultTests {
    func onlyCompletedVisualsRender() throws {
        let widget = VisualWidget(title: "Change over time", summary: "The value increased.", html: "<output>12</output>",
                                  css: "", javascript: "", preferredHeight: 220)
        let source = try JSONDecoder().decode(AgentJSON.self, from: JSONEncoder().encode(widget))
        let marker: AgentJSON = .object(["type": .string("visual"), "version": .number(1)])
        func result(_ name: String, _ outcome: String, _ details: AgentJSON, _ args: AgentJSON) throws -> ToolResult {
            guard case .object(var snapshot) = try AgentIntegrationTests.fixture(state: "completed", result: true) else {
                throw CheckFailure(description: "Missing snapshot")
            }
            snapshot["messages"] = .array([.object([
                "id": .string(UUID().uuidString), "role": .string("assistant"), "text": .string(""),
                "calls": .array([.object(["id": .string("v"), "name": .string(name), "arguments": args])])
            ]), .object([
                "id": .string(UUID().uuidString), "role": .string("tool"), "text": .string(widget.summary),
                "callID": .string("v"), "outcome": .string(outcome), "details": details
            ])])
            var pending: [String: UUID] = [:]
            let rows = try AgentJSON.object(snapshot).decoded(AgentSnapshot.self).transcript(images: [:], pendingIDs: &pending)
            guard let rendered = rows.last?.toolResult else { throw CheckFailure(description: "Missing tool result") }
            return rendered
        }
        let valid = try result("show_visual", "completed", marker, source)
        try expect(valid.visual == widget)
        try expect(ToolPresentation(call: valid.call).inputs.isEmpty) // A pending card must not print source either.
        try expect(ToolPresentation(call: valid.call, result: valid).summary == widget.title)
        for invalid in [try result("show_visual", "failed", marker, source),
                        try result("show_visual", "running", marker, source),
                        try result("show_visual", "completed", .null, source),
                        try result("show_visual", "completed", .object(["type": .string("visual"), "version": .number(2)]), source),
                        try result("fetch_content", "completed", marker, source),
                        try result("show_visual", "completed", marker, .object([:]))] {
            try expect(invalid.visual == nil && invalid.text == widget.summary)
        }
    }
}
