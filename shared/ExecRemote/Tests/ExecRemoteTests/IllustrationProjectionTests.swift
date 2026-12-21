import XCTest
@testable import ExecRemote

final class IllustrationProjectionTests: XCTestCase {
    private let publication = UUID()
    private let html = "<p>Exact bytes.</p>\n"
    private let revision = "7b22ff7ff281599b995d4808497d7cbc1baa822a22dc60332b621172256b9676"

    private func entry(_ name: String, _ kind: String = "image", _ location: String = "chart.png") -> RemoteJSON {
        .object(["name": .string(name), "kind": .string(kind), "source": .string(location)])
    }

    private func images(_ sources: [RemoteJSON], tool: String = "show_file", planStatus: String = "completed",
                        htmlOverride: String? = nil, duplicate: Bool = false, disabled: [String] = []) -> RemoteTranscriptRow.IllustrationImages? {
        let args: RemoteJSON = .object([tool == "show_html" ? "name" : "path": .string("chart.html"), "revision": .string(revision),
                                        "summary": .string("Summary"), "sources": .array(sources)])
        let call: RemoteJSON = .object(["id": .string("call"), "name": .string(tool), "arguments": args])
        let plan: RemoteJSON = .object(["id": .string("plan"), "role": .string("assistant"), "status": .string(planStatus), "calls": .array([call])])
        let details: RemoteJSON = .object(["type": .string("html"), "version": .number(1), "name": .string("chart.html"),
                                           "revision": .string(revision), "source": .string(htmlOverride ?? html)])
        let result: RemoteJSON = .object(["id": .string(publication.uuidString), "callID": .string("call"), "role": .string("tool"),
                                          "outcome": .string("completed"), "text": .string("Summary"), "details": details])
        var messages = [plan, result]
        if duplicate { messages.append(.object(["role": .string("user"), "id": .string(publication.uuidString.lowercased())])) }
        let snapshot: RemoteJSON = .object(["messages": .array(messages), "metadata": .object(["disabledTools": .array(disabled.map(RemoteJSON.string))])])
        return RemoteTranscriptRow.project(snapshot).compactMap(\.illustrationImages).first
    }

    func testProjectsOnlyImageNamesFromTheVerifiedCompletedPublication() throws {
        let sources = [entry("photo", "image", "https://example.org/photo.jpg"), entry("text", "text"),
                       entry("Map_2"), entry("library", "script", "library.js")]
        let manifest = try XCTUnwrap(images(sources))
        XCTAssertEqual(manifest.publicationID, publication)
        XCTAssertEqual(manifest.revision, revision)
        XCTAssertEqual(manifest.names, ["photo", "Map_2"])
        XCTAssertEqual(images(sources, disabled: ["fetch_content"])?.names, ["Map_2"])
        XCTAssertEqual(images(sources, disabled: ["read_file"])?.names, ["photo"])
        XCTAssertNil(images(sources, disabled: ["show_file"]))
        XCTAssertNil(images(sources, tool: "show_html"))
        XCTAssertNil(images(sources, planStatus: "running"))
        XCTAssertNil(images(sources, htmlOverride: html + " "))
        XCTAssertNil(images(sources, duplicate: true))
    }

    func testConversationImageDoesNotRequireWorkspaceOrNetworkReaders() {
        let asset: RemoteJSON = .object(["name": .string("photo"), "kind": .string("image"),
                                         "source": .string("asset:" + UUID().uuidString), "refresh": .bool(false)])
        XCTAssertEqual(images([asset, entry("file")], disabled: ["read_file", "fetch_content"])?.names, ["photo"])
        XCTAssertNil(images([asset], disabled: ["show_file"]))
    }

    func testAmbiguousInvalidOrOversizedManifestGrantsNoImageNames() {
        let names = (0..<12).map { "image\($0)" }
        let full = names.map { entry($0) }
        XCTAssertEqual(images(full)?.names, names)
        for bad in [full + [entry("extra")], [entry("a"), entry("a", "text")], [entry("../p.png")],
                    [entry("é")], [entry(String(repeating: "a", count: 33))], [entry("a", "image", "")],
                    [entry("a", "image", "../private.png")], [entry("a", "image", "https://user@example.org/p.png")],
                    [.object(["name": .string("a"), "kind": .string("image")])], [entry("a"), entry("bad", "other")]] {
            XCTAssertNil(images(bad))
        }
    }
}
