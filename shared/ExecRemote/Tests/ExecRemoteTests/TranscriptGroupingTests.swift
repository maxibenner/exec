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

    func testGroupCountsOnlyVisibleActionsAndExpandsEachInResultOrder() {
        let names = ["read_file", "search_text", "shell", "edit_file", "fetch_content", "web_search", "delegate", "custom_tool"]
        let pairs = names.map { [plan($0, tool: $0), result($0)] }
        let quiet = [plan("quiet", tool: "list_files"), result("quiet")]
        let messages = pairs[0] + quiet + pairs.dropFirst().flatMap { $0 }
        let ids = names.map { "tool:result-\($0)" }
        let suffix = rows(pairs[names.count - 1])
        let group = "tool-run:result-custom_tool"
        XCTAssertEqual(suffix.map(\.id), [group])
        XCTAssertEqual(rows(messages).map(\.content), [.toolRun(count: names.count, expanded: false)])
        // Prepending older actions keeps the mounted disclosure and its open card.
        let projected = RemoteTranscriptRow.project(.object(["messages": .array(messages)]),
            expanded: [group, ids.last!], preservingRunIDs: Set(suffix.map(\.id)))
        XCTAssertEqual(projected.map(\.id), [group] + ids)
        for (index, row) in projected.dropFirst().enumerated() {
            XCTAssertEqual(row.content, .tool(call: pairs[index][0]["calls"].array[0], result: pairs[index][1],
                expanded: index == ids.count - 1, first: index == 0, last: index == ids.count - 1))
        }
    }

    func testLiveBadgeCountsOnlyFinalizedActionsAndKeepsOpenCardsAsItGrows() {
        let compact = "compaction:summary"
        let read = plan("read", tool: "read_file")
        let proposed = plan("next", tool: "delegate", text: " \t")
        let prefix = [read, result("read"), plan(compact, tool: "compact"), result(compact), proposed]
        let progress = result("next", outcome: "running")
        let badge = RemoteTranscriptRow.Content.toolRun(count: 1, expanded: false)
        XCTAssertTrue(rows([read], state: "running").isEmpty)
        for state in ["running", "awaiting_approval", "cancelling", "completed", "failed", "interrupted"] {
            XCTAssertEqual(rows(prefix + [progress], state: state).map(\.content), [badge], state)
        }
        let group = "tool-run:result-read", selected: Set<String> = [group, "tool:result-read"]
        let before = rows(prefix + [progress], state: "running", expanded: selected)
        XCTAssertEqual(before.map(\.content), [.toolRun(count: 1, expanded: true),
            .tool(call: read["calls"].array[0], result: result("read"), expanded: true)])
        let terminal = result("next", outcome: "failed")
        let after = rows(prefix + [terminal], state: "running", expanded: selected)
        XCTAssertEqual(after.map(\.id), before.map(\.id) + ["tool:result-next"])
        XCTAssertEqual(after.map(\.content), [.toolRun(count: 2, expanded: true),
            .tool(call: read["calls"].array[0], result: result("read"), expanded: true, last: false),
            .tool(call: proposed["calls"].array[0], result: terminal, expanded: false, first: false)])
    }

    func testUserTextAndImageOnlyRepliesSeparateLiveRuns() {
        let boundaries: [RemoteJSON] = [
            .object(["id": .string("next"), "role": .string("user")]),
            .object(["id": .string("reply"), "role": .string("assistant"), "text": .string("Checking again.")]),
            .object(["id": .string("image"), "role": .string("assistant"), "images": .array([.object([:])])])
        ]
        for boundary in boundaries {
            let messages = [plan("a", tool: "shell"), result("a"), boundary, plan("b", tool: "shell"), result("b")]
            let projected = rows(messages, state: "running")
            XCTAssertEqual(projected.map(\.id), ["tool-run:result-a", boundary["id"].string!, "tool-run:result-b"])
            XCTAssertEqual(projected.map(\.content), [.toolRun(count: 1, expanded: false), .message(boundary),
                                                       .toolRun(count: 1, expanded: false)])
        }
    }

    func testUnsuccessfulResultsStayInTheRunAndKeepTheirDetails() throws {
        let quiet = ["list_files", "inspect_file", "create_illustration", "wait"]
        for name in quiet + ["show_file", "generate_image", "take_screenshot", "shell"] {
            let assistant = plan("c", tool: name)
            if quiet.contains(name) {
                XCTAssertTrue(rows([assistant, result("c", details: .object(["type": .string("html"), "source": .string("private")]))]).isEmpty, name)
            }
            for outcome in ["failed", "denied", "interrupted", "not_executed"] {
                let terminal = result("c", outcome: outcome)
                let preceding = [plan("a", tool: "shell"), result("a"), plan("b", tool: "read_file"), result("b")]
                let following = [plan("d", tool: "shell"), result("d")]
                let issue = [assistant, terminal]
                for messages in [preceding + issue, issue + preceding, preceding + issue + following] {
                    let ids = messages.compactMap { $0["role"].string == "tool" ? $0["id"].string : nil }
                    let group = "tool-run:\(try XCTUnwrap(ids.first))"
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

    func testPublicationsStayAtTheirResultPositionOnceWithoutAnActionRow() {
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
            let projected = rows(messages, expanded: ["tool:result-output", "tool-run:result-a"])
            XCTAssertEqual(projected.map(\.id), ["plan-a", "tool-run:result-a", "tool:result-a", "result-output", "tool-run:result-b"], name)
            XCTAssertEqual(rows(messages, state: "running").map(\.id), ["plan-a", "tool-run:result-a", "result-output", "tool-run:result-b"], name)
            XCTAssertEqual(projected.first { $0.id == "result-output" }?.message["text"].string, expected, name)
        }
    }

    func testInlineHTMLRequiresTheMatchingCompletedPublicationAndExactBytes() {
        let source = "<p>Exact bytes.</p>\n", revision = "7b22ff7ff281599b995d4808497d7cbc1baa822a22dc60332b621172256b9676"
        let payload: [String: RemoteJSON] = ["type": .string("html"), "version": .number(1), "name": .string("chart.html"),
                                              "revision": .string(revision), "source": .string(source)]
        let args: RemoteJSON = .object(["path": .string("chart.html"), "revision": .string(revision),
                                        "title": .string("Chart"), "summary": .string("Summary")])
        let show = plan("s", tool: "show_file", arguments: args), shown = result("s", details: .object(payload))
        XCTAssertEqual(rows([show, shown]).map(\.content), [.illustration(source: source, revision: revision, caption: "Chart\nSummary")])
        for (key, value): (String, RemoteJSON) in [("type", .string("file_inspection")), ("version", .number(2)),
                ("name", .string("other.html")), ("revision", .string(String(repeating: "a", count: 64))),
                ("source", .string(source.trimmingCharacters(in: .newlines))), ("source", .null)] {
            var malformed = payload; malformed[key] = value
            XCTAssertNotNil(rows([show, result("s", details: .object(malformed))]).first?.message["text"].string, key)
        }
        for messages in [[show, result("s", outcome: "failed", details: .object(payload))],
                         [show, plan("other", tool: "inspect_file"), shown],
                         [plan("s", tool: "create_illustration", arguments: args), shown], [shown]] {
            XCTAssertFalse(rows(messages).contains { if case .illustration = $0.content { true } else { false } })
        }
    }

    func testGeneratedTileOmitsSyntheticCaptionButKeepsImageNameAndAuthoredText() {
        let asset = UUID()
        for name in ["Generated image", "Diagram"] {
            let image: RemoteJSON = .object(["id": .string(asset.uuidString), "name": .string(name)])
            let details: RemoteJSON = .object(["type": .string("image"), "origin": .string("generated"), "image": image])
            let caption = "Generated image: \(name)"
            let user: RemoteJSON = .object(["id": .string("input"), "role": .string("user"), "text": .string(caption),
                                            "images": .array([image])])
            let projected = rows([user, plan("gen", tool: "generate_image", text: caption), result("gen", details: details)])
            XCTAssertEqual(projected.map { $0.message["text"].string }, [caption, caption, ""])
            XCTAssertEqual(projected.last?.images.map(\.id), [asset])
            XCTAssertEqual(projected.last?.images.first?.name, name)
        }
    }

    func testManagedRowsBindPublicImagesWithoutDuplicatingMarkdownReferences() {
        let uploaded = UUID(), generated = UUID(), shown = UUID(), other = UUID()
        let revision = String(repeating: "a", count: 64)
        func image(_ id: UUID) -> RemoteJSON {
            .object(["id": .string(id.uuidString), "sha256": .string(revision), "width": .number(320), "height": .number(160)])
        }
        func details(_ id: UUID, _ type: String, _ origin: String = "") -> RemoteJSON {
            .object(["type": .string(type), "origin": .string(origin), "image": image(id)])
        }
        let user: RemoteJSON = .object(["id": .string("input"), "role": .string("user"), "images": .array([image(uploaded)])])
        let args: RemoteJSON = .object(["path": .string("asset:" + shown.uuidString), "revision": .string(revision)])
        let md = [shown, uploaded, generated, other, shown].map { "![Chart](asset:\($0.uuidString))" }.joined(separator: "\n\n")
        let messages = [user, plan("gen", tool: "generate_image"), result("gen", details: details(generated, "image", "generated")),
                        plan("show", tool: "show_file", arguments: args), result("show", details: details(shown, "shown_image")),
                        plan("private", tool: "inspect_file"), result("private", details: details(other, "image", "generated")),
                        plan("mismatch", tool: "show_file", arguments: args), result("mismatch", details: details(other, "shown_image")),
                        plan("reply", tool: "shell", text: md)]
        let projected = rows(messages)
        XCTAssertEqual(projected.first { $0.id == "result-show" }?.message["text"].string, "Summary")
        let images = projected.map(\.images)
        XCTAssertEqual(images.map { $0.map(\.id) }, [[uploaded], [generated], [shown], [], []])
        XCTAssertEqual(images.flatMap { $0 }.map(\.aspectRatio), [2, 2, 2])
    }

    func testScreenshotListingsAreActivityOnlyAndCapturesStayInToolCards() {
        for target in ["list_windows", "desktop", "window"] {
            let isListing = target == "list_windows"
            let assistant = plan("capture", tool: "take_screenshot", arguments: .object(["target": .string(target)]))
            let active: RemoteJSON = .object(["messages": .array([assistant]),
                "operation": .object(["state": .string("running")]), "activeToolCallID": .string("capture")])
            XCTAssertEqual(RemoteTranscriptRow.toolActivityLabel(in: active), isListing ? "Listing windows" : "Taking screenshot")
            XCTAssertTrue(RemoteTranscriptRow.project(active).isEmpty)

            let output = result("capture", details: .object(["type": .string(isListing ? "windows" : "image"), "origin": .string("screenshot")]))
            let projected = rows([assistant, output], expanded: ["tool-run:result-capture", "tool:result-capture"])
            if isListing {
                XCTAssertTrue(projected.isEmpty)
                XCTAssertEqual(rows([assistant, result("capture", outcome: "failed")]).map(\.content),
                               [.toolRun(count: 1, expanded: false)])
            } else {
                XCTAssertEqual(rows([assistant, output]).map(\.content), [.toolRun(count: 1, expanded: false)])
                XCTAssertEqual(projected.map(\.content), [.toolRun(count: 1, expanded: true),
                    .tool(call: assistant["calls"].array[0], result: output, expanded: true)])
            }
        }
        let olderListing = result("capture", details: .object(["type": .string("windows")]))
        XCTAssertTrue(rows([plan("capture", tool: "take_screenshot"), olderListing]).isEmpty)
    }
}
