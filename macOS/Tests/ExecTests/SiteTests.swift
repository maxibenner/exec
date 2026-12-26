import ExecTranscript
import WebKit

@MainActor struct SiteTests {
    func resultProjection() throws {
        let pendingID = UUID(), resultID = UUID(), path = "$SESSION/展示 deck/index.html"
        let details: AgentJSON = .object(["type": .string("site"), "path": .string(path),
                                          "root": .string("$SESSION"), "preferredHeight": .number(730)])
        func row(_ marker: AgentJSON, name: String = "show_file", outcome: String = "completed") throws -> Message {
            var snapshot = try AgentIntegrationTests.fixture(state: "completed", result: true).decoded(AgentSnapshot.self)
            let plan: AgentJSON = .object([
                "id": .string(UUID().uuidString), "role": .string("assistant"), "text": .string(""), "status": .string("completed"),
                "calls": .array([.object(["id": .string("show"), "name": .string(name), "arguments": .object(["path": .string(path)])])])
            ])
            let result: AgentJSON = .object([
                "id": .string(resultID.uuidString), "role": .string("tool"), "callID": .string("show"),
                "text": .string("Tool output"), "outcome": .string(outcome), "details": marker
            ])
            snapshot.messages = try AgentJSON.array([plan, result]).decoded([AgentMessage].self)
            var pendingIDs = ["show": pendingID]
            let messages = try snapshot.transcript(images: [:], pendingIDs: &pendingIDs)
            try expect(snapshot.imageReferences.isEmpty)
            return messages[1]
        }
        let message = try row(details)
        guard case let .site(site) = message.transcriptToolOutput else { throw CheckFailure(description: "Missing site") }
        try expect(message.id == pendingID && site.messageID == resultID)
        try expect(site.path == path && site.root == "$SESSION" && site.preferredHeight == 730)
        var layout = TranscriptLayout()
        layout.update(messages: [message], width: 640)
        try expect(layout.heights[0] >= 730)
        let minimal = try row(.object(["type": .string("site"), "path": .string("/tmp/plot.png"),
                                       "root": .null, "preferredHeight": .null]))
        try expect(minimal.isVisibleInTranscript && minimal.toolResult?.site?.preferredHeight == nil)
        for outcome in ["running", "failed", "interrupted", "denied"] {
            try expect(try !row(details, outcome: outcome).isVisibleInTranscript)
        }
        try expect(try !row(.object(["type": .string("site")])).isVisibleInTranscript)
        try expect(try !row(.object(["type": .string("html"), "path": .string(path)])).isVisibleInTranscript)
        let inspection = try row(details, name: "inspect_file")
        try expect(!inspection.isVisibleInTranscript && !inspection.text.contains("Tool output"))
    }

    func resolveSite() async throws {
        let transport = FakeAgentTransport()
        let store = ChatStore(provider: AgentAccounts(api: AgentAPI(transport: transport)))
        defer { store.closePresentation() }
        let snapshot = try AgentIntegrationTests.fixture(state: "completed", result: true).decoded(AgentSnapshot.self)
        try store.apply(snapshot)
        let endpoint = AgentAPI.path(snapshot.id, "/site")
        let online = SitePublication(messageID: UUID(), path: "https://example.invalid/deck?v=1#slide", root: nil, preferredHeight: nil)
        let direct = try await store.siteURL(for: online)
        let requests = await transport.requests
        try expect(direct.absoluteString == online.path && requests.isEmpty)
        let local = SitePublication(messageID: UUID(), path: "deck.html", root: nil, preferredHeight: nil)
        for address in ["file:///tmp/index.html", "javascript:void(0)", "https://user:pass@example.invalid", "relative.html"] {
            try await transport.reply(endpoint, .object(["url": .string(address)]))
            do {
                _ = try await store.siteURL(for: local)
                throw CheckFailure(description: "An invalid site URL reached the browser")
            } catch is ExecError {}
        }
    }

    func markdownPaths() async throws {
        let transport = FakeAgentTransport(), images = DirectMarkdownImages(), id = UUID()
        images.connect(id, transport: transport)
        defer { images.disconnect() }
        let pixel = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGPgEpEDAABoAD1UCKP3AAAAAElFTkSuQmCC"
        try await transport.reply(AgentAPI.path(id, "/markdown-image"), .object(["base64": .string(pixel)]))
        let paths = (1...149).map { "$SESSION/slides/\($0).png" } + ["/Users/me/Application Support/session/Föhn.png"]
        let markdown = paths.map { "![Slide](<\($0)>)" }.joined(separator: " ")
        let sources = MarkdownDocument.parse(markdown).flatMap(\.imageReferences).map(\.source)
        try expect(sources == paths.map(MarkdownImageSource.workspace))
        for source in sources { images.display(source) }
        try await SessionLifecycleTests.wait("Last Markdown image") {
            if case .loaded = images.state(for: sources[149]) { true } else { false }
        }
        let requests = await transport.requests
        try expect(try requests.map { try JSONDecoder().decode(AgentJSON.self, from: $0.body ?? Data())["source"].string } == paths)
    }

    /// Run with the UI checks. No external site, credentials, or live backend.
    func browserLoadsSite() async throws {
        let peer = try HTTPTestPeer { request in
            if request.hasPrefix("GET /deck/ ") {
                return HTTPTestPeer.reply("<!doctype html><style>body{margin:0;height:4000px}</style><script type=module src='./app.js'></script>")
            }
            if request.hasPrefix("GET /deck/app.js ") {
                return HTTPTestPeer.reply("""
                    const data = await (await fetch('./data.json')).json();
                    if (top === self && !window.webkit?.messageHandlers?.pageSize) document.title = data.title;
                    """, type: "text/javascript")
            }
            if request.hasPrefix("GET /deck/data.json ") { return HTTPTestPeer.reply(#"{"title":"Loaded"}"#, type: "application/json") }
            return HTTPTestPeer.reply("Not found", status: "404 Not Found")
        }
        defer { peer.close() }
        let url = URL(string: "http://127.0.0.1:\(try await peer.port())/deck/")!
        let state = TranscriptState(), site = SitePublication(messageID: UUID(), path: "$SESSION/deck/index.html",
                                                              root: "$SESSION/deck", preferredHeight: 300)
        state.siteURL = { _ in url }
        let call = ToolCall(id: "show", name: "show_file", arguments: "{}")
        let message = Message(role: .tool, text: "", toolResult: .init(call: call, text: "", site: site, outcome: "completed"))
        let transcript = TranscriptScrollView(state: state)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 360),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = transcript
        defer { transcript.detach(); window.contentView = nil }
        transcript.update(messages: [message], jumpRequest: 0)
        func findWebView(in view: NSView) -> WKWebView? {
            (view as? WKWebView) ?? view.subviews.lazy.compactMap { findWebView(in: $0) }.first
        }
        try await SessionLifecycleTests.wait("WebKit module and fetch") {
            transcript.layoutSubtreeIfNeeded()
            return findWebView(in: transcript)?.title == "Loaded"
        }
        guard let web = findWebView(in: transcript), let browser = web.navigationDelegate as? SiteBrowser else {
            throw CheckFailure(description: "Missing site browser")
        }
        try expect(!web.configuration.websiteDataStore.isPersistent && web.uiDelegate === browser.surface)
        try expect(browser.error == nil && web.url == url)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        browser.chooseDestination = { _, name in directory.appendingPathComponent(name) }
        for (name, source, expected) in [("data.json", "'./data.json'", #"{"title":"Loaded"}"#),
                                         ("export.json", "URL.createObjectURL(new Blob(['exported']))", "exported")] {
            let file = directory.appendingPathComponent(name)
            if name == "export.json" { try Data("previous".utf8).write(to: file) }
            _ = try await web.evaluateJavaScript("""
                (() => { const a = document.createElement('a'); a.href = \(source);
                    a.download = '\(name)'; document.body.append(a); a.click(); a.remove(); })()
                """)
            try await SessionLifecycleTests.wait("Download \(name)") {
                (try? String(contentsOf: file, encoding: .utf8)) == expected
            }
            try expect(browser.error == nil && web.url == url && web.title == "Loaded")
        }
        let native = NSColor.controlAccentColor.usingColorSpace(.sRGB)!
        let components = [native.redComponent, native.greenComponent, native.blueComponent]
            .map { String(Int(($0 * 255).rounded())) }.joined(separator: ", ")
        let readAccent = "getComputedStyle(document.documentElement).getPropertyValue('--exec-native-accent')"
        let initial = try await web.evaluateJavaScript(readAccent) as? String
        try expect(initial == "rgb(\(components))")
        // Simulate a stale accent without changing the machine's preferences.
        _ = try await web.evaluateJavaScript("document.documentElement.style.setProperty('--exec-native-accent', 'stale')")
        NotificationCenter.default.post(name: NSColor.systemColorsDidChangeNotification, object: nil)
        let updated = try await web.evaluateJavaScript(readAccent) as? String
        try expect(updated == initial && web.title == "Loaded")
        try expect(peer.requests.allSatisfy { !$0.lowercased().contains("authorization:") && !$0.lowercased().contains("x-exec-native-token:") })
        let features = try await web.evaluateJavaScript("[isSecureContext, typeof navigator.mediaDevices?.getUserMedia, typeof navigator.geolocation].join(',')") as? String
        try expect(features?.hasPrefix("true,") == true)
        if Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil {
            try expect(features == "true,function,object")
        }
        func waitForHeight(_ height: CGFloat) async throws {
            try await SessionLifecycleTests.wait("Inline page height \(height)") {
                transcript.layoutSubtreeIfNeeded()
                return web.bounds.height == height && (state.layout.heights.first ?? 0) > height
            }
        }
        try await waitForHeight(4000)
        try expect(state.followsLatest)
        let wheel = NSEvent(cgEvent: CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                            wheelCount: 2, wheel1: 18, wheel2: 2, wheel3: 0)!)!
        web.scrollWheel(with: wheel)
        try expect(!state.followsLatest)
        _ = try await web.evaluateJavaScript("document.body.style.height = '140px'")
        try await waitForHeight(140)
        _ = try await web.evaluateJavaScript("document.body.style.height = '970px'")
        try await waitForHeight(970)
        await browser.open(local: true) { url.appendingPathComponent("missing") }
        try await SessionLifecycleTests.wait("HTTP error") { browser.error?.contains("404") == true }
        // Even a direct URL on loopback is not a local file publication.
        await browser.open { url }
        try await SessionLifecycleTests.wait("Reload") { web.title == "Loaded" && browser.error == nil && web.url == url }
        let direct = try await web.evaluateJavaScript(readAccent) as? String
        try expect(direct == "")
    }
}
