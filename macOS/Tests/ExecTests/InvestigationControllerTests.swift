import Foundation

@MainActor struct InvestigationControllerTests {
    private let anchor = InvestigationAnchor(messageID: UUID(), surface: "body", range: NSRange(location: 9, length: 3), quote: "a🌱")

    func run() async throws {
        try await completionAndDismissal()
        try await discardLateReplies()
        try await discardTemporarySessions()
    }

    private func completionAndDismissal() async throws {
        let controller = InvestigationController()
        var calls: [[String]] = []
        controller.bind(sessionID: UUID()) { quote, query in
            calls.append([quote, query])
            if calls.count == 1 { throw ExecError("Offline") }
            return "**Answer**"
        }
        controller.begin(anchor)
        controller.submit(" \n")
        controller.submit("Why?")
        controller.submit("Duplicate")
        try await until { if case .failed(query: "Why?", message: "Offline") = controller.presentation?.phase { true } else { false } }
        controller.retry()
        try await until { if case .answer = controller.presentation?.phase { true } else { false } }
        guard case let .answer(record) = controller.presentation?.phase else { throw CheckFailure(description: "Missing answer") }
        try expect(record.id == controller.presentation?.id && record.anchor == anchor)
        try expect(record.transcriptMessages.map(\.text) == ["Why?", "**Answer**"])
        controller.dismiss()
        try expect(!controller.isPresented)
        controller.begin(anchor)
        guard case .question = controller.presentation?.phase else { throw CheckFailure(description: "Reopened a discarded investigation") }
        try expect(calls == [[anchor.quote, "Why?"], [anchor.quote, "Why?"]])
    }

    // Deliberately ignore task cancellation in the transport. A late successful reply must not
    // resurrect a dismissed sheet, attach to a switched session, or replace a new question.
    private func discardLateReplies() async throws {
        let controller = InvestigationController()
        let id = UUID(), otherID = UUID()
        enum Invalidate: CaseIterable { case dismiss, switchSessions, unmount }
        for action in Invalidate.allCases {
            var waiting: CheckedContinuation<String, Never>?
            var wasCancelled: Bool?
            controller.bind(sessionID: id) { _, _ in
                let reply = await withCheckedContinuation { waiting = $0 }
                wasCancelled = Task.isCancelled
                return reply
            }
            controller.begin(anchor)
            controller.submit("Will be cancelled")
            try await until { waiting != nil }
            switch action {
            case .dismiss: controller.isPresented = false
            case .switchSessions: controller.bind(sessionID: otherID) { _, _ in "Wrong session" }
            case .unmount: controller.bind(sessionID: nil) { _, _ in "Unbound" }
            }
            try expect(!controller.isPresented)
            controller.bind(sessionID: id) { _, _ in "New session binding" }
            controller.begin(anchor)
            waiting?.resume(returning: "Late reply")
            try await until { wasCancelled != nil }
            try expect(wasCancelled == true)
            guard case .question = controller.presentation?.phase else { throw CheckFailure(description: "Late reply replaced a new question") }
        }
        controller.bind(sessionID: nil) { _, _ in "Unbound" }
        controller.begin(anchor)
        try expect(!controller.isPresented)
    }

    private func discardTemporarySessions() async throws {
        let fixture = try await SidebarCreationFixture()
        defer { fixture.close() }
        let controller = InvestigationController(), library = fixture.library, transport = fixture.transport
        library.current.bindInvestigations(controller, mount: UUID(), library: library)
        let failed = UUID(), late = UUID()
        controller.begin(anchor); controller.submit("Why?")
        try await fixture.waitForCreation()
        try await transport.finishCreation(InvestigationIntegrationTests.snapshot(fixture.roots[0], id: failed, quote: anchor.quote, failed: true))
        try await until { if case .failed(_, "Failed turn") = controller.presentation?.phase { true } else { false } }
        controller.retry(); controller.retry()
        try await fixture.waitForCreation()
        controller.continueInNewSession()
        controller.dismiss()
        controller.begin(anchor)
        try await transport.finishCreation(InvestigationIntegrationTests.snapshot(fixture.roots[0], id: late, quote: anchor.quote))
        try await SessionLifecycleTests.wait("late temporary fork discarded") {
            let deleted = await transport.responses.requests.contains { $0.path == AgentAPI.path(late, "/temporary") }
            return deleted && library.quickSessions.isEmpty
        }
        let writes = await transport.responses.requests.filter { $0.method != "GET" }
        try expect(writes.map(\.path) == [failed, late].map { AgentAPI.path($0, "/temporary") })
        try expect(writes.allSatisfy { $0.method == "DELETE" } && library.quickSessions.isEmpty)
        guard case .question = controller.presentation?.phase else { throw CheckFailure(description: "Resurrected old fork") }
    }

    private func until(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !ready() {
            guard ContinuousClock.now < deadline else { throw CheckFailure(description: "Timed out waiting for investigation") }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}
