import XCTest
import ExecRemote
@testable import ExecRemoteStore

/// Deliberately permits cancelled sleepers to finish: stale completions must
/// never resurrect a gap, including a new gap in the same operation.
private actor ThinkingClock {
    var delays: [Double] = []
    var sleepers: [CheckedContinuation<Void, Never>] = []
    func sleep(_ seconds: Double) async {
        delays.append(seconds)
        await withCheckedContinuation { sleepers.append($0) }
    }
    func release() { let pending = sleepers; sleepers = []; for sleeper in pending { sleeper.resume() } }
}

@MainActor final class ThinkingIndicatorTests: XCTestCase {
    private func snapshot(_ id: String = "one", operation: String = "op", state: String = "running",
                          messages: [RemoteJSON] = [], fields: [String: RemoteJSON] = [:]) -> RemoteJSON {
        .object(fields.merging([
            "id": .string(id), "operation": .object(["id": .string(operation), "state": .string(state)]),
            "messages": .array(messages)
        ]) { _, value in value })
    }
    private func settle(_ condition: @escaping () async -> Bool) async {
        for _ in 0..<10_000 { if await condition() { return }; await Task.yield() }
        XCTFail("Lifecycle did not settle")
    }

    func testHalfSecondDelayRepeatedSnapshotsAndResponseGapCancellation() async {
        let clock = ThinkingClock(), lifecycle = ThinkingIndicatorLifecycle(sleep: { await clock.sleep($0) })
        lifecycle.update(snapshot())
        await settle { await clock.delays.count == 1 }
        let delays = await clock.delays
        XCTAssertEqual(delays, [0.5])
        XCTAssertTrue(lifecycle.visible.isEmpty)
        lifecycle.update(snapshot())
        await clock.release()
        await settle { lifecycle.visible == ["one"] }
        let streaming: RemoteJSON = .object(["role": .string("assistant"), "status": .string("streaming"), "text": .string("Answer")])
        lifecycle.update(snapshot(messages: [streaming]))
        XCTAssertTrue(lifecycle.visible.isEmpty)
        lifecycle.update(snapshot()) // Same operation, new gap gets the full delay.
        await settle { await clock.delays.count == 2 }
        XCTAssertTrue(lifecycle.visible.isEmpty)
        lifecycle.update(snapshot(state: "completed"))
        await clock.release()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(lifecycle.visible.isEmpty)
    }

    func testVisibleParagraphNeedsActivitySignalAndOnlyExecutionSkipsDelay() async {
        let clock = ThinkingClock(), lifecycle = ThinkingIndicatorLifecycle(sleep: { await clock.sleep($0) })
        let call: RemoteJSON = .object(["id": .string("call"), "name": .string("create_illustration")])
        let paragraph: RemoteJSON = .object(["id": .string("reply"), "role": .string("assistant"), "status": .string("streaming"),
                                             "text": .string("I'll draw a chart."), "calls": .array([call])])
        let paused = snapshot(messages: [paragraph]) // Also an older host: no flag, even with a proposed call.
        XCTAssertNil(ThinkingIndicatorLifecycle.operation(in: paused))
        let writing = snapshot(messages: [paragraph], fields: ["generatingToolArguments": .bool(true)])
        let drafting: [String: RemoteJSON] = ["generatingToolArguments": .bool(true), "generatingIllustration": .bool(true)]
        let illustration = snapshot(messages: [paragraph], fields: drafting)
        let executing = snapshot(messages: [paragraph], fields: ["activeToolCallID": .string("call")])
        XCTAssertNil(RemoteTranscriptRow.toolActivityLabel(in: writing), "A proposed call does not label generic arguments")
        XCTAssertNil(RemoteTranscriptRow.toolActivityLabel(in: snapshot(fields: ["generatingIllustration": .bool(true)])))
        XCTAssertEqual(RemoteTranscriptRow.toolActivityLabel(in: illustration), "Creating illustration")
        XCTAssertEqual(RemoteTranscriptRow.toolActivityLabel(in: executing), "Creating illustration")
        let outsidePage = drafting.merging(["activeToolCallID": .string("other"), "activeToolName": .string("show_file")]) { $1 }
        XCTAssertEqual(RemoteTranscriptRow.toolActivityLabel(in: snapshot(messages: [paragraph], fields: outsidePage)), "Showing file")

        lifecycle.update(paused)
        let gap = snapshot(messages: [paragraph], fields: ["responseGap": .bool(true)])
        XCTAssertNil(RemoteTranscriptRow.toolActivityLabel(in: gap))
        lifecycle.update(gap)
        await settle { await clock.delays.count == 1 }
        let delays = await clock.delays
        XCTAssertEqual(delays, [0.5])
        XCTAssertTrue(lifecycle.visible.isEmpty)
        await clock.release()
        await settle { lifecycle.visible == ["one"] }
        lifecycle.update(illustration)
        XCTAssertEqual(lifecycle.visible, ["one"], "Drafting must not restart a visible reasoning gap")
        lifecycle.update(executing)
        XCTAssertEqual(lifecycle.visible, ["one"])
        lifecycle.update(snapshot(messages: [paragraph], fields: ["generatingToolArguments": .bool(false)]))
        XCTAssertTrue(lifecycle.visible.isEmpty, "Resumed prose has no indicator")

        lifecycle.update(writing)
        await settle { await clock.delays.count == 2 }
        XCTAssertTrue(lifecycle.visible.isEmpty, "A short argument phase should not flash")
        lifecycle.update(executing)
        XCTAssertEqual(lifecycle.visible, ["one"], "Execution must not wait out the argument delay")
        lifecycle.update(snapshot(state: "completed", messages: [paragraph], fields: ["generatingToolArguments": .bool(true)]))
        await clock.release()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(lifecycle.visible.isEmpty, "A stale delay must not resurrect a terminal turn")
    }

    func testTerminalToolApprovalAndLocalCancellationHideImmediately() async {
        let clock = ThinkingClock(), lifecycle = ThinkingIndicatorLifecycle(sleep: { await clock.sleep($0) })
        lifecycle.update(snapshot(fields: ["activeToolCallID": .string("tool")]))
        XCTAssertTrue(lifecycle.visible.contains("one"))
        lifecycle.update(snapshot())
        XCTAssertTrue(lifecycle.visible.contains("one"), "No blink when a tool settles into thinking")
        lifecycle.remove("one")
        let writing: [String: RemoteJSON] = ["generatingToolArguments": .bool(true), "generatingIllustration": .bool(true)]
        let blocked = ["completed", "failed", "interrupted", "cancelling", "awaiting_approval"].map { snapshot(state: $0, fields: writing) }
            + [snapshot(fields: writing.merging(["approval": .object([:])]) { $1 })]
        for (index, value) in blocked.enumerated() {
            XCTAssertNil(RemoteTranscriptRow.toolActivityLabel(in: value))
            lifecycle.update(snapshot())
            await settle { await clock.delays.count == index + 1 }
            await clock.release()
            await settle { lifecycle.visible.contains("one") }
            lifecycle.update(value)
            XCTAssertTrue(lifecycle.visible.isEmpty)
        }
        lifecycle.update(snapshot(fields: writing))
        await settle { await clock.delays.count == blocked.count + 1 }
        lifecycle.update(snapshot(fields: writing), suppressed: true)
        await clock.release()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(lifecycle.visible.isEmpty)
    }

    func testHiddenSessionsNewOperationsEvictionAndSceneSuspension() async {
        let clock = ThinkingClock(), lifecycle = ThinkingIndicatorLifecycle(sleep: { await clock.sleep($0) })
        lifecycle.update(snapshot("one"))
        lifecycle.update(snapshot("two"))
        await settle { await clock.delays.count == 2 }
        await clock.release()
        await settle { lifecycle.visible == ["one", "two"] }
        // Selection is not a lifecycle input. A hidden session's stream is.
        lifecycle.update(snapshot("one", messages: [.object(["role": .string("assistant"), "status": .string("streaming"), "text": .string("Hidden output")])]))
        XCTAssertEqual(lifecycle.visible, ["two"])
        lifecycle.update(snapshot("two"))
        XCTAssertEqual(lifecycle.visible, ["two"], "Reopening must not restart a delay")
        lifecycle.update(snapshot("two", operation: "replacement"))
        XCTAssertTrue(lifecycle.visible.isEmpty)
        await settle { await clock.delays.count == 3 }
        lifecycle.retain { $0 == "one" }
        lifecycle.update(snapshot("one"))
        await settle { await clock.delays.count == 4 }
        lifecycle.reset()
        await clock.release()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(lifecycle.visible.isEmpty)
    }

    func testStoreSessionSwitchAndSuspendKeepLifecycleSessionScoped() async {
        let clock = ThinkingClock()
        let store = RemoteStore(client: FakeTransport(), loadHost: { nil }, saveHost: { _ in }, forgetHost: {},
                                thinkingSleep: { await clock.sleep($0) })
        store.connected = true
        store.selected = "one"; store.snapshot = snapshot("one")
        await settle { await clock.delays.count == 1 }
        store.selected = "two"; store.snapshot = snapshot("two", state: "completed")
        await clock.release()
        await settle { store.thinking.visible == ["one"] }
        store.selected = "one"
        XCTAssertEqual(store.thinking.visible, ["one"])
        store.selected = "three"; store.snapshot = snapshot("three")
        await settle { await clock.delays.count == 2 }
        await store.suspend()
        await clock.release() // Even a cancelled delay that returns must not become visible offline.
        store.selected = "one"
        XCTAssertEqual(store.thinking.visible, ["one"], "Reopening cached reasoning needs neither a reconnect nor a new delay")
        store.selected = "three"
        XCTAssertEqual(store.thinking.visible, ["one"], "Do not infer new activity from a cached running snapshot")
        store.selected = "one"
        store.connected = true
        store.snapshot = snapshot("one", state: "completed")
        XCTAssertTrue(store.thinking.visible.isEmpty)
    }
}
