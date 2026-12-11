import Foundation
import os

@MainActor struct IllustrationSchedulerTests {
    private typealias Source = VisualWidget.LiveSource
    private let interval: Duration = .milliseconds(100)

    private func scheduler(_ sources: [Source]) throws -> LiveIllustration {
        let widget = VisualWidget.document(name: "fixture.html", source: "<div>Offline</div>", title: "", summary: "",
                                           preferredHeight: 180, publicationID: UUID(), liveSources: sources)
        guard let live = LiveIllustration(widget: widget, interval: interval) else { throw CheckFailure(description: "Missing scheduler") }
        return live
    }

    private func wait(_ reason: String, until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !ready() {
            guard .now < deadline else { throw CheckFailure(description: reason) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func staticAndLiveCadence() async throws {
        let live = try scheduler([.init(name: "map", kind: .image, source: "map.png", refresh: false),
                                  .init(name: "library", kind: .script, source: "https://example.com/lib.js"),
                                  .init(name: "caption", kind: .text, source: "caption.txt")])
        var visible = false, resets = 0
        var calls: [String: [ContinuousClock.Instant]] = [:]
        var loaded: Set<String> = []
        live.deliver = { source, value in if value != nil { loaded.insert(source.name) } }
        live.isVisible = { visible }
        live.resetSurface = { resets += 1 }
        let read: LiveIllustration.Reader = { _, source in calls[source.name, default: []].append(.now); return "ok" }
        live.attach(read)
        defer { live.detach() }
        try await Task.sleep(for: interval)
        try expect(calls.isEmpty)

        visible = true; live.visibilityChanged()
        try await wait("First exposure did not load every source") { loaded.count == 3 }
        for _ in 0..<4 {
            visible = false; live.visibilityChanged()
            visible = true; live.visibilityChanged()
            try await Task.sleep(for: .milliseconds(5))
        }
        try await wait("Periodic source did not refresh") { (calls["caption"]?.count ?? 0) >= 2 }
        let ticks = calls["caption"]!
        try expect(ticks[0].duration(to: ticks[1]) >= interval - .milliseconds(15))
        visible = false; live.visibilityChanged()
        try await Task.sleep(for: interval * 2)
        try expect(calls["caption"] == ticks)
        visible = true; live.visibilityChanged()
        try await wait("Overdue source did not resume") { calls["caption"] != ticks }
        try expect(resets == 0 && calls["map"]?.count == 1 && calls["library"]?.count == 1)

        live.detach(); live.attach(read)
        try await wait("New guest did not reload statics") { calls["map"]?.count == 2 && calls["library"]?.count == 2 }
        live.rendererFailed(); live.attach(read)
        let stopped = calls
        try await Task.sleep(for: interval * 2)
        try expect(resets == 1 && calls == stopped)
    }

    func streamFollowsExposure() async throws {
        let live = try scheduler([.init(name: "feed", kind: .stream, source: "https://example.com/feed"),
                                  .init(name: "asset", kind: .image, source: "https://example.com/map.png", refresh: false)])
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        var visible = false, firstReturned = false, values: [String?] = [], assets: [String] = []
        var pushes: [@MainActor (String) -> Void] = []
        var first: CheckedContinuation<Void, Never>?, second: CheckedContinuation<Void, Never>?
        live.isVisible = { visible }
        live.deliver = { source, value in
            if source.kind == .stream { values.append(value) } else { assets.append(value ?? "nil") }
        }
        defer { live.detach(); first?.resume(); second?.resume() }
        live.attach({ _, source in source.name }, stream: { _, name, eligible, yield in
            try expect(eligible())
            try expect(name == "feed")
            pushes.append(yield)
            switch pushes.count {
            case 1:
                await withTaskCancellationHandler {
                    await withCheckedContinuation { first = $0 }
                } onCancel: { cancelled.withLock { $0 = true } }
                yield("stale on return")
                firstReturned = true
                throw CheckFailure(description: "Stale error")
            case 2: await withCheckedContinuation { second = $0 }
            default: throw CheckFailure(description: "Synthetic denial")
            }
        })
        try await Task.sleep(for: .milliseconds(20))
        try expect(assets.isEmpty && pushes.isEmpty)

        visible = true; live.visibilityChanged()
        try await wait("Stream blocked the finite HTTPS lane") { first != nil && assets == ["asset"] }
        pushes[0]("first")
        // Exposure was lost before even the mount's next visibility notification.
        visible = false; pushes[0]("hidden")
        try expect(cancelled.withLock { $0 } && values == ["first"])
        visible = true; live.visibilityChanged()
        try await wait("New exposure was blocked by the cancelled stream") { second != nil }
        pushes[0]("late on another task")
        first?.resume(); first = nil
        try await wait("Cancelled reader did not unwind") { firstReturned }
        pushes[1]("second") // Old teardown did not revoke the current reader either.
        second?.resume(); second = nil // Clean end, not a read error.
        try await Task.sleep(for: interval)
        live.visibilityChanged(); pushes[1]("late after end")
        try expect(values == ["first", "second"] && pushes.count == 2 && assets == ["asset"])

        visible = false; live.visibilityChanged()
        visible = true; live.visibilityChanged()
        try await wait("Stream error did not deliver nil") { values == ["first", "second", nil] }
        live.visibilityChanged()
        try await Task.sleep(for: interval)
        try expect(pushes.count == 3 && assets == ["asset"])
    }

    func cancellationAndFailureRecovery() async throws {
        let live = try scheduler([.init(name: "library", kind: .script, source: "lib.js"),
                                  .init(name: "queued", kind: .text, source: "local.txt", refresh: false),
                                  .init(name: "remote", kind: .text, source: "https://example.com/data", refresh: false)])
        var visible = true, probes = 0, cancelled = false
        var pending: CheckedContinuation<String, Never>?, local: [String] = [], remote: [ContinuousClock.Instant] = []
        var delivered: [String] = []
        live.isVisible = { probes += 1; return visible }
        live.deliver = { source, value in delivered.append("\(source.name):\(value ?? "nil")") }
        defer { live.detach(); pending?.resume(returning: "cleanup") }
        live.attach { _, source in
            let name = source.name
            if name == "remote" {
                remote.append(.now)
                if remote.count <= 2 { throw CheckFailure(description: "Synthetic denial") }
            } else {
                local.append(name)
                if local.count == 1 {
                    let value = await withCheckedContinuation { pending = $0 }
                    cancelled = Task.isCancelled
                    return value
                }
            }
            return "ok"
        }
        try await wait("Blocked workspace lane held up HTTPS") { pending != nil && delivered == ["remote:nil"] }
        live.visibilityChanged() // Layout is not a new foreground period.
        try await Task.sleep(for: interval * 2)
        try expect(remote.count == 1 && local == ["library"])

        func reenter() {
            visible = false; live.visibilityChanged()
            visible = true; live.visibilityChanged()
        }
        reenter()
        try await wait("New exposure did not retry the denied source") { delivered == ["remote:nil", "remote:nil"] }
        try expect(local == ["library"]) // The cancelled reader still occupies its lane.
        reenter()
        pending?.resume(returning: "stale"); pending = nil
        try await wait("Cancelled/queued reads or failed source did not recover") { delivered.count >= 5 }
        try expect(cancelled && local == ["library", "library", "queued"])
        try expect(delivered.sorted() == ["library:ok", "queued:ok", "remote:nil", "remote:nil", "remote:ok"])
        try expect(remote.count == 3 && remote[1].duration(to: remote[2]) >= interval - .milliseconds(15))

        let settled = probes
        try await Task.sleep(for: interval * 2)
        try expect(probes == settled && delivered.count == 5) // No clock remains for a static-only guest.
    }
}
