import AppKit
import Quartz
import SwiftUI
import WebKit

@MainActor struct LiveIllustrationTests {
    private typealias Slot = TranscriptVisualMount.Slot
    // An observable, non-idempotent install: replaying the library grows the plot again.
    private let plotScript = "(() => { const p = document.querySelector('main'); p.style.height = (p.offsetHeight + 100) + 'px'; })()"

    static func publication(source: String = "<!doctype html><style>body{margin:0}</style><main style='height:790px'>Fixture</main>",
                            sources: [VisualWidget.LiveSource] = [
                                .init(name: "plot", kind: .script, source: "data/plot.js", refresh: false),
                                .init(name: "weather", kind: .text, source: "https://example.com/weather.txt", refresh: false)
                            ]) -> (VisualWidget, Message) {
        let id = UUID()
        let widget = VisualWidget.document(name: "fixture.html", source: source, title: "Fixture", summary: "Static fallback",
            preferredHeight: 180, publicationID: id, liveSources: sources)
        var result = ToolResult(call: ToolCall(id: "visual", name: "show_file", arguments: "{}"), text: widget.summary)
        result.visual = widget
        result.outcome = "completed"
        return (widget, Message(id: id, role: .tool, text: result.text, toolResult: result))
    }

    private func window() -> NSWindow {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 580, height: 360), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.center()
        return window
    }

    private func find<T: NSView>(_ type: T.Type, in root: NSView) -> T? {
        (root as? T) ?? root.subviews.lazy.compactMap { find(type, in: $0) }.first
    }

    private func mountedSlot(for row: Message, in scroll: TranscriptScrollView) async throws -> Slot {
        try await SessionLifecycleTests.wait("mount publication row") {
            scroll.layoutSubtreeIfNeeded()
            return find(Slot.self, in: scroll).map { scroll.rowID(containing: $0) == row.id } == true
        }
        guard let slot = find(Slot.self, in: scroll) else { throw CheckFailure(description: "Missing publication slot") }
        return slot
    }

    private func expectCold(_ slot: Slot) async throws {
        // Attachment can be deferred, but the cold slot must stay blank throughout layout.
        for _ in 0..<6 {
            try expect(find(NSTextField.self, in: slot) == nil && find(WKWebView.self, in: slot) == nil)
            try expect(find(VisualWidgetSurface.self, in: slot)?.measuredContentSize == nil)
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func rendered(_ slot: Slot, height: CGFloat) -> Bool {
        guard let web = find(WKWebView.self, in: slot), web.window != nil, !web.isHiddenOrHasHiddenAncestor else { return false }
        return find(VisualWidgetSurface.self, in: slot)?.measuredContentSize?.height == height
    }

    // Wrap the actual session reader and forward every delivery to WebKit. A held
    // completion can fail or return stale data even after the row is visible again.
    @MainActor final class SourceProbe {
        private(set) var calls: [String: Int] = [:], deliveries: [String: [String?]] = [:]
        private(set) var cancelled: [Bool] = []
        private var pending: CheckedContinuation<Bool, Never>?
        private var closed = false
        var waiting: Bool { pending != nil }

        init(holding held: String, state: TranscriptState, live: LiveIllustration? = nil) throws {
            guard let broker = state.readIllustrationSource else { throw CheckFailure(description: "Missing session broker") }
            state.readIllustrationSource = { [self] publication, source in
                let name = source.name
                calls[name, default: 0] += 1
                let value = try await broker(publication, source)
                guard name == held else { return value }
                guard !closed, pending == nil else { throw CheckFailure(description: "Unexpected overlapping read") }
                let fail = await withCheckedContinuation { pending = $0 }
                cancelled.append(Task.isCancelled)
                if fail { throw CancellationError() }
                return Task.isCancelled ? "stale" : value
            }
            guard let live else { return }
            let deliver = live.deliver
            live.deliver = { [self] source, value in
                deliveries[source.name, default: []].append(value)
                deliver(source, value)
            }
        }

        func finish(failing: Bool = false) {
            let read = pending
            pending = nil
            read?.resume(returning: failing)
        }

        func close() { closed = true; finish(failing: true) }
    }

    private func chartFixture(rowID: UUID, sources: [AgentJSON] = []) async throws -> SidebarCreationFixture {
        let html = "<!doctype html><style>body{margin:0}</style><main style='height:96px;background:teal'>Chart</main>"
        let revision = AgentJSON.string(FilePublication.digest(Data(html.utf8)))
        let name = AgentJSON.string("chart.html"), summary = AgentJSON.string("A chart")
        let call: AgentJSON = .object(["id": .string("chart"), "name": .string("show_file"), "arguments": .object([
            "path": name, "revision": revision, "title": .string("Chart"), "summary": summary, "sources": .array(sources)])])
        return try await SidebarCreationFixture(messages: [
            .object(["id": .string(UUID().uuidString), "role": .string("assistant"), "status": .string("completed"),
                     "text": .string(""), "calls": .array([call])]),
            .object(["id": .string(rowID.uuidString), "role": .string("tool"), "callID": .string("chart"), "outcome": .string("completed"),
                     "text": summary, "details": .object(["type": .string("html"), "version": .number(1), "name": name,
                                                        "revision": revision, "source": .string(html)])])])
    }

    func publishedHTMLRemountsAfterSessionSelection() async throws {
        let rowID = UUID(), fixture = try await chartFixture(rowID: rowID)
        defer { fixture.close() }
        let library = fixture.library, windows = fixture.windows, main = window()
        guard let id = library.currentSessionID, let otherID = try fixture.child?.decoded(AgentSnapshot.self).id else {
            throw CheckFailure(description: "Missing fixture sessions")
        }
        let host = NSHostingView(rootView: ChatWindowTestHost(library: library, windows: windows, initiallyShowsSidebar: true))
        main.setContentSize(.init(width: 900, height: 600))
        main.contentView = host
        main.center()
        main.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        defer { main.orderOut(nil); main.contentView = nil; main.close() }

        let state = windows.presentation(for: library.current)
        func chartIsVisible() -> Bool {
            guard library.currentSessionID == id, main.isKeyWindow, NSApp.isActive, state.isSelectedSession?(main) == true,
                  let scroll = state.scrollView, let slot = find(Slot.self, in: scroll), scroll.rowID(containing: slot) == rowID,
                  slot.window === main, !slot.visibleRect.isEmpty else { return false }
            return rendered(slot, height: 96) // A cached fit or a native summary isn't a visible guest.
        }
        try await SessionLifecycleTests.wait("published chart to render before leaving", until: chartIsVisible)
        windows.openSession(otherID)
        await library.waitForNavigation()
        // Wait for actual view replacement, not just the synchronous change of selection.
        try await SessionLifecycleTests.wait("other conversation to replace the chart transcript") {
            library.currentSessionID == otherID && windows.presentation(for: library.current).scrollView?.window === main &&
                find(Slot.self, in: host) == nil
        }
        windows.openSession(id)
        await library.waitForNavigation()
        try await SessionLifecycleTests.wait("published chart to render again in the selected window", until: chartIsVisible)
    }

    func liveChartSurvivesPopup(investigate: Bool) async throws {
        let rowID = UUID(), fixture = try await chartFixture(rowID: rowID, sources: [
            .object(["name": .string("plot"), "kind": .string("script"), "source": .string("plot.js")])])
        defer { fixture.close() }
        let state = fixture.windows.presentation(for: fixture.library.current), main = window()
        let id = try fixture.roots[0].decoded(AgentSnapshot.self).id
        try await fixture.transport.responses.reply(AgentAPI.path(id, "/illustration-source"), .object(["value": .string(plotScript)]))
        let probe = try SourceProbe(holding: "plot", state: state)
        defer { probe.close() }
        main.contentView = NSHostingView(rootView: ChatView(store: fixture.library, windows: fixture.windows))
        main.setContentSize(.init(width: 720, height: 600))
        main.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        defer { main.orderOut(nil); main.contentView = nil; main.close() }
        try await SessionLifecycleTests.wait("chart awaiting source in the selected window") {
            guard probe.waiting, let scroll = state.scrollView, let slot = find(Slot.self, in: scroll) else { return false }
            return rendered(slot, height: 96)
        }
        guard let scroll = state.scrollView, let slot = find(Slot.self, in: scroll), let guest = find(WKWebView.self, in: slot) else {
            throw CheckFailure(description: "Missing original publication guest")
        }
        if investigate {
            state.investigations.begin(.init(messageID: rowID, surface: "body", range: NSRange(location: 0, length: 5), quote: "Chart"))
        } else {
            let (image, png) = try MediaPopupPaneTests.fixtureImage()
            state.showImage(.init(image: image, label: "Fixture", data: png, filename: "fixture.png"))
            try await SessionLifecycleTests.wait("Quick Look presents the image") {
                QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared()?.isVisible == true
            }
            guard let panel = QLPreviewPanel.shared() else { throw CheckFailure(description: "Missing Quick Look panel") }
            defer { if panel.isVisible { panel.close() } }
            try await SessionLifecycleTests.wait("unfocused chart suspends behind Quick Look") {
                !main.isKeyWindow && guest.window == nil
            }
            probe.finish()
            panel.close()
            try await SessionLifecycleTests.wait("chart retries cancelled source after Quick Look") {
                main.isKeyWindow && probe.cancelled == [true] && probe.waiting
            }
            probe.finish()
            try await SessionLifecycleTests.wait("chart renders after closing Quick Look") {
                state.preview == nil && main.isKeyWindow && rendered(slot, height: 196)
            }
            return
        }
        func paneBlocksPointer() -> Bool {
            scroll.cursorExclusionsInWindow.contains { $0.contains(slot.convert(slot.bounds, to: nil)) }
        }
        try await SessionLifecycleTests.wait("popup owns input in the same key window") {
            paneBlocksPointer() && NSApp.keyWindow === main && main.attachedSheet == nil &&
                (main.firstResponder as? NSTextView)?.isFieldEditor == true
        }
        probe.finish()
        try await SessionLifecycleTests.wait("original WebKit guest installs the in-flight source behind the popup") {
            paneBlocksPointer() && guest.window === main && find(WKWebView.self, in: slot) === guest && rendered(slot, height: 196)
        }
        try expect(probe.calls == ["plot": 1] && probe.cancelled == [false])

        // Keeping an in-pane popup open is not an exemption from genuine focus loss.
        let other = window()
        defer { other.close() }
        other.makeKeyAndOrderFront(nil)
        try await SessionLifecycleTests.wait("non-key popup window suspends the chart") {
            NSApp.keyWindow === other && paneBlocksPointer() && guest.window == nil
        }
        main.makeKeyAndOrderFront(nil)
        try await SessionLifecycleTests.wait("focused popup window resumes the chart") { paneBlocksPointer() && rendered(slot, height: 196) }
        let resumed = find(WKWebView.self, in: slot)
        state.investigations.dismiss()
        try await SessionLifecycleTests.wait("dismissing the popup preserves the resumed guest") {
            !paneBlocksPointer() && resumed?.window === main && rendered(slot, height: 196)
        }
        try expect(probe.calls == ["plot": 1])
    }

    func delayedMapFitsAcrossWidthAndRemount() async throws {
        let fixture = try await SidebarCreationFixture()
        defer { fixture.close() }
        let state = fixture.windows.presentation(for: fixture.library.current), main = window()
        fixture.windows.mainWindow = main
        let scroll = TranscriptScrollView(state: state)
        scroll.frame = main.contentLayoutRect
        main.contentView = scroll
        main.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        defer { scroll.detach(); main.contentView = nil; main.close() }

        // The real source reader delivers the map data after the short fallback is already painted.
        let (_, row) = Self.publication(source: """
            <!doctype html><style>main {height:96px} svg {display:block;width:100%;height:auto}</style>
            <main>Map pending</main><script>
              addEventListener('exec-source', ({detail}) => {
                if (detail.name === 'map' && detail.value === 'ready') document.querySelector('main').outerHTML =
                  '<svg viewBox="0 0 200 100"><rect width="200" height="100" fill="teal"/></svg>';
              });
            </script>
            """, sources: [.init(name: "map", kind: .text, source: "map.txt", refresh: false)])
        let id = try fixture.roots[0].decoded(AgentSnapshot.self).id
        try await fixture.transport.responses.reply(AgentAPI.path(id, "/illustration-source"), .object(["value": .string("ready")]))
        let reads = try SourceProbe(holding: "map", state: state)
        defer { reads.close() }
        let caption = Message(role: .assistant, text: "Text following the map.")

        func waitForFit(mapReady: Bool, wide: Bool) async throws {
            try await SessionLifecycleTests.wait("\(mapReady ? "map" : "fallback") and following text to fit at \(wide ? "wide" : "narrow") width") {
                scroll.layoutSubtreeIfNeeded()
                guard let doc = scroll.documentView, let slot = find(Slot.self, in: doc), scroll.rowID(containing: slot) == row.id,
                      let guest = find(WKWebView.self, in: slot), guest.window === main, !guest.isHiddenOrHasHiddenAncestor,
                      let text = doc.subviews.first(where: { scroll.rowID(containing: $0) == caption.id }) else { return false }
                let rect = guest.convert(guest.bounds, to: doc)
                let expected = mapReady ? ceil(rect.width / 2) : 96
                return (rect.width > 450) == wide && abs(rect.height - expected) <= 1 &&
                    abs(text.frame.minY - rect.maxY - TranscriptLayout.spacing) <= 1
            }
        }
        func deliverMap(wide: Bool) async throws {
            try await waitForFit(mapReady: false, wide: wide)
            try await SessionLifecycleTests.wait("eligible mount requested the map") { reads.waiting }
            reads.finish()
            try await waitForFit(mapReady: true, wide: wide)
        }

        scroll.update(messages: [row, caption], jumpRequest: 0)
        try await deliverMap(wide: true)
        main.setContentSize(.init(width: 440, height: 360))
        try await waitForFit(mapReady: true, wide: false)
        scroll.update(messages: [caption], jumpRequest: 0)
        try await SessionLifecycleTests.wait("map row actually dismantled") { find(Slot.self, in: scroll) == nil }
        // A fit cached at the narrow width cannot stand in for the remounted, newly delivered map.
        main.setContentSize(.init(width: 580, height: 360))
        scroll.update(messages: [row, caption], jumpRequest: 0)
        try await deliverMap(wide: true)
    }

    func nativeFocusAndViewport() async throws {
        // Temporary workspace/preferences, in-memory service (including illustration-source).
        let fixture = try await SidebarCreationFixture()
        defer { fixture.close() }
        let windows = fixture.windows, main = window(), id = try fixture.roots[0].decoded(AgentSnapshot.self).id
        windows.mainWindow = main
        defer { main.close() }
        main.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        let state = windows.presentation(for: fixture.library.current)
        windows.detach(id)
        defer { windows.attach(id) }
        try await SessionLifecycleTests.wait("actual detached session key") {
            NSApp.isActive && windows.activeDetachedID == id && NSApp.keyWindow !== main
        }
        guard let detached = NSApp.keyWindow else { throw CheckFailure(description: "Missing detached key window") }
        main.makeKeyAndOrderFront(nil)
        try await SessionLifecycleTests.wait("main key") { NSApp.keyWindow === main }

        let (widget, row) = Self.publication(), scroll = TranscriptScrollView(state: state)
        scroll.frame = detached.contentLayoutRect
        detached.contentView = scroll
        defer { scroll.detach(); detached.contentView = nil }
        let visual = state.visual(for: row.id, widget: widget)
        guard let live = visual.live else { throw CheckFailure(description: "Missing live publication") }
        let path = AgentAPI.path(id, "/illustration-source")
        try await fixture.transport.responses.reply(path, .object(["value": .string(plotScript)]))
        let probe = try SourceProbe(holding: "weather", state: state, live: live)
        defer { probe.close() }
        scroll.update(messages: (0..<40).map { Message(role: .user, text: "Earlier message \($0)") } + [row], jumpRequest: state.jumpRequest + 1)
        let slot = try await mountedSlot(for: row, in: scroll)
        guard let doc = scroll.documentView else { throw CheckFailure(description: "Missing transcript document") }
        try await SessionLifecycleTests.wait("mounted, onscreen row in non-key session") {
            slot.window === detached && detached.occlusionState.contains(.visible) && main.isKeyWindow && !slot.visibleRect.isEmpty
        }
        try await expectCold(slot)
        try expect(!live.isVisible() && probe.calls.isEmpty)

        let origin = scroll.contentView.bounds.origin
        var overscan: NSPoint { .init(x: origin.x, y: slot.convert(slot.bounds, to: doc).minY - scroll.contentView.bounds.height - 4) }
        func move(_ point: NSPoint) { scroll.withReaderScroll { scroll.contentView.scroll(to: point) }; scroll.refresh() }
        move(overscan)
        detached.makeKeyAndOrderFront(nil)
        try await SessionLifecycleTests.wait("mounted overscan row in key session") {
            detached.isKeyWindow && windows.activeDetachedID == id && slot.window === detached && slot.visibleRect.isEmpty
        }
        try await expectCold(slot)
        try expect(!live.isVisible() && probe.calls.isEmpty)

        move(origin)
        try await SessionLifecycleTests.wait("exposed guest executed the workspace library while HTTPS is pending") {
            live.isVisible() && probe.waiting && rendered(slot, height: 890)
        }
        guard let guest = find(WKWebView.self, in: slot) else { throw CheckFailure(description: "Missing eligible WebKit guest") }
        try expect(probe.calls == ["plot": 1, "weather": 1])
        try await fixture.transport.responses.reply(path, .object(["value": .string("fresh")]))

        main.makeKeyAndOrderFront(nil)
        try await SessionLifecycleTests.wait("blur suspended WebKit without unmounting the row") {
            main.isKeyWindow && slot.window === detached && !slot.visibleRect.isEmpty && guest.window == nil && !live.isVisible()
        }
        detached.makeKeyAndOrderFront(nil)
        try await SessionLifecycleTests.wait("focus rebuilt the guest with the cached library") {
            detached.isKeyWindow && find(WKWebView.self, in: slot) !== guest && rendered(slot, height: 890)
        }
        probe.finish(failing: true) // Late cancellation is not a null delivery to the refocused guest.
        try await SessionLifecycleTests.wait("retry after blur") { probe.cancelled == [true] && probe.waiting }

        let visibleOrigin = scroll.contentView.bounds.origin
        move(overscan)
        try await SessionLifecycleTests.wait("leaving viewport suspended a previously measured guest") {
            detached.isKeyWindow && slot.window === detached && slot.visibleRect.isEmpty && guest.window == nil && !live.isVisible()
        }
        probe.finish() // A noncooperative stale result while suspended is discarded too.
        try await SessionLifecycleTests.wait("overscan cancelled HTTPS") { probe.cancelled == [true, true] }
        try expect(probe.calls == ["plot": 1, "weather": 2] && probe.deliveries == ["plot": [plotScript]])
        move(visibleOrigin)
        try await SessionLifecycleTests.wait("viewport restored WebKit and retried HTTPS") {
            probe.waiting && find(WKWebView.self, in: slot) !== guest && rendered(slot, height: 890)
        }
        probe.finish()
        try await SessionLifecycleTests.wait("only fresh data delivered, no library replay") {
            probe.deliveries == ["plot": [plotScript], "weather": ["fresh"]] && probe.cancelled == [true, true, false]
        }
        let requests = await fixture.transport.responses.requests.filter { $0.path.hasSuffix("/illustration-source") }
        var counts: [String: Int] = [:]
        for request in requests {
            try expect(request.method == "POST" && request.path == path)
            let body = try JSONDecoder().decode([String: String].self, from: request.body ?? Data())
            guard let name = body["name"] else { throw CheckFailure(description: "Unnamed broker request") }
            try expect(body == ["publicationID": row.id.uuidString.lowercased(), "name": name])
            counts[name, default: 0] += 1
        }
        try expect(counts == ["plot": 1, "weather": 3] && rendered(slot, height: 890))
    }

    func nativeRowOwnership() async throws {
        let fixture = try await SidebarCreationFixture(topLevelCount: 2)
        defer { fixture.close() }
        let library = fixture.library, windows = fixture.windows, main = window()
        let id = try fixture.roots[0].decoded(AgentSnapshot.self).id, otherID = try fixture.roots[1].decoded(AgentSnapshot.self).id
        let state = windows.presentation(for: library.current), scroll = TranscriptScrollView(state: state)
        windows.mainWindow = main
        scroll.frame = main.contentLayoutRect
        main.contentView = scroll
        defer { scroll.detach(); main.contentView = nil; main.close() }
        let (widget, row) = Self.publication(), other = Message(role: .user, text: "Not the publication")
        let visual = state.visual(for: row.id, widget: widget)
        guard let live = visual.live else { throw CheckFailure(description: "Missing live owner") }
        try await fixture.transport.responses.reply(AgentAPI.path(id, "/illustration-source"), .object(["value": .string("fresh")]))
        let reads = try SourceProbe(holding: "plot", state: state, live: live)
        defer { reads.close() }
        main.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        scroll.update(messages: [other], jumpRequest: 0)
        guard let host = scroll.documentView?.subviews.first(where: { scroll.rowID(containing: $0) == other.id }) else {
            throw CheckFailure(description: "Missing unrelated row")
        }
        do {
            let probe = Slot(frame: host.bounds)
            host.addSubview(probe); probe.bind(visual)
            defer { probe.unbind(); probe.removeFromSuperview() }
            try await SessionLifecycleTests.wait("visible wrong row in key session") {
                NSApp.isActive && main.isKeyWindow && main.occlusionState.contains(.visible) && !probe.visibleRect.isEmpty
            }
            try await expectCold(probe)
            try expect(scroll.rowID(containing: probe) == other.id && !live.isVisible() && reads.calls.isEmpty)
        }

        main.orderOut(nil)
        scroll.update(messages: [row], jumpRequest: 0)
        let slot = try await mountedSlot(for: row, in: scroll)
        try await expectCold(slot)
        try expect(slot.window === main && !main.isVisible && !live.isVisible() && reads.calls.isEmpty)
        main.makeKeyAndOrderFront(nil)
        try await SessionLifecycleTests.wait("owned row rendered; HTTPS finished while workspace read is held") {
            live.isVisible() && rendered(slot, height: 790) && reads.waiting && reads.deliveries == ["weather": ["fresh"]]
        }
        guard let guest = find(WKWebView.self, in: slot),
              let host = scroll.documentView?.subviews.first(where: { scroll.rowID(containing: $0) == row.id }) else {
            throw CheckFailure(description: "Missing publication host or WebKit guest")
        }
        // No native source controls, caption, or gap: the mount fills the entire row.
        try await SessionLifecycleTests.wait("live publication fills its row at measured content height") {
            slot.convert(slot.bounds, to: host) == host.bounds && host.bounds.height == 790
        }
        let sheet = window()
        main.beginSheet(sheet, completionHandler: nil)
        defer { if main.attachedSheet === sheet { main.endSheet(sheet) }; sheet.close() }
        try await SessionLifecycleTests.wait("sheet suspended its parent guest") {
            main.attachedSheet === sheet && !live.isVisible() && guest.window == nil
        }
        reads.finish(failing: true)
        try await SessionLifecycleTests.wait("sheet cancelled workspace read") { reads.cancelled == [true] }
        main.endSheet(sheet)
        try await SessionLifecycleTests.wait("sheet dismissal resumed mounted row") { reads.waiting && rendered(slot, height: 790) && live.isVisible() }

        library.openSession(otherID)
        await library.waitForNavigation()
        try await SessionLifecycleTests.wait("different selection in the same key window") {
            library.currentSessionID == otherID && main.isKeyWindow && slot.window === main && guest.window == nil && !live.isVisible()
        }
        library.openSession(id)
        try await SessionLifecycleTests.wait("resident selection restored without remount") {
            library.currentSessionID == id && live.isVisible() && find(WKWebView.self, in: slot) !== guest && rendered(slot, height: 790)
        }
        reads.finish()
        try await SessionLifecycleTests.wait("programmatic switch cancelled prior read") { reads.cancelled == [true, true] && reads.waiting }
        scroll.detach()
        reads.finish()
        try await SessionLifecycleTests.wait("explicit detach cancelled read") { reads.cancelled == [true, true, true] }
        try expect(!live.isVisible() && guest.window == nil && reads.deliveries == ["weather": ["fresh"]])
        try expect(reads.calls == ["plot": 3, "weather": 1])
    }
}
