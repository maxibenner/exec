import XCTest
@testable import ExecRemote

final class TranscriptProjectionTests: XCTestCase {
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
