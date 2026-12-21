import CryptoKit
import Foundation
import os

@MainActor struct VisualResultTests {
    private let fallback = "The value increased."

    private func snapshot(_ messages: [AgentJSON], activeID: String? = nil) throws -> AgentSnapshot {
        guard case .object(var snapshot) = try AgentIntegrationTests.fixture(state: "completed", result: true) else {
            throw CheckFailure(description: "Missing snapshot")
        }
        snapshot["messages"] = .array(messages)
        snapshot["activeToolCallID"] = .optional(activeID)
        return try AgentJSON.object(snapshot).decoded(AgentSnapshot.self)
    }

    private func snapshot(_ name: String, _ outcome: String?, _ details: AgentJSON, _ args: AgentJSON,
                          text: String? = nil, resultID: UUID = UUID(), planStatus: String? = nil) throws -> AgentSnapshot {
        try snapshot([.object([
            "id": .string(UUID().uuidString), "role": .string("assistant"), "status": .optional(planStatus), "text": .string(""),
            "calls": .array([.object(["id": .string("v"), "name": .string(name), "arguments": args])])
        ]), .object([
            "id": .string(resultID.uuidString), "role": .string("tool"), "text": .string(text ?? fallback),
            "callID": .string("v"), "outcome": .optional(outcome), "details": details
        ])])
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
        // A legacy call is decoded as a widget, but cannot supply live access.
        guard case .object(var forged) = source else { throw CheckFailure(description: "Missing widget arguments") }
        forged["publicationID"] = .string(UUID().uuidString)
        forged["liveSources"] = .array([.object(["name": .string("data"), "kind": .string("text"), "source": .string("data.json")])])
        let legacy = try result("show_visual", "completed", marker, .object(forged))
        try expect(legacy.visual == widget && legacy.visual?.liveSources == [] && legacy.visual?.publicationID == nil)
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
        // Exactly 256 KiB in UTF-8. Character-count validation would accept an extra byte.
        let source = String(repeating: "é", count: 128 * 1024)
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

    func liveSourcesRequireVerifiedHTMLPublication() throws {
        let source = "<output>12</output>", wireID = UUID(), rowID = UUID()
        let revision = FilePublication.digest(Data(source.utf8))
        func project(_ sources: AgentJSON?, tool: String = "show_file", format: String = "html",
                     outcome: String = "completed", planStatus: String? = "completed", marker: [String: AgentJSON] = [:]) throws -> Message {
            let name = "chart." + format
            var args: [String: AgentJSON] = [tool == "show_html" ? "name" : "path": .string(name),
                "revision": .string(revision), "title": .string("Chart"), "summary": .string(fallback), "preferred_height": .number(320)]
            args["sources"] = sources
            let details: [String: AgentJSON] = ["type": .string(format), "name": .string(name), "source": .string(source),
                "version": .number(1), "revision": .string(revision)]
            let snap = try snapshot(tool, outcome, .object(details.merging(marker) { $1 }), .object(args), resultID: wireID, planStatus: planStatus)
            var pending = ["v": rowID]
            guard let row = try snap.transcript(images: [:], pendingIDs: &pending).last else { throw CheckFailure(description: "Missing row") }
            return row
        }
        func item(_ name: String, _ kind: String = "text", _ source: String = "data/metrics.json",
                  pin: AgentJSON? = nil, refresh: AgentJSON? = nil) -> AgentJSON {
            var fields: [String: AgentJSON] = ["name": .string(name), "kind": .string(kind), "source": .string(source)]
            fields["sha256"] = pin
            fields["refresh"] = refresh
            return .object(fields)
        }
        let name = "A" + String(repeating: "z", count: 31)
        let url = "https://example.com/" + String(repeating: "é", count: 1014) // Exactly 2048 UTF-8 bytes.
        let libraryURL = "https://example.com/library?version=2"
        let items = [item(name, pin: .null), item("plot-1", "image", url, pin: .null, refresh: .null),
                     item("X_y", "script", libraryURL, pin: .string(revision)), item("x_y", "script", "lib/plot.js", refresh: .null)]
        let declared = AgentJSON.array(items)
        let row = try project(declared)
        guard let widget = row.toolResult?.visual else { throw CheckFailure(description: "Missing verified HTML") }
        try expect(row.id == rowID && widget.publicationID == wireID)
        try expect(widget.liveSources == [.init(name: name, kind: .text, source: "data/metrics.json"),
            .init(name: "plot-1", kind: .image, source: url), .init(name: "X_y", kind: .script, source: libraryURL, sha256: revision),
            .init(name: "x_y", kind: .script, source: "lib/plot.js")])
        try expect(widget.liveSources.map(\.refreshes) == [true, true, false, false])
        let explicit = try project(.array([item("metrics", refresh: .bool(true)), item("photo", "image", url, refresh: .bool(false)),
                                           item("lib", "script", libraryURL, pin: .null, refresh: .bool(false))])).toolResult?.visual?.liveSources
        try expect(explicit?.map(\.refresh) == [true, false, false] && explicit?.map(\.refreshes) == [true, false, false])
        let asset = "asset:" + UUID().uuidString.lowercased()
        let photo = item("photo", "image", asset, refresh: .bool(false))
        let attached = try project(.array([photo])).toolResult?.visual?.liveSources
        try expect(attached == [.init(name: "photo", kind: .image, source: asset, refresh: false)])
        for invalid in [item("photo", "image", asset, refresh: .bool(true)), item("photo", "text", asset, refresh: .bool(false)),
                        item("photo", "image", "asset:bad", refresh: .bool(false))] {
            let row = try project(.array([invalid]))
            try expect(row.toolResult?.visual == nil)
        }
        let feedURL = "https://example.com/feed"
        for refresh: AgentJSON? in [nil, .null, .bool(false)] {
            let feed = item("updates", "stream", feedURL, pin: .null, refresh: refresh)
            let sources = try project(.array([items[0], feed])).toolResult?.visual?.liveSources
            try expect(sources?.count == 2 && sources?.last?.kind == .stream && sources?.last?.refreshes == false)
        }

        // Neither generic widget decoding nor attacker-supplied result fields convey authority.
        let offline = try JSONDecoder().decode(VisualWidget.self, from: JSONEncoder().encode(widget))
        try expect(offline.publicationID == nil && offline.liveSources.isEmpty)
        for value: AgentJSON? in [nil, .null, .array([])] {
            try expect(try project(value, marker: ["sources": declared, "publicationID": .string(wireID.uuidString)]).toolResult?.visual == offline)
        }
        for row in try [project(declared, tool: "show_html"), project(declared, tool: "inspect_file"),
                        project(declared, tool: "fetch_content"), project(declared, format: "svg"),
                        project(declared, outcome: "running"), project(declared, outcome: "failed"),
                        project(declared, planStatus: nil), project(declared, planStatus: "streaming"),
                        project(declared, planStatus: "failed"), project(declared, marker: ["source": .string("tampered")])] {
            try expect(row.toolResult?.visual == nil)
        }

        let full = items + (4..<12).map { item("data\($0)") }
        try expect(try project(.array(full)).toolResult?.visual?.liveSources.count == 12)
        let invalid: [AgentJSON] = [.object([:]), .array(full + [item("extra")]), .array([items[0], items[0]]),
            .array([items[0], .null]), .array([.object(["name": .string("x"), "kind": .string("text")])]),
            .array([.object(["name": .string("x"), "kind": .string("text"), "source": .string("x"), "extra": .null])]),
            .array([item("0bad")]), .array([item("name.dot")]), .array([item("K")]), .array([item(name + "a")]),
            .array([item("x", "Text")]), .array([item("x", "text", url + "x")]),
            .array([item("x", pin: .string(revision))]), .array([item("x", "image", url, pin: .string(revision))]),
            .array([item("x", refresh: .string("false"))]), .array([item("x", refresh: .number(1))]),
            .array([item("first", "stream", feedURL), item("second", "stream", feedURL + "/2")]),
            .array([item("x", "Stream", feedURL)]), .array([item("x", "stream", "feed.ndjson")]),
            .array([item("x", "stream", "http://example.com/feed")]), .array([item("x", "stream", "https://127.0.0.1/feed")]),
            .array([item("x", "stream", feedURL, pin: .string(revision))]), .array([item("x", "stream", feedURL, refresh: .bool(true))]),
            .array([item("x", "script", libraryURL, refresh: .bool(true))]),
            .array([item("x", "script", "lib/not-js.txt")]), .array([item("x", "script", "../lib.js")])]
        for value in invalid { try expect(try project(value).toolResult?.visual == nil) }
        for pin: AgentJSON in [.number(1), .string(""), .string(String(revision.dropLast())), .string(revision + "0"),
                               .string(revision.uppercased()), .string(String(repeating: "g", count: 64))] {
            try expect(try project(.array([item("lib", "script", libraryURL, pin: pin)])).toolResult?.visual == nil)
        }
        for bad in ["", "/etc/passwd", "../a", "dir/./a", "dir/.secret", "a//b", "a/", "a.", "dir/cOn.txt", "LPT1",
                    String(repeating: "a", count: 256), "a%2fb", "~/a", "C:\\file", "data:text/plain,x", "file:///x",
                    "http://example.com", "https:///file", "https://user:pw@example.com", "https://@example.com",
                    "https://example.com:8443", "https://example.com/a#", "https://example.com/a\\b",
                    "https://intranet.local/a", "https://127.0.0.1", "https://[::1]/a"] {
            try expect(try project(.array([items[0], item("bad", "text", bad)])).toolResult?.visual == nil)
        }
        try liveSourcesFollowRecordedBatch()
    }

    // Exercise the session-to-transport boundary without starting a service or
    // consulting any live connection/keychain configuration.
    func illustrationStreamWireContract() async throws {
        struct Fixture: AgentTransport {
            let path: String, publicationID: UUID, batches: [[Data]]
            let calls = OSAllocatedUnfairLock(initialState: 0)
            func request(_ method: String, _ path: String, body: Data?) async throws -> Data {
                throw CheckFailure(description: "Stream must use the events transport")
            }
            func events(_ method: String, _ path: String, body: Data?) -> AsyncThrowingStream<Data, Error> {
                AsyncThrowingStream { stream in
                    guard method == "POST", path == self.path, let body,
                          (try? JSONDecoder().decode([String: String].self, from: body)) ==
                              ["publicationID": publicationID.uuidString.lowercased(), "name": "updates"] else {
                        stream.finish(throwing: CheckFailure(description: "Unexpected illustration stream request")); return
                    }
                    let index = calls.withLock { n in defer { n += 1 }; return n }
                    guard batches.indices.contains(index) else {
                        stream.finish(throwing: CheckFailure(description: "Unexpected illustration stream retry")); return
                    }
                    for record in batches[index] { stream.yield(record) }
                    // Like HTTPAgentTransport, even a clean socket EOF throws if read.
                    stream.finish(throwing: ExecError("Fixture EOF"))
                }
            }
        }
        let snapshot = try AgentIntegrationTests.fixture(state: "completed", result: true).decoded(AgentSnapshot.self)
        let path = AgentAPI.path(snapshot.id, "/illustration-stream"), publicationID = UUID()
        let full = String(repeating: "é", count: 64 * 1024)
        func record(_ value: String) throws -> Data { try JSONEncoder().encode(["value": value]) }
        let end = Data(#"{"control":"end"}"#.utf8), renew = Data(#"{"control":"renew"}"#.utf8)
        let prefix = try [record(""), record(full)], next = try record("next")
        let cases: [(last: Data?, age: Duration, second: [Data]?, fails: Bool)] = [
            (end, .zero, nil, false),                   // Keep the last value; don't read EOF.
            (renew, .seconds(299), [next, end], false), // One fresh bounded request.
            (renew, .seconds(299), [next, renew], true), // Lease age resets with each request.
            (renew, .seconds(1), nil, true), (renew, .seconds(600), nil, true),
            (nil, .seconds(299), nil, true),            // Transport EOF is never a renewal.
            (Data(#"{"value":"x","control":"renew"}"#.utf8), .seconds(299), nil, true),
            (Data(#"{"control":"unknown"}"#.utf8), .seconds(299), nil, true),
            (Data(#"{"value":null}"#.utf8), .zero, nil, true), (try record(full + "!"), .zero, nil, true)
        ]
        for (last, age, second, fails) in cases {
            let batches = [prefix + (last.map { [$0] } ?? [])] + (second.map { [$0] } ?? [])
            let transport = Fixture(path: path, publicationID: publicationID, batches: batches)
            let store = ChatStore(provider: AgentAccounts(api: AgentAPI(transport: transport)))
            defer { store.closePresentation() }
            try store.apply(snapshot)
            var now = ContinuousClock.now, values: [String] = [], failed = false
            do {
                try await store.streamIllustrationSource(publicationID, name: "updates", now: { now }) { value in
                    values.append(value)
                    if value == full { now += age }
                }
            } catch is DecodingError { failed = true }
            catch is ExecError { failed = true }
            try expect(transport.calls.withLock { $0 } == batches.count && failed == fails)
            try expect(values == ["", full] + (second == nil ? [] : ["next"]))
        }

        for closeSession in [false, true] {
            let transport = Fixture(path: path, publicationID: publicationID, batches: [[next, renew]])
            let store = ChatStore(provider: AgentAccounts(api: AgentAPI(transport: transport)))
            defer { store.closePresentation() }
            try store.apply(snapshot)
            let read = Task {
                var now = ContinuousClock.now
                try await store.streamIllustrationSource(publicationID, name: "updates", now: { now }) { _ in
                    now += .seconds(299)
                    if closeSession { store.closePresentation() }
                    else { withUnsafeCurrentTask { $0?.cancel() } } // Focus lost with renew already buffered.
                }
            }
            do { try await read.value; throw CheckFailure(description: "Read survived cancellation") }
            catch is CancellationError {}
            try expect(transport.calls.withLock { $0 } == 1)
        }
    }

    private func liveSourcesFollowRecordedBatch() throws {
        let source = "<output></output>", name = "chart.html"
        let revision = FilePublication.digest(Data(source.utf8))
        let a = "\u{e9}", b = "e\u{301}"
        try expect(a == b && !a.utf8.elementsEqual(b.utf8))
        func call(_ id: String, _ path: String) -> AgentJSON {
            let item: AgentJSON = .object(["name": .string("data"), "kind": .string("text"), "source": .string(path)])
            return .object(["id": .string(id), "name": .string("show_file"), "arguments": .object([
                "path": .string(name), "revision": .string(revision), "title": .string("Chart"), "summary": .string(fallback),
                "sources": .array([item])])])
        }
        func plan(_ calls: [AgentJSON]) -> AgentJSON {
            .object(["id": .string(UUID().uuidString), "role": .string("assistant"), "text": .string(""),
                     "status": .string("completed"), "calls": .array(calls)])
        }
        func result(_ id: String, _ publication: UUID) -> AgentJSON {
            .object(["id": .string(publication.uuidString), "role": .string("tool"), "callID": .string(id),
                     "text": .string(fallback), "outcome": .string("completed"), "details": .object([
                        "type": .string("html"), "version": .number(1), "name": .string(name),
                        "revision": .string(revision), "source": .string(source)])])
        }
        var pending: [String: UUID] = [:]
        func rows(_ messages: [AgentJSON], active: String? = nil) throws -> [Message] {
            try snapshot(messages, activeID: active).transcript(images: [:], pendingIDs: &pending)
        }

        // Same source key and identical result metadata. Only the recorded slot
        // distinguishes which path the broker would read for each publication.
        let first = call(a, "one.txt"), second = call(b, "two.txt"), batch = plan([first, second])
        let id1 = UUID(), id2 = UUID(), r1 = result(a, id1), r2 = result(b, id2)
        let entered1 = try rows([batch], active: a), entered2 = try rows([batch, r1], active: b)
        let settled = try rows([batch, r1, r2])
        try expect(entered1.count == 2 && entered2.count == 3 && settled.count == 3)
        try expect(entered1[1].id == settled[1].id && entered2[2].id == settled[2].id && settled[1].id != settled[2].id)
        for (row, publication, path) in [(settled[1], id1, "one.txt"), (settled[2], id2, "two.txt")] {
            let widget = row.toolResult?.visual
            try expect(widget?.publicationID == publication && widget?.liveSources == [.init(name: "data", kind: .text, source: path)])
        }

        let user: AgentJSON = .object(["id": .string(UUID().uuidString), "role": .string("user"), "text": .string("")])
        for malformed in [[batch, r2],                         // Wrong ordinal, canonically equal ID.
                          [plan([first]), r2],                 // No byte-exact ID anywhere.
                          [plan([first]), r1, plan([second]), result(a, UUID())], // Only an earlier batch matches.
                          [plan([first]), r1, result(a, UUID())], // Beyond the end of the batch.
                          [plan([first]), user, r1], [r1]] {   // Intervening boundary or plan outside the page.
            do {
                _ = try rows(malformed)
                throw CheckFailure(description: "Accepted an unmatched publication")
            } catch is ExecError { /* Unmatched result; no projection. */ }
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
                                 project("show_file", "shown_image", extra: ["sources": .array([.object([
                                     "name": .string("data"), "kind": .string("text"), "source": .string("data.json")])])]),
                                 project("show_file", "shown_image", extra: ["path": .string("asset:" + UUID().uuidString.lowercased())]),
                                 project("show_file", "shown_image", extra: ["revision": .string(String(repeating: "a", count: 64))])] {
            try expect(refs.isEmpty && row.shownImage == nil && row.screenshot == nil && row.generatedImage == nil && row.visual == nil)
            try expect(ToolPresentation(call: row.call).inputs.isEmpty && ToolPresentation(row).inputs.isEmpty)
        }
    }

}
