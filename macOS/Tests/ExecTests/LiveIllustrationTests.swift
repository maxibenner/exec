import AppKit

@MainActor struct LiveIllustrationTests {
    private let local = VisualWidget.LiveSource(name: "caption", kind: .text, source: "data/caption.txt")
    private let localLibrary = VisualWidget.LiveSource(name: "helper", kind: .script, source: "data/helper.js")
    private let remote = VisualWidget.LiveSource(name: "weather", kind: .text, source: "https://example.com/weather.txt")

    private func widget(_ id: UUID?, _ sources: [VisualWidget.LiveSource]) -> VisualWidget {
        .document(name: "fixture.html", source: "<!doctype html><div style='height:790px'>Fixture</div>",
                  title: "Fixture", summary: "Static fallback", preferredHeight: 180, publicationID: id, liveSources: sources)
    }

    private func wait(_ description: @autoclosure () -> String, until ready: @MainActor () async throws -> Bool) async throws {
        for _ in 0..<500 {
            if try await ready() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw CheckFailure(description: description())
    }

    func mixedSourcesAttachAutomaticallyAndRespectDenials() async throws {
        let id = UUID()
        let library = localLibrary
        func scheduler(_ widget: VisualWidget) -> LiveIllustration? {
            LiveIllustration(widget: widget, interval: .milliseconds(25), startsPaused: false, onPauseChanged: { _ in })
        }
        try expect(scheduler(widget(nil, [local])) == nil && scheduler(widget(id, [])) == nil)
        guard let live = scheduler(widget(id, [local, library, remote])) else {
            throw CheckFailure(description: "Missing verified sources")
        }
        defer { live.detach() }
        var visible = true, denied = Set([local.name, remote.name]), wrongID = false
        var calls: [String: Int] = [:], deliveries: [String] = []
        live.isVisible = { visible }
        live.deliver = { source, value in deliveries.append("\(source.name):\(value ?? "null")") }
        let read: LiveIllustration.Reader = { publication, name in
            if publication != id { wrongID = true }
            calls[name, default: 0] += 1
            if denied.contains(name) { throw AgentHTTPError(status: 403, message: "Source permission disabled") }
            return "ok"
        }

        live.attach(read)
        try await wait("Visible attach did not attempt every declared source") {
            live.failed == denied && deliveries.contains("helper:ok")
        }
        try expect(calls == [local.name: 1, library.name: 1, remote.name: 1])
        try expect(Set(deliveries) == ["caption:null", "weather:null", "helper:ok"])
        denied.remove(remote.name)
        live.retryFailed()
        try await wait("Permitted HTTPS data did not refresh independently of denied workspace data") {
            calls[remote.name, default: 0] >= 3 && live.failed == [local.name]
        }
        try expect(calls[local.name] == 2 && deliveries.contains("weather:ok"))

        visible = false
        live.visibilityChanged()
        let hidden = calls
        denied.remove(local.name)
        live.retryFailed()
        try await Task.sleep(for: .milliseconds(100)) // Several refresh ticks and an explicit retry, all hidden.
        try expect(calls == hidden && live.failed == [local.name])
        visible = true
        live.visibilityChanged()
        try await wait("Visible data did not resume on the clock") { calls[remote.name] != hidden[remote.name] }
        try expect(calls[local.name] == 2 && calls[library.name] == 1)
        live.retryFailed()
        try await wait("Explicit retry did not deliver newly permitted workspace data") { deliveries.contains("caption:ok") }
        try expect(live.failed.isEmpty && calls[library.name] == 1 && !wrongID)

        live.detach()
        let detached = calls
        try await Task.sleep(for: .milliseconds(100))
        try expect(calls == detached)
        live.attach(read)
        try await wait("Reattachment did not restart both data sources") {
            calls[local.name] != detached[local.name] && calls[remote.name] != detached[remote.name]
        }
        live.rendererFailed()
        let stopped = calls
        live.attach(read); live.resume(); live.retryFailed()
        try await Task.sleep(for: .milliseconds(100))
        try expect(live.unavailable && calls == stopped && !wrongID)
    }

    func remoteLibraryRetryAndRevocation() async throws {
        _ = NSApplication.shared
        let code = "document.querySelector('div').style.height = '1200px';"
        let library = VisualWidget.LiveSource(name: "plot", kind: .script, source: "https://example.com/plot.js",
                                              sha256: FilePublication.digest(Data(code.utf8)))
        let visual = TranscriptVisual(widget: widget(UUID(), [library, remote]), fit: .init(), liveInterval: .milliseconds(25))
        guard let live = visual.live else { throw CheckFailure(description: "Missing library owner") }
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 320, height: 180), styleMask: .borderless,
                              backing: .buffered, defer: false)
        let slot = TranscriptVisualMount.Slot(frame: window.contentView!.bounds)
        window.contentView = slot
        slot.bind(visual)
        var visible = true
        live.isVisible = { visible } // Exercise the real surfaces without depending on window occlusion.
        func surface() -> VisualWidgetSurface? { slot.subviews.first as? VisualWidgetSurface }
        var libraryReads = 0, dataReads = 0, deliveries: [String] = []
        var pending: CheckedContinuation<String, Never>?, wasCancelled: Bool?
        defer { slot.unbind(); pending?.resume(returning: "cleanup"); window.contentView = nil }
        let deliver = live.deliver
        live.deliver = { source, value in
            if source.kind == .script, let value { deliveries.append(value) }
            deliver(source, value)
        }
        let read: LiveIllustration.Reader = { _, name in
            guard name == library.name else { dataReads += 1; return "fixture" }
            libraryReads += 1
            switch libraryReads {
            case 1: throw CheckFailure(description: "Synthetic library fetch failure")
            case 2, 5:
                let result = await withCheckedContinuation { pending = $0 }
                wasCancelled = Task.isCancelled
                return result
            case 4:
                visible = false // Visibility loss discovered on return, before any notification.
                return code
            default: return code
            }
        }
        try await wait("Offline fixture did not render") { (surface()?.measuredContentSize?.height ?? 0) > 700 }
        let offlineHeight = surface()?.measuredContentSize?.height
        try expect(libraryReads == 0 && dataReads == 0)
        live.attach(read)
        try await wait("Healthy data did not refresh after the library failed") { live.failed == [library.name] && dataReads >= 3 }
        try expect(libraryReads == 1 && deliveries.isEmpty)
        live.retryFailed()
        try await wait("Library retry did not start") { pending != nil }
        visible = false
        live.visibilityChanged()
        live.retryFailed() // An offscreen retry must not release the spent attempt.
        try expect(live.failed == [library.name])
        visible = true
        let beforeRetry = dataReads
        try await wait("Data did not resume while the interrupted library awaited retry") { dataReads >= beforeRetry + 3 }
        try expect(libraryReads == 2 && deliveries.isEmpty)
        live.retryFailed()
        try await wait("Retried library did not change the illustration") { (surface()?.measuredContentSize?.height ?? 0) >= 1200 }
        pending?.resume(returning: "stale"); pending = nil
        try await wait("Scrolled-out read did not return") { wasCancelled != nil }
        try expect(wasCancelled == true && live.failed.isEmpty)
        wasCancelled = nil
        let afterRetry = dataReads
        try await wait("Data refresh stopped after library delivery") { dataReads >= afterRetry + 3 }
        try expect(libraryReads == 3 && deliveries == [code])

        weak var first = surface()
        live.stop()
        try expect(!live.unavailable && surface() != nil && surface() !== first)
        try await wait("Stop did not release the library surface and restore the offline document") {
            first == nil && surface()?.measuredContentSize?.height == offlineHeight
        }

        live.resume()
        try await wait("Offscreen library completion was not marked retryable") { live.failed == [library.name] }
        try expect(!visible && deliveries == [code])
        visible = true
        live.retryFailed()
        try await wait("Visible retry did not start a fresh read") { pending != nil }
        weak var second = surface()
        slot.unbind(); slot.bind(visual)
        try expect(surface() != nil && surface() !== second)
        live.attach(read)
        try await wait("Remounted renderer did not deliver the remote library") { deliveries == [code, code] }
        pending?.resume(returning: "stale"); pending = nil
        try await wait("Revoked read did not return") { wasCancelled != nil }
        try expect(wasCancelled == true && live.failed.isEmpty && deliveries == [code, code] && libraryReads == 6)
    }

    private func publicationRow(_ widget: VisualWidget) -> Message {
        let call = ToolCall(id: "visual", name: "show_file", arguments: "{}")
        var result = ToolResult(call: call, text: widget.summary)
        result.visual = widget
        result.outcome = "completed"
        return Message(role: .tool, text: result.text, toolResult: result)
    }

    private func findSlot(in view: NSView) -> TranscriptVisualMount.Slot? {
        if let slot = view as? TranscriptVisualMount.Slot { return slot }
        return view.subviews.lazy.compactMap { findSlot(in: $0) }.first
    }

    private func geometry(_ view: NSView?, scroll: TranscriptScrollView, window: NSWindow) -> String {
        let surface = view?.subviews.first as? VisualWidgetSurface
        return "window=\(window.isVisible)/\(window.occlusionState.rawValue), clip=\(scroll.contentView.bounds), slot=\(String(describing: view?.frame))/\(String(describing: view?.visibleRect)), measured=\(String(describing: surface?.measuredContentSize)), current=\(scroll.state.scrollView === scroll)"
    }

    private func fixtureWindow(_ transcript: TranscriptScrollView) -> NSWindow {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 580, height: 360), styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        transcript.frame = window.contentView!.bounds
        window.contentView = transcript
        window.center()
        return window
    }

    func nativeRowAttachmentAndPersistentStop() async throws {
        let id = UUID(), state = TranscriptState()
        let library = VisualWidget.LiveSource(name: "plot", kind: .script, source: "https://example.com/plot.js")
        let sources = [local, localLibrary, library, remote]
        let widget = widget(id, sources), scroll = TranscriptScrollView(state: state)
        let row = publicationRow(widget), window = fixtureWindow(scroll)
        let transport = FakeAgentTransport()
        let store = ChatStore(provider: AgentAccounts(api: AgentAPI(transport: transport)))
        defer { scroll.detach(); window.orderOut(nil); window.contentView = nil; store.closePresentation() }
        let snapshot = try AgentIntegrationTests.fixture(state: "completed", result: true).decoded(AgentSnapshot.self)
        try store.apply(snapshot)
        let path = AgentAPI.path(snapshot.id, "/illustration-source")
        try await transport.reply(path, .object(["value": .string("/* fixture */")]))
        state.readIllustrationSource = store.readIllustrationSource(_:name:)
        // Observe the broker, not a second scheduler or a test-only visibility predicate.
        func counts() async throws -> [String: Int] {
            var counts: [String: Int] = [:]
            for request in await transport.requests {
                try expect(request.method == "POST" && request.path == path)
                guard let body = request.body else { throw CheckFailure(description: "Missing illustration-source body") }
                let fields = try JSONDecoder().decode([String: String].self, from: body)
                guard let name = fields["name"], sources.contains(where: { $0.name == name }) else {
                    throw CheckFailure(description: "Broker received an undeclared source")
                }
                try expect(fields == ["publicationID": id.uuidString.lowercased(), "name": name])
                counts[name, default: 0] += 1
            }
            return counts
        }
        func expected(_ n: Int) -> [String: Int] { Dictionary(uniqueKeysWithValues: sources.map { ($0.name, n) }) }
        let visual = state.visual(for: row.id, widget: widget)
        guard let live = visual.live else { throw CheckFailure(description: "Missing live row owner") }
        // The probe is visible in a real row of the very same transcript, but not
        // the publication's row. Mounting a renderer there conveys no authority.
        let other = Message(role: .user, text: "Unrelated message")
        scroll.update(messages: [other], jumpRequest: 0)
        scroll.layoutSubtreeIfNeeded()
        guard let host = scroll.documentView?.subviews.first(where: { scroll.rowID(containing: $0) == other.id }) else {
            throw CheckFailure(description: "Missing unrelated row host")
        }
        let probe = TranscriptVisualMount.Slot(frame: host.bounds)
        host.addSubview(probe); probe.bind(visual)
        window.orderFrontRegardless()
        try await wait("Wrong-row probe was not displayed: \(geometry(probe, scroll: scroll, window: window))") {
            window.occlusionState.contains(.visible) && !probe.visibleRect.isEmpty &&
                ((probe.subviews.first as? VisualWidgetSurface)?.measuredContentSize?.height ?? 0) > 700
        }
        try expect(probe.enclosingScrollView === scroll && scroll.rowID(containing: probe) == other.id && !live.isVisible())
        let wrongRowReads = try await counts()
        try expect(wrongRowReads.isEmpty)
        probe.unbind(); probe.removeFromSuperview(); window.orderOut(nil)

        scroll.update(messages: [row], jumpRequest: 0)
        try await Task.sleep(for: .milliseconds(100))
        let hiddenReads = try await counts()
        guard let slot = findSlot(in: scroll) else { throw CheckFailure(description: "Missing production slot") }
        try expect(scroll.rowID(containing: slot) == row.id && !live.isVisible() && hiddenReads.isEmpty)
        window.orderFrontRegardless()
        var initial: [String: Int] = [:]
        try await wait("Visible production row did not auto-load all four workspace and HTTPS sources: \(geometry(slot, scroll: scroll, window: window)), visible=\(live.isVisible()), requests=\(initial), unavailable=\(live.unavailable), failures=\(live.failed), paused=\(live.paused)") {
            initial = try await counts()
            return initial == expected(1)
        }
        for _ in 0..<5 {
            slot.needsLayout = true
            scroll.refresh(); slot.layoutSubtreeIfNeeded()
        }
        try await Task.sleep(for: .milliseconds(100)) // Well inside the production 30s cadence.
        let afterLayout = try await counts()
        try expect(live.isVisible() && live.failed.isEmpty && afterLayout == expected(1))

        live.stop()
        // A different message ID forces a new owner for the same publication.
        let recycled = publicationRow(widget)
        scroll.update(messages: [recycled], jumpRequest: 0)
        guard let replacement = state.visual(for: recycled.id, widget: widget).live else { throw CheckFailure(description: "No recycled owner") }
        try await wait("Recycled paused row did not mount") { replacement.isVisible() }
        try await Task.sleep(for: .milliseconds(100))
        let pausedReads = try await counts()
        try expect(replacement !== live && pausedReads == expected(1))
        replacement.resume()
        try await wait("Resume did not restart all sources in the new guest") { try await counts() == expected(2) }
        let next = publicationRow(widget)
        scroll.update(messages: [next], jumpRequest: 0)
        try await wait("Resume preference did not survive recycling") { try await counts() == expected(3) }
    }

    func mountedOverscanAndDetachCancelReads() async throws {
        let state = TranscriptState(), widget = widget(UUID(), [local, remote])
        let row = publicationRow(widget), scroll = TranscriptScrollView(state: state)
        let window = fixtureWindow(scroll)
        var pending: [Int: CheckedContinuation<String, Never>] = [:], cancelled: [Int: Bool] = [:]
        var deliveries: [String] = [], remoteReads = 0, localReads = 0
        state.readIllustrationSource = { _, name in
            guard name == local.name else { remoteReads += 1; return "fixture" }
            localReads += 1
            let attempt = localReads
            let result = await withCheckedContinuation { pending[attempt] = $0 }
            cancelled[attempt] = Task.isCancelled
            return result
        }
        defer {
            scroll.detach(); window.orderOut(nil); window.contentView = nil
            for read in pending.values { read.resume(returning: "cleanup") }
        }
        let visual = state.visual(for: row.id, widget: widget)
        guard let live = visual.live else { throw CheckFailure(description: "Missing live owner") }
        let deliver = live.deliver
        live.deliver = { source, value in
            if source == local, let value { deliveries.append(value) }
            deliver(source, value)
        }
        window.orderFrontRegardless()
        scroll.update(messages: (0..<24).map { Message(role: .user, text: "Earlier message \($0)") } + [row], jumpRequest: 0)
        try await wait("Visible mixed row did not start workspace and HTTPS reads independently: \(geometry(findSlot(in: scroll), scroll: scroll, window: window)) counts=\(localReads)/\(remoteReads)") { pending[1] != nil && remoteReads == 1 }
        guard let slot = findSlot(in: scroll), let doc = scroll.documentView else { throw CheckFailure(description: "Missing native slot") }
        try await wait("Offline document did not render inside its fixed viewport") {
            ((slot.subviews.first as? VisualWidgetSurface)?.measuredContentSize?.height ?? 0) > 700
        }
        try expect(visual.widthFit.height == 180 && live.isVisible() && scroll.rowID(containing: slot) == row.id)
        let origin = scroll.contentView.bounds.origin
        let y = slot.convert(slot.bounds, to: doc).minY - scroll.contentView.bounds.height - 4
        scroll.withReaderScroll { scroll.contentView.scroll(to: .init(x: 0, y: y)) }
        scroll.refresh()
        guard slot.window === window, !live.isVisible() else {
            throw CheckFailure(description: "Offscreen fixture not in overscan: clip=\(scroll.contentView.bounds), slot=\(slot.frame), doc=\(doc.bounds)")
        }
        scroll.withReaderScroll { scroll.contentView.scroll(to: origin) }
        try expect(live.isVisible())
        // A noncooperative reader returns after the row is visible again.
        pending.removeValue(forKey: 1)?.resume(returning: "stale after scroll")
        try await wait("Overscan read did not return") { cancelled[1] != nil }
        try expect(cancelled[1] == true && deliveries.isEmpty)
        do {
            // Cover the illustration, not the entire transcript window.
            let coveredRect = window.convertToScreen(slot.convert(slot.bounds, to: nil)).insetBy(dx: -2, dy: -2)
            let cover = NSWindow(contentRect: coveredRect, styleMask: .borderless, backing: .buffered, defer: false)
            window.addChildWindow(cover, ordered: .above)
            cover.setFrame(coveredRect, display: true)
            cover.orderFront(nil)
            defer { window.removeChildWindow(cover); cover.orderOut(nil) }
            do { try await wait("Covered slot was reported visible") { !live.isVisible() } }
            catch {
                throw CheckFailure(description: "Child visible=\(cover.isVisible), panels=\(window.childWindows?.count ?? 0), cover=\(cover.frame), slot=\(window.convertToScreen(slot.convert(slot.visibleRect, to: nil)))")
            }
        }
        try await wait("Uncovered slot did not become visible") { live.isVisible() }
        window.orderOut(nil)
        try expect(!live.isVisible())
        window.orderFrontRegardless()
        try await wait("Window did not become visible") { live.isVisible() }
        live.stop(); live.resume()
        try await wait("Missing read before session detach") { pending[2] != nil }
        window.contentView = nil // Window detach can precede SwiftUI dismantle.
        try expect(!live.isVisible())
        let before = remoteReads
        window.contentView = scroll
        try await wait("Reattached row did not resume both reads") { pending[3] != nil && remoteReads > before }
        pending.removeValue(forKey: 3)?.resume(returning: "fresh")
        try await wait("Fresh workspace result was not delivered") { deliveries == ["fresh"] }
        pending.removeValue(forKey: 2)?.resume(returning: "stale after detach")
        try await wait("Detached read did not return") { cancelled[2] != nil }
        try expect(cancelled == [1: true, 2: true, 3: false] && deliveries == ["fresh"] && localReads == 3)
    }
}
