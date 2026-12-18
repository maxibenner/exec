import XCTest
@testable import ExecTranscript

final class ToolDisplayMetadataTests: XCTestCase {
    func testActivityLabels() {
        XCTAssertEqual(ToolActivity.label(name: "annotate_screen", description: nil), "Annotating screen")
        XCTAssertEqual(ToolActivity.label(name: "shell", description: nil), "Running shell command")
        XCTAssertEqual(ToolActivity.label(name: "shell", description: "  Check\n\tstatus  "), "Check status")
        XCTAssertEqual(ToolActivity.label(name: "generate_image", description: nil), "Generating image")
    }

    func testToolsKeepSelectorLabelsAndConciseTranscriptTitles() {
        let expected = [
            ("list_files", "List files", "folder", "List"),
            ("read_file", "Read file", "doc.text", "Read"),
            ("inspect_media", "Inspect media", "photo.on.rectangle", "Inspect media"),
            ("search_text", "Search text", "magnifyingglass", "Search"),
            ("edit_file", "Edit file", "pencil", "Edit"),
            ("shell", "Run shell command", "terminal", "Shell"),
            ("web_search", "Search the web", "globe", "Web search"),
            ("fetch_content", "Fetch web page", "doc.text", "Fetch page"),
            ("generate_image", "Generate image", "photo", "Generate image"),
            ("create_illustration", "Create Illustration", "chart.xyaxis.line", "Create Illustration"),
            ("show_file", "Show File", "rectangle.on.rectangle", "Show File"),
            ("take_screenshot", "Take screenshot", "camera", "Screenshot"),
            ("annotate_screen", "Annotate screen", "pencil.tip", "Annotate screen"),
            ("delegate", "Delegate to sub-agents", "person.2", "Sub-agent"),
            ("wait", "Wait", "stopwatch", "Wait")
        ]
        XCTAssertEqual(ToolDisplayMetadata.all.map(\.name), expected.map { $0.0 })
        for (name, label, icon, transcriptTitle) in expected {
            let metadata = ToolDisplayMetadata(name: name)
            XCTAssertEqual(metadata.id, name)
            XCTAssertEqual(metadata.label, label)
            XCTAssertEqual(metadata.icon, icon)
            XCTAssertEqual(metadata.transcriptTitle, transcriptTitle)
            // Both pending and settled cards use the same icon/title.
            let results: [ToolDisplayResult?] = [nil, .init(text: "Exact result", outcome: "completed")]
            for result in results {
                let card = ToolPresentation(name: name, arguments: "{invalid", result: result)
                XCTAssertEqual(card.title, transcriptTitle, name)
                XCTAssertEqual(card.icon, icon, name)
            }
        }
    }

    func testDynamicTranscriptTitlesAndSummariesDoNotUseSelectorLabels() {
        let single = ToolPresentation(name: "delegate", arguments: #"{"task":"Inspect files","title":"Inspection"}"#)
        XCTAssertEqual(single.title, "Sub-agent")
        XCTAssertEqual(single.summary, "Inspection")
        let batch = ToolPresentation(name: "delegate", arguments: #"{"tasks":[{"task":"Inspect files","title":"Inspection"},"Run tests"]}"#)
        XCTAssertEqual(batch.title, "Sub-agents")
        XCTAssertEqual(batch.summary, "Inspection · Run tests")
        XCTAssertEqual(batch.inputs, [.init(title: "Task 1", text: "Inspect files"), .init(title: "Task 2", text: "Run tests")])
        let shell = ToolPresentation(name: "shell", arguments: #"{"command":"swift test","description":"Run checks"}"#)
        XCTAssertEqual(shell.title, "Shell")
        XCTAssertEqual(shell.summary, "Run checks")
        XCTAssertEqual(shell.inputs, [.init(title: "Command", text: "swift test")])
    }

    func testIllustrationNeverFallsBackToDraftArgumentsOrResultText() {
        for arguments in [#"{"path":"chart.html","expected_revision":"new","html":"<output>draft</output>"}"#, #"{"html":"<output>"#] {
            for outcome in [nil, "running", "completed", "failed"] as [String?] {
                let result = outcome.map { ToolDisplayResult(text: "Tool error: <output>draft</output>", outcome: $0) }
                let draft = ToolPresentation(name: "create_illustration", arguments: arguments, result: result)
                XCTAssertNil(draft.summary)
                XCTAssertTrue(draft.inputs.isEmpty)
                XCTAssertFalse(draft.showsOutput)
                XCTAssertEqual(draft.output, "")
            }
        }
    }

    func testHTMLDraftAndPublicationShowMetadataInsteadOfRawArguments() {
        let write = #"{"name":"chart.html","expected_revision":"new","html":"<script>draw()</script>"}"#
        let publish = #"{"name":"chart.html","title":"Trend","summary":"Sales increased."}"#
        for outcome in [nil, "running", "completed", "failed"] as [String?] {
            let result = outcome.map { ToolDisplayResult(text: "Result", outcome: $0) }
            let draft = ToolPresentation(name: "write_html", arguments: write, result: result)
            XCTAssertEqual(draft.summary, "chart.html")
            XCTAssertTrue(draft.inputs.isEmpty)
            let show = ToolPresentation(name: "show_html", arguments: publish, result: result)
            XCTAssertEqual(show.summary, "Trend · chart.html")
            XCTAssertEqual(show.inputs, result == nil ? [.init(title: "Summary", text: "Sales increased.")] : [])
            for name in ["write_html", "read_html", "inspect_html", "show_html", "show_visual"] {
                XCTAssertTrue(ToolPresentation(name: name, arguments: "{<script>", result: result).inputs.isEmpty)
            }
        }
        let source = "<body>Chart</body>"
        let read = ToolPresentation(name: "read_html", arguments: #"{"name":"chart.html"}"#, result: .init(text: source))
        XCTAssertEqual(read.summary, "chart.html")
        XCTAssertEqual(read.output, source)
        XCTAssertEqual(read.outputTitle, "Draft source")
        let inspect = ToolPresentation(name: "inspect_html", arguments: #"{"name":"chart.html"}"#, result: .init(text: "No diagnostics"))
        XCTAssertEqual(inspect.summary, "chart.html")
        XCTAssertEqual(inspect.output, "No diagnostics")
    }

    func testHistoricalVisualizationStillHasMetadataButIsNotSelectable() {
        let legacy = ToolPresentation(name: "show_visual", arguments: #"{"title":"Chart","html":"<svg/>"}"#)
        XCTAssertEqual(legacy.title, "Visualization")
        XCTAssertEqual(legacy.summary, "Chart")
        XCTAssertTrue(legacy.inputs.isEmpty)
        XCTAssertFalse(ToolDisplayMetadata.all.contains { $0.name == "show_visual" })
    }

    func testUnknownToolFallbackKeepsRawNameArgumentsAndResult() {
        let name = "future_tool"
        let metadata = ToolDisplayMetadata(name: name)
        XCTAssertEqual(metadata.name, name)
        XCTAssertEqual(metadata.label, name)
        XCTAssertEqual(metadata.transcriptTitle, name)
        XCTAssertEqual(metadata.icon, "wrench")
        let card = ToolPresentation(name: name, arguments: "{invalid", result: .init(text: "Exact result", outcome: "denied"))
        XCTAssertEqual(card.title, name)
        XCTAssertEqual(card.icon, metadata.icon)
        XCTAssertEqual(card.inputs, [.init(title: "Arguments", text: "{invalid")])
        XCTAssertEqual(card.output, "Exact result")
        XCTAssertEqual(card.detail, "Denied")
        XCTAssertFalse(ToolDisplayMetadata.all.contains { $0.name == name })
    }
}
