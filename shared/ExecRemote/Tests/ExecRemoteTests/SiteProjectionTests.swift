import XCTest
@testable import ExecRemote

final class SiteProjectionTests: XCTestCase {
    private let publication = UUID()

    private func project(_ path: String, root: RemoteJSON = .null, tool: String = "show_file", planStatus: String = "completed",
                         duplicate: Bool = false, mode: String = "show", disabled: [String] = []) -> RemoteTranscriptRow.Site? {
        let call: RemoteJSON = .object(["id": .string("call"), "name": .string(tool), "arguments": .object(["path": .string(path), "mode": .string(mode)])])
        let plan: RemoteJSON = .object(["id": .string("plan"), "role": .string("assistant"), "status": .string(planStatus), "calls": .array([call])])
        let details: RemoteJSON = .object(["type": .string("site"), "path": .string(path), "root": root, "preferredHeight": .number(315)])
        let result: RemoteJSON = .object(["id": .string(publication.uuidString), "callID": .string("call"), "role": .string("tool"),
                                          "outcome": .string("completed"), "details": details])
        var messages = [plan, result]
        if duplicate { messages.append(.object(["role": .string("user"), "id": .string(publication.uuidString.lowercased())])) }
        let snapshot: RemoteJSON = .object(["messages": .array(messages), "metadata": .object(["disabledTools": .array(disabled.map(RemoteJSON.string))])])
        guard case let .site(value) = RemoteTranscriptRow.project(snapshot).first?.content else { return nil }
        return value
    }

    func testLocalOnlyProjectsResultIDAndHeight() throws {
        let site = try XCTUnwrap(project("/host/a b/index.html", root: .string("/host")))
        XCTAssertEqual(site.messageID, publication)
        XCTAssertNil(site.onlineURL)
        XCTAssertEqual(site.preferredHeight, 315)
        XCTAssertEqual(site, project("other.html", root: .string(".")))
    }

    func testOnlyBoundHTTPPublicationsNavigate() {
        let url = "https://example.org/a%20b?p=5#top"
        XCTAssertEqual(project(url)?.onlineURL?.absoluteString, url)
        XCTAssertNotNil(project("http://example.org"))
        XCTAssertNil(project("file:///host/index.html"))
        XCTAssertNil(project("javascript:alert(1)"))
        XCTAssertNil(project(url, disabled: ["show_file"]))
        XCTAssertNil(project(url, tool: "show_html"))
        XCTAssertNil(project(url, mode: "inspect"))
        XCTAssertNil(project(url, planStatus: "running"))
        XCTAssertNil(project(url, duplicate: true))
    }
}
