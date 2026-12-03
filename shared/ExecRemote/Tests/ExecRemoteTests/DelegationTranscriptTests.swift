import XCTest
@testable import ExecRemote

final class DelegationTranscriptTests: XCTestCase {
    private let assistant: RemoteJSON = .object([
        "id": .string("assistant"), "role": .string("assistant"), "text": .string(""),
        "calls": .array([
            .object(["id": .string("delegate"), "name": .string("delegate"),
                     "arguments": .object(["tasks": .array([.string("First"), .string("Second")])])]),
            .object(["id": .string("future"), "name": .string("read_file"), "arguments": .object([:])])
        ])
    ])

    private func result(_ indices: [Int], outcome: String = "running") -> RemoteJSON {
        let children: [RemoteJSON] = indices.map { index in
            .object(["taskIndex": .number(Double(index)), "sessionId": .string("child-\(index)"),
                     "outcome": .string(index == 0 ? "failed" : "completed"),
                     "text": .string("Task \(index + 1)\nChild session: child-\(index)\n\nAnswer \(index)")])
        }
        return .object([
            "id": .string("stable-result"), "role": .string("tool"), "callID": .string("delegate"),
            "outcome": .string(outcome), "text": .string(children.compactMap { $0["text"].string }.joined(separator: "\n\n")),
            "details": .object(["type": .string("delegation"), "total": .number(2), "results": .array(children)])
        ])
    }

    private func snapshot(_ messages: [RemoteJSON], active: Bool = true) -> RemoteJSON {
        .object(["id": .string("parent"), "messages": .array(messages),
                 "activeToolCallID": active ? .string("delegate") : .null])
    }

    func testSyncReplacesMutableDelegateTailIncludingDetailsAndFinalOutcome() throws {
        func page(_ messages: [RemoteJSON], offset: Int, total: Int, reset: Bool, active: Bool) -> RemoteJSON {
            .object(["snapshot": snapshot(messages, active: active), "offset": .number(Double(offset)),
                     "total": .number(Double(total)), "reset": .bool(reset),
                     "prefix": .string(String(repeating: "a", count: 64))])
        }
        var sync = try RemoteTranscriptSync.initial(page([assistant], offset: 0, total: 1, reset: true, active: true))
        XCTAssertTrue(RemoteTranscriptRow.project(sync.snapshot).isEmpty)
        sync = try sync.refreshed(page([assistant, result([1])], offset: 0, total: 2, reset: false, active: true))
        for outcome in ["running", "completed"] {
            let message = result([0, 1], outcome: outcome)
            sync = try sync.refreshed(page([message], offset: 1, total: 2, reset: false, active: outcome == "running"))
            XCTAssertEqual(sync.snapshot["messages"].array, [assistant, message])
            let rows = RemoteTranscriptRow.project(sync.snapshot, expanded: ["tool-run:stable-result", "tool:stable-result"])
            if outcome == "running" {
                XCTAssertTrue(rows.isEmpty)
            } else {
                XCTAssertEqual(rows.map(\.id), ["tool-run:stable-result", "tool:stable-result"])
                XCTAssertEqual(rows.map(\.content), [.toolRun(count: 1, expanded: true),
                    .tool(call: assistant["calls"].array[0], result: message, expanded: true)])
            }
            XCTAssertTrue(sync.refreshPath("/sync").contains("?after=stable-result&prefix="))
        }
    }
}
