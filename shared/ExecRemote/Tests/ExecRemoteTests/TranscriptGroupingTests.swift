import XCTest
@testable import ExecRemote

final class TranscriptProjectionTests: XCTestCase {
    private func plan(_ id: String, tool: String = "read_file", text: String = "") -> RemoteJSON {
        .object(["id": .string("plan-\(id)"), "role": .string("assistant"), "text": .string(text),
                 "calls": .array([.object(["id": .string(id), "name": .string(tool)])])])
    }

    private func result(_ id: String, type: String = "") -> RemoteJSON {
        .object(["id": .string("result-\(id)"), "role": .string("tool"), "callID": .string(id),
                 "outcome": .string("completed"), "text": .string("Result"), "details": .object(["type": .string(type)])])
    }

    func testReplySealsOnlyThePrecedingRunAndKeepsThePublicationInlineOnce() {
        let earlier = [plan("a", text: "I'll check."), result("a")]
        let suffix = [plan("b", tool: "show_file", text: " \n"), result("b", type: "html"),
                      plan("c", text: "Here's the chart."), result("c")]
        func rows(_ messages: [RemoteJSON], expanded: Set<String> = []) -> [RemoteTranscriptRow] {
            RemoteTranscriptRow.project(.object(["messages": .array(messages), "operation": .object(["state": .string("running")])]), expanded: expanded)
        }
        let pill = "tool-run:result-b"
        XCTAssertEqual(rows(suffix, expanded: [pill]).map(\.id), ["result-b", pill, "tool:result-b", "plan-c"])
        let history = earlier + suffix
        XCTAssertEqual(rows(history).map(\.id), ["plan-a", "result-b", pill, "plan-c"])
        let expanded = rows(history, expanded: [pill])
        XCTAssertEqual(expanded.map(\.id), ["plan-a", "result-b", pill, "tool:result-a", "tool:result-b", "plan-c"])
        XCTAssertEqual(expanded[2].content, .toolRun(count: 2, expanded: true))
        let user: RemoteJSON = .object(["role": .string("user"), "id": .string("next-user")])
        XCTAssertEqual(rows(history + [user]).suffix(3).map(\.id), ["plan-c", "tool-run:result-c", "next-user"])
    }

    func testTrailingRunWaitsThroughLiveGapsButSurvivesTerminalNoTextTurns() {
        let compact = "compaction:summary"
        let messages = [plan("read"), result("read"), plan(compact, tool: "compact"), result(compact), plan("unused", text: " \t")]
        for state in ["running", "awaiting_approval", "cancelling", "completed", "failed", "interrupted"] {
            let rows = RemoteTranscriptRow.project(.object(["messages": .array(messages), "operation": .object(["state": .string(state)])]))
            switch state {
            case "running", "awaiting_approval", "cancelling": XCTAssertTrue(rows.isEmpty, state)
            default: XCTAssertEqual(rows.map(\.content), [.toolRun(count: 1, expanded: false)], state)
            }
        }
    }

    func testPublicationFallbackRequiresCompletedExplicitCall() {
        for (name, kind, visible) in [("show_file", "html", true), ("create_illustration", "html", false),
                                      ("generate_image", "image", true), ("inspect_file", "file_inspection", false)] {
            let call: RemoteJSON = .object(["id": .string("c"), "name": .string(name)])
            let assistant: RemoteJSON = .object(["role": .string("assistant"), "id": .string("a"), "calls": .array([call])])
            for outcome in ["completed", "running", "failed"] {
                let result: RemoteJSON = .object(["role": .string("tool"), "id": .string("r"), "callID": .string("c"),
                    "outcome": .string(outcome), "text": .string("Summary"), "details": .object(["type": .string(kind), "origin": .string("generated")])])
                let snapshot: RemoteJSON = .object(["messages": .array([assistant, result]), "activeToolCallID": .string("c")])
                XCTAssertEqual(RemoteTranscriptRow.activeCall(in: snapshot), call)
                XCTAssertEqual(RemoteTranscriptRow.project(snapshot).map(\.id), visible && outcome == "completed" ? ["r"] : [])
            }
        }
    }
}
