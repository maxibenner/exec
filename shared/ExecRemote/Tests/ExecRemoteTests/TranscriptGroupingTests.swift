import XCTest
@testable import ExecRemote

final class TranscriptProjectionTests: XCTestCase {
    private func plan(_ id: String, tool: String, text: String = "", arguments: RemoteJSON = .object([:])) -> RemoteJSON {
        .object(["id": .string("plan-\(id)"), "role": .string("assistant"), "text": .string(text),
                 "calls": .array([.object(["id": .string(id), "name": .string(tool), "arguments": arguments])])])
    }

    private func result(_ id: String, outcome: String = "completed", details: RemoteJSON = .null) -> RemoteJSON {
        .object(["id": .string("result-\(id)"), "role": .string("tool"), "callID": .string(id),
                 "outcome": .string(outcome), "text": .string("Summary"), "details": details])
    }

    private func rows(_ messages: [RemoteJSON], state: String = "completed", expanded: Set<String> = []) -> [RemoteTranscriptRow] {
        RemoteTranscriptRow.project(.object(["messages": .array(messages), "operation": .object(["state": .string(state)])]), expanded: expanded)
    }

    func testGroupCountsAllFinalCallsAndExpandsEachInResultOrder() {
        let names = ["read_file", "list_files", "search_text", "shell", "edit_file", "fetch_content", "web_search", "delegate", "custom_tool"]
        let pairs = names.map { [plan($0, tool: $0), result($0)] }
        let messages = pairs.flatMap { $0 }
        let ids = names.map { "tool:result-\($0)" }
        let group = "tool-run:result-custom_tool"
        XCTAssertEqual(rows(messages).map(\.content), [.toolRun(count: names.count, expanded: false)])
        // Prepending older actions preserves both the group's and the children's IDs.
        XCTAssertEqual(rows(pairs.suffix(1).flatMap { $0 }).map(\.id), [group])
        let projected = rows(messages, expanded: [group, ids[2]])
        XCTAssertEqual(projected.map(\.id), [group] + ids)
        for (index, row) in projected.dropFirst().enumerated() {
            XCTAssertEqual(row.content, .tool(call: pairs[index][0]["calls"].array[0], result: pairs[index][1],
                expanded: index == 2, first: index == 0, last: index == ids.count - 1))
        }
    }

    func testSingleVisibleActionGetsADisclosureAndLiveTailWaitsForBoundary() {
        let compact = "compaction:summary"
        let read = plan("read", tool: "read_file")
        let messages = [read, result("read"), plan(compact, tool: "compact"), result(compact), plan("proposed", tool: "shell", text: " \t")]
        for state in ["running", "awaiting_approval", "cancelling"] {
            XCTAssertTrue(rows(messages, state: state).isEmpty, state)
        }
        let badge = RemoteTranscriptRow.Content.toolRun(count: 1, expanded: false)
        for state in ["completed", "failed", "interrupted"] {
            XCTAssertEqual(rows(messages, state: state).map(\.content), [badge], state)
        }
        XCTAssertEqual(rows(messages, expanded: ["tool-run:result-read"]).map(\.content), [
            .toolRun(count: 1, expanded: true), .tool(call: read["calls"].array[0], result: result("read"), expanded: false)
        ])
        let user: RemoteJSON = .object(["id": .string("next"), "role": .string("user")])
        XCTAssertEqual(rows(messages + [user], state: "running").map(\.content), [badge, .message(user)])
    }

    func testUnsuccessfulResultsStayInTheRunAndKeepTheirDetails() throws {
        let quiet = ["list_files", "inspect_file", "create_illustration", "wait"]
        for name in quiet + ["show_file", "generate_image", "take_screenshot", "shell"] {
            let assistant = plan("c", tool: name)
            if quiet.contains(name) {
                XCTAssertEqual(rows([assistant, result("c", details: .object(["type": .string("html"), "source": .string("private")]))]).map(\.content), [.toolRun(count: 1, expanded: false)], name)
            }
            for outcome in ["failed", "denied", "interrupted", "not_executed"] {
                let terminal = result("c", outcome: outcome)
                let preceding = [plan("a", tool: "shell"), result("a"), plan("b", tool: "read_file"), result("b")]
                let following = [plan("d", tool: "shell"), result("d")]
                let issue = [assistant, terminal], group = "tool-run:result-c"
                for messages in [preceding + issue, issue + preceding, preceding + issue + following] {
                    let ids = messages.compactMap { $0["role"].string == "tool" ? $0["id"].string : nil }
                    let collapsed = rows(messages, state: "running")
                    XCTAssertEqual(collapsed.map(\.id), [group])
                    XCTAssertEqual(collapsed.map(\.content), [.toolRun(count: ids.count, expanded: false)])
                    let open = rows(messages, expanded: [group, "tool:result-c"])
                    XCTAssertEqual(open.map(\.id), [group] + ids.map { "tool:\($0)" })
                    let index = try XCTUnwrap(ids.firstIndex(of: "result-c"))
                    XCTAssertEqual(open.dropFirst().first { $0.id == "tool:result-c" }?.content,
                        .tool(call: assistant["calls"].array[0], result: terminal, expanded: true,
                              first: index == 0, last: index == ids.count - 1), "\(name): \(outcome)")
                }
            }
        }
        // A page starting at a failure gains its call metadata on prepend, not a second row.
        let failure = result("c", outcome: "failed")
        XCTAssertEqual(rows([failure]).map(\.id), rows([plan("c", tool: "list_files"), failure]).map(\.id))
    }

    func testPublicationCallsAreGroupedAndTheirOutputsStayOutsideOnce() {
        for (name, kind, expected) in [("show_file", "html", "Title\nSummary"), ("show_file", "svg", "Title\nSummary"),
                                        ("show_file", "shown_image", "Title\nSummary"), ("show_html", "html", "Title\nSummary"),
                                        ("show_visual", "visual", "Title\nSummary"), ("generate_image", "image", "Generated image: Diagram")] {
            let assistant = plan("output", tool: name, arguments: .object(["title": .string("Title")]))
            let details: RemoteJSON = .object(["type": .string(kind), "image": .object(["name": .string("Diagram")]),
                                               "origin": .string("generated"), "source": .string("private source")])
            XCTAssertTrue(rows([assistant, result("output", outcome: "running", details: details)]).isEmpty, name)
            let output = result("output", details: details)
            let messages = [plan("a", tool: "read_file", text: "Checking."), result("a"), assistant, output, output,
                            plan("b", tool: "search_text"), result("b")]
            let projected = rows(messages, expanded: ["tool:result-output", "tool-run:result-output"])
            XCTAssertEqual(projected.map(\.id), ["plan-a", "tool-run:result-output", "tool:result-a", "tool:result-output", "result-output", "tool-run:result-b"], name)
            XCTAssertEqual(rows(messages, state: "running").map(\.id), ["plan-a", "tool-run:result-output", "result-output"], name)
            XCTAssertEqual(projected.first { $0.id == "result-output" }?.message["text"].string, expected, name)
        }
    }

    func testScreenshotWindowEnumerationIsAnActionButCapturesHaveALabeledFallback() {
        for target in ["list_windows", "desktop", "window"] {
            let assistant = plan("capture", tool: "take_screenshot", arguments: .object(["target": .string(target)]))
            let output = result("capture", details: .object(["type": .string(target == "list_windows" ? "windows" : "image"), "origin": .string("screenshot")]))
            let projected = rows([assistant, output], expanded: ["tool-run:result-capture", "tool:result-capture"])
            if target == "list_windows" {
                XCTAssertEqual(projected.map(\.content), [.toolRun(count: 1, expanded: true),
                    .tool(call: assistant["calls"].array[0], result: output, expanded: true)])
            } else {
                XCTAssertEqual(projected.map(\.id), ["tool-run:result-capture", "tool:result-capture", "result-capture"])
                XCTAssertEqual(projected.last?.message["text"].string, "Screenshot — preview unavailable")
            }
        }
    }
}
