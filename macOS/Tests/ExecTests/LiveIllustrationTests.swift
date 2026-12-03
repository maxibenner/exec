import AppKit

@MainActor struct LiveIllustrationTests {
    private let local = VisualWidget.LiveSource(name: "caption", kind: .text, source: "data/caption.txt")
    private let remote = VisualWidget.LiveSource(name: "photo", kind: .image, source: "https://example.com/image.png")

    private func widget(_ id: UUID?, _ sources: [VisualWidget.LiveSource]) -> VisualWidget {
        .document(name: "fixture.html", source: "<!doctype html><div style='height:790px'>Fixture</div>",
                  title: "Fixture", summary: "Static fallback", preferredHeight: 180, publicationID: id, liveSources: sources)
    }

    private func wait(_ description: String, until ready: () -> Bool) async throws {
        for _ in 0..<500 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw CheckFailure(description: description)
    }

    func consentCadenceAndExplicitRetry() async throws {
        let id = UUID()
        try expect(LiveIllustration(widget: widget(nil, [local])) == nil && LiveIllustration(widget: widget(id, [])) == nil)
        guard let live = LiveIllustration(widget: widget(id, [local, remote]), interval: .milliseconds(25)) else {
            throw CheckFailure(description: "Missing verified sources")
        }
        defer { live.stop() }
        var visible = true, failLocal = true, wrongID = false
        var calls: [String: Int] = [:], deliveries: [String] = []
        live.isVisible = { visible }
        live.deliver = { source, value in deliveries.append("\(source.name):\(value ?? "null")") }
        let read: LiveIllustration.Reader = { publication, name in
            if publication != id { wrongID = true }
            calls[name, default: 0] += 1
            if name == local.name && failLocal { throw CheckFailure(description: "Fixture read failed") }
            return "ok"
        }

        live.allow(read) // Not reviewing: not an approval.
        live.reviewing = true
        try await Task.sleep(for: .milliseconds(80))
        try expect(!live.enabled && calls.isEmpty)
        live.allow(read)
        try await wait("No periodic refresh of the healthy source") { calls[remote.name, default: 0] >= 3 }
        try expect(!wrongID && Set(calls.keys) == [local.name, remote.name])
        try expect(calls[local.name] == 1 && live.failed == [local.name] && deliveries.contains("caption:null"))

        visible = false
        live.visibilityChanged()
        let before = calls
        try await Task.sleep(for: .milliseconds(80))
        try expect(calls == before)
        visible = true
        try await wait("Visible source did not resume on the clock") { calls != before }
        try expect(calls[local.name] == 1)
        failLocal = false
        live.retryFailed()
        try await wait("Explicit retry did not deliver the local source") { deliveries.contains("caption:ok") }
        live.stop()
        let stopped = calls
        try await Task.sleep(for: .milliseconds(80))
        try expect(calls == stopped && !live.enabled)
        live.reviewing = true; live.allow(read)
        live.rendererFailed()
        live.reviewing = true; live.allow(read)
        try await Task.sleep(for: .milliseconds(50))
        try expect(live.unavailable && !live.enabled && calls == stopped)
    }

    func libraryConsentAndRevocation() async throws {
        _ = NSApplication.shared
        let code = "document.querySelector('div').style.height = '1200px';"
        let library = VisualWidget.LiveSource(name: "plot", kind: .script, source: "https://example.com/plot.js",
                                              sha256: FilePublication.digest(Data(code.utf8)))
        let visual = TranscriptVisual(widget: widget(UUID(), [library, local]), fit: .init(), liveInterval: .milliseconds(25))
        guard let live = visual.live else { throw CheckFailure(description: "Missing library consent owner") }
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
        func allow() { live.reviewing = true; live.allow(read) }

        live.reviewing = true
        try await wait("Offline fixture did not render") { (surface()?.measuredContentSize?.height ?? 0) > 700 }
        let offlineHeight = surface()?.measuredContentSize?.height
        try expect(libraryReads == 0 && dataReads == 0)
        allow()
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
        try expect(!live.enabled && !live.unavailable && surface() != nil && surface() !== first)
        try await wait("Stop did not release the library surface and restore the offline document") {
            first == nil && surface()?.measuredContentSize?.height == offlineHeight
        }

        allow()
        try await wait("Offscreen library completion was not marked retryable") { live.failed == [library.name] }
        try expect(!visible && deliveries == [code])
        visible = true
        live.retryFailed()
        try await wait("Visible retry did not start a fresh read") { pending != nil }
        weak var second = surface()
        slot.unbind(); slot.bind(visual)
        try expect(!live.enabled && surface() != nil && surface() !== second)
        allow()
        try await wait("Remounted consent did not deliver the library") { deliveries == [code, code] }
        pending?.resume(returning: "stale"); pending = nil
        try await wait("Revoked read did not return") { wasCancelled != nil }
        try expect(wasCancelled == true && live.failed.isEmpty && deliveries == [code, code] && libraryReads == 6)
    }

    func mountedOverscanAndDetachCancelReads() async throws {
        _ = NSApplication.shared
        let visual = TranscriptVisual(widget: widget(UUID(), [local]), fit: .init())
        guard let live = visual.live else { throw CheckFailure(description: "Missing live owner") }
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 320, height: 240), styleMask: .borderless,
                              backing: .buffered, defer: false)
        let scroll = NSScrollView(frame: window.contentView!.bounds)
        let doc = NSView(frame: .init(x: 0, y: 0, width: 300, height: 1000))
        let slot = TranscriptVisualMount.Slot(frame: .init(x: 0, y: 20, width: 300, height: 180))
        window.contentView = scroll
        scroll.documentView = doc
        scroll.contentView.postsBoundsChangedNotifications = true
        doc.addSubview(slot)
        slot.bind(visual)
        window.center(); window.orderFrontRegardless()
        scroll.contentView.scroll(to: .zero)
        var pending: CheckedContinuation<String, Never>?, cancelled: [Bool] = [], deliveries = 0
        defer { slot.unbind(); pending?.resume(returning: "cleanup"); window.orderOut(nil); window.contentView = nil }
        let read: LiveIllustration.Reader = { _, _ in
            let result = await withCheckedContinuation { pending = $0 }
            cancelled.append(Task.isCancelled)
            return result
        }
        live.deliver = { _, value in if value != nil { deliveries += 1 } } // Stop supersedes pending values with null.
        func allow() { live.reviewing = true; live.allow(read) }
        func complete() { let saved = pending; pending = nil; saved?.resume(returning: "stale") }
        do {
            try await wait("Live viewport did not become available") {
                live.isVisible() && ((slot.subviews.first as? VisualWidgetSurface)?.measuredContentSize?.height ?? 0) > 700
            }
        } catch {
            let size = (slot.subviews.first as? VisualWidgetSurface)?.measuredContentSize
            throw CheckFailure(description: "Fixture window visible=\(window.isVisible)/\(window.occlusionState.rawValue), slot=\(slot.visibleRect), layout=\(slot.convert(window.contentLayoutRect, from: nil)), measured=\(String(describing: size))")
        }
        try expect(visual.widthFit.height == 180)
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
        allow()
        try await wait("Allow did not start an immediate read") { pending != nil }
        scroll.contentView.scroll(to: .init(x: 0, y: 400))
        guard slot.window === window, !live.isVisible() else {
            throw CheckFailure(description: "Offscreen fixture still visible: clip=\(scroll.contentView.bounds), slot=\(slot.frame), doc=\(doc.bounds), host=\(window.frame)")
        }
        scroll.contentView.scroll(to: .zero)
        try expect(live.isVisible())
        complete() // A noncooperative reader returns after the row is visible again.
        try await wait("Overscan read did not return") { !cancelled.isEmpty }
        try expect(cancelled == [true] && deliveries == 0)
        window.orderOut(nil)
        try expect(!live.isVisible())
        window.orderFrontRegardless()
        try await wait("Window did not become visible") { live.isVisible() }
        live.stop(); allow()
        try await wait("Missing read before session detach") { pending != nil }
        slot.removeFromSuperview() // Session detach can precede SwiftUI dismantle.
        doc.addSubview(slot)
        try expect(!live.enabled)
        complete()
        try await wait("Detached read did not return") { cancelled.count == 2 }
        try expect(cancelled == [true, true] && deliveries == 0)
    }
}
