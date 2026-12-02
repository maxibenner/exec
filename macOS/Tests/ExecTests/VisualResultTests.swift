import CryptoKit
import Foundation

@MainActor struct VisualResultTests {
    private let fallback = "The value increased."

    private func snapshot(_ name: String, _ outcome: String?, _ details: AgentJSON, _ args: AgentJSON, text: String? = nil) throws -> AgentSnapshot {
        guard case .object(var snapshot) = try AgentIntegrationTests.fixture(state: "completed", result: true) else {
            throw CheckFailure(description: "Missing snapshot")
        }
        snapshot["messages"] = .array([.object([
            "id": .string(UUID().uuidString), "role": .string("assistant"), "text": .string(""),
            "calls": .array([.object(["id": .string("v"), "name": .string(name), "arguments": args])])
        ]), .object([
            "id": .string(UUID().uuidString), "role": .string("tool"), "text": .string(text ?? fallback),
            "callID": .string("v"), "outcome": .optional(outcome), "details": details
        ])])
        return try AgentJSON.object(snapshot).decoded(AgentSnapshot.self)
    }

    private func result(_ name: String, _ outcome: String?, _ details: AgentJSON, _ args: AgentJSON) throws -> ToolResult {
        var pending: [String: UUID] = [:]
        let rows = try snapshot(name, outcome, details, args).transcript(images: [:], pendingIDs: &pending)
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

    func typedPublicationsVerifySourceAndMetadata() throws {
        let source = "e\u{301}"
        let revision = SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
        for kind in ["html", "svg"] {
            let name = "K.\(kind)"
            let args: [String: AgentJSON] = ["path": .string(name), "revision": .string(revision), "title": .string("Chart"), "summary": .string(fallback)]
            let details: [String: AgentJSON] = ["type": .string(kind), "version": .number(1), "name": .string(name), "revision": .string(revision), "source": .string(source)]
            func project(_ arguments: [String: AgentJSON] = [:], _ marker: [String: AgentJSON] = [:], outcome: String = "completed") throws -> ToolResult {
                try result("show_file", outcome, .object(details.merging(marker) { $1 }), .object(args.merging(arguments) { $1 }))
            }
            let expected: VisualWidget = kind == "svg" ? .svg(name: name, source: source, title: "Chart", summary: fallback, preferredHeight: 320)
                : .document(name: name, source: source, title: "Chart", summary: fallback, preferredHeight: 320)
            let shown = try project()
            try expect(shown.visual == expected && Message(role: .tool, text: shown.text, toolResult: shown).isVisibleInTranscript)
            // Even publication-shaped details aren't display authority on an authoring result.
            let draft = try result("create_illustration", "completed", .object(details), .object(args))
            try expect(!Message(role: .tool, text: draft.text, toolResult: draft).isVisibleInTranscript)
            try expect(try project(["preferred_height": .null]).visual == expected)
            try expect(try project(["preferred_height": .number(180)]).visual?.preferredHeight == 180)
            for row in try [project(outcome: "failed"), project(["path": .string("other." + kind)]),
                            project([:], ["source": .string("é")]), project([:], ["version": .number(2)]),
                            project([:], ["type": .string(kind == "svg" ? "html" : "svg")]),
                            project([:], ["name": .string("K." + kind)]), project(["title": .string("  ")]),
                            project(["title": .string("a\nb")]), project(["title": .string(String(repeating: "é", count: 81))]),
                            project(["source": .string("unexpected")]), project(["summary": .string("Not the result")]), project(["summary": .null]),
                            project(["preferred_height": .number(521)]), project(["revision": .string(revision.uppercased())]),
                            project(["path": .string("../" + name)], ["name": .string("../" + name)])] {
                try expect(row.visual == nil && row.shownImage == nil)
            }
        }
    }

    func onlyShownImageAuthorizesHydration() throws {
        let bytes = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGPgEpEDAABoAD1UCKP3AAAAAElFTkSuQmCC")!
        let id = UUID(), digest = FilePublication.digest(bytes)
        let ref = AgentImage(id: id, name: "Pixel.png", mediaType: "image/png", width: 1, height: 1, byteCount: bytes.count, sha256: digest)
        let image = ImageAttachment(id: id, name: ref.name, mediaType: ref.mediaType, data: bytes)
        let wire = try JSONDecoder().decode(AgentJSON.self, from: JSONEncoder().encode(ref))
        let args: [String: AgentJSON] = ["path": .string("asset:" + id.uuidString.lowercased()), "revision": .string(digest), "title": .string("Pixel"), "summary": .string(fallback)]
        let privateContent = "data:image/png;base64,private-source"
        func project(_ tool: String, _ marker: String, outcome: String = "completed", extra: [String: AgentJSON] = [:]) throws -> ([AgentImage], ToolResult) {
            let snap = try snapshot(tool, outcome, .object(["type": .string(marker), "image": wire]), .object(args.merging(extra) { $1 }),
                                    text: tool == "inspect_file" ? privateContent : fallback)
            var pending: [String: UUID] = [:]
            let rows = try snap.transcript(images: [id: image], pendingIDs: &pending)
            guard let row = rows.last, let result = row.toolResult else { throw CheckFailure(description: "Missing image row") }
            try expect(!row.text.contains(privateContent) && !result.text.contains(privateContent))
            return (snap.imageReferences, result)
        }
        let (refs, shown) = try project("show_file", "shown_image")
        try expect(refs == [ref] && shown.shownImage?.attachment == image && shown.shownImage?.title == "Pixel" && shown.shownImage?.preferredHeight == 320)
        try expect(Message(role: .tool, text: shown.text, toolResult: shown).isVisibleInTranscript)
        try expect(ChatImagePreview(published: image, label: "Pixel")?.data == bytes)
        let snap = try snapshot("show_file", "completed", .object(["type": .string("shown_image"), "image": wire]), .object(args))
        var pending: [String: UUID] = [:]
        let wrongBytes = ImageAttachment(id: id, name: ref.name, mediaType: ref.mediaType, data: Data(repeating: 0, count: bytes.count))
        for cache: [UUID: ImageAttachment] in [[:], [id: wrongBytes]] {
            let fallbackRow = try snap.transcript(images: cache, pendingIDs: &pending).last?.toolResult?.shownImage
            try expect(fallbackRow?.summary == fallback && fallbackRow?.attachment == nil)
        }
        for (refs, row) in try [project("inspect_file", "file_inspection", extra: ["source": .string(privateContent)]),
                                 project("inspect_file", "shown_image"), project("inspect_file", "image"),
                                 project("show_file", "file_inspection"), project("show_file", "image"),
                                 project("show_file", "shown_image", outcome: "running"),
                                 project("show_file", "shown_image", extra: ["path": .string("asset:" + UUID().uuidString.lowercased())]),
                                 project("show_file", "shown_image", extra: ["revision": .string(String(repeating: "a", count: 64))])] {
            try expect(refs.isEmpty && row.shownImage == nil && row.screenshot == nil && row.generatedImage == nil && row.visual == nil)
            try expect(ToolPresentation(call: row.call).inputs.isEmpty && ToolPresentation(row).inputs.isEmpty)
        }
    }

}
