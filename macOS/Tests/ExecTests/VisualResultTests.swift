import CryptoKit
import Foundation

@MainActor struct VisualResultTests {
    private let fallback = "The value increased."

    private func result(_ name: String, _ outcome: String?, _ details: AgentJSON, _ args: AgentJSON) throws -> ToolResult {
        guard case .object(var snapshot) = try AgentIntegrationTests.fixture(state: "completed", result: true) else {
            throw CheckFailure(description: "Missing snapshot")
        }
        snapshot["messages"] = .array([.object([
            "id": .string(UUID().uuidString), "role": .string("assistant"), "text": .string(""),
            "calls": .array([.object(["id": .string("v"), "name": .string(name), "arguments": args])])
        ]), .object([
            "id": .string(UUID().uuidString), "role": .string("tool"), "text": .string(fallback),
            "callID": .string("v"), "outcome": .optional(outcome), "details": details
        ])])
        var pending: [String: UUID] = [:]
        let rows = try AgentJSON.object(snapshot).decoded(AgentSnapshot.self).transcript(images: [:], pendingIDs: &pending)
        guard let rendered = rows.last?.toolResult else { throw CheckFailure(description: "Missing tool result") }
        return rendered
    }

    func onlyCompletedVisualsRender() throws {
        let widget = VisualWidget(title: "Change over time", summary: fallback, html: "<output>12</output>",
                                  css: "", javascript: "", preferredHeight: 220)
        let source = try JSONDecoder().decode(AgentJSON.self, from: JSONEncoder().encode(widget))
        let marker: AgentJSON = .object(["type": .string("visual"), "version": .number(1)])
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

    func onlyVerifiedHTMLPublicationsRender() throws {
        // Exactly 24 KiB in UTF-8. Character-count validation would accept an extra byte.
        let source = String(repeating: "é", count: 12 * 1024)
        func digest(_ text: String) -> String {
            SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        let revision = digest(source)
        let args: [String: AgentJSON] = ["name": .string("chart.html"), "revision": .string(revision),
            "title": .string("Chart"), "summary": .string(fallback), "preferred_height": .number(520)]
        let marker: [String: AgentJSON] = ["type": .string("html"), "version": .number(1),
            "name": .string("chart.html"), "revision": .string(revision), "source": .string(source)]
        func project(_ tool: String = "show_html", outcome: String? = "completed",
                     arguments: [String: AgentJSON] = [:], details: [String: AgentJSON] = [:]) throws -> ToolResult {
            try result(tool, outcome, .object(marker.merging(details) { $1 }), .object(args.merging(arguments) { $1 }))
        }
        let expected = VisualWidget.document(name: "chart.html", source: source, title: "Chart", summary: fallback, preferredHeight: 520)
        try expect(try project().visual == expected)
        try expect(try project(arguments: ["preferred_height": .number(180)]).visual?.preferredHeight == 180)
        try expect(try JSONDecoder().decode(VisualWidget.self, from: JSONEncoder().encode(expected)) == expected)

        let upper = AgentJSON.string(revision.uppercased()), tooLarge = AgentJSON.string(digest(source + "!"))
        let invalid = try [project("write_html"), project("read_html"), project("inspect_html"), project("show_visual"),
            project(outcome: nil), project(outcome: "running"), project(outcome: "failed"), project(outcome: "denied"),
            project(details: ["type": .string("image")]), project(details: ["type": .string("visual")]),
            project(details: ["version": .number(2)]), project(details: ["source": .null]),
            project(details: ["name": .string("other.html")]), project(details: ["source": .string("tampered")]),
            project(arguments: ["name": .string("../x.html")], details: ["name": .string("../x.html")]),
            project(arguments: ["revision": upper]), project(arguments: ["revision": upper], details: ["revision": upper]),
            project(arguments: ["revision": tooLarge], details: ["revision": tooLarge, "source": .string(source + "!")]),
            project(arguments: ["preferred_height": .number(179)]), project(arguments: ["preferred_height": .number(521)]),
            result("show_html", "completed", .null, .object(args))]
        for row in invalid { try expect(row.visual == nil && row.text == fallback) }
    }
}
