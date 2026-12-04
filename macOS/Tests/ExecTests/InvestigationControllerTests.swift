import Foundation

@MainActor struct InvestigationControllerTests {
    private let anchor = InvestigationAnchor(messageID: UUID(), surface: "body", range: NSRange(location: 9, length: 3), quote: "a🌱")

    func run() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("investigation-check-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = InvestigationCache(temporaryDirectory: root, profile: try AgentBundleConfiguration(info: [:]))
        let dev = InvestigationCache(temporaryDirectory: root, profile: try AgentBundleConfiguration(info: ["ExecProfileName": "Exec Dev"]))
        try await completionAndReopen(cache, dev: dev)
        try await discardLateReplies(cache)
    }

    private func completionAndReopen(_ cache: InvestigationCache, dev: InvestigationCache) async throws {
        let id = UUID(), otherID = UUID()
        let controller = InvestigationController(cache: cache)
        var calls: [[String]] = []
        controller.bind(sessionID: id) { quote, query in
            calls.append([quote, query])
            if calls.count == 1 { throw ExecError("Offline") }
            return "**Answer** \(calls.count)"
        }
        controller.begin(anchor)
        controller.submit(" \n")
        controller.submit("Why?")
        controller.submit("Duplicate")
        try await until { if case .failed(query: "Why?", message: "Offline") = controller.presentation?.phase { true } else { false } }
        try expect(calls == [[anchor.quote, "Why?"]] && !FileManager.default.fileExists(atPath: cache.directory!.path))
        controller.retry()
        try await until { self.records(controller).count == 1 }
        controller.submit("Not a follow-up")
        controller.retry()
        controller.begin(anchor)
        controller.submit("How?")
        try await until { self.records(controller).count == 2 }
        let saved = records(controller)
        try expect(calls == [[anchor.quote, "Why?"], [anchor.quote, "Why?"], [anchor.quote, "How?"]])
        try expect(saved.map(\.query) == ["Why?", "How?"] && saved.map(\.answer) == ["**Answer** 2", "**Answer** 3"])
        try expect(controller.records(messageID: UUID(), surface: anchor.surface).isEmpty)
        try expect(controller.records(messageID: anchor.messageID, surface: "other").isEmpty)
        let attrs = try FileManager.default.attributesOfItem(atPath: cache.directory!.path)
        try expect(attrs[.posixPermissions] as? Int == 0o700)

        let reopened = InvestigationController(cache: cache)
        reopened.bind(sessionID: id) { _, _ in throw CheckFailure(description: "Reopen must not send a request") }
        try expect(records(reopened) == saved)
        reopened.reopen(saved[0])
        guard case let .answer(record, saved: true) = reopened.presentation?.phase else { throw CheckFailure(description: "Missing cached answer") }
        try expect(record == saved[0])
        reopened.bind(sessionID: otherID) { _, _ in "Separate session" }
        reopened.reopen(saved[0])
        try expect(!reopened.isPresented && records(reopened).isEmpty)
        reopened.begin(anchor)
        reopened.submit("Second session")
        try await until { self.records(reopened).count == 1 }
        try expect(try dev.load(id).isEmpty)
        _ = try dev.append(saved[0], sessionID: id)

        InvestigationController.removeCache(sessionID: id, cache: cache)
        try expect(!controller.isPresented && records(controller).isEmpty && (try cache.load(id)).isEmpty)
        try expect(try cache.load(otherID) == records(reopened) && (try dev.load(id)) == [saved[0]])
    }

    // Deliberately ignore task cancellation in the transport. A late successful reply must not
    // resurrect a dismissed sheet, attach to a switched session, or recreate a deleted file.
    private func discardLateReplies(_ cache: InvestigationCache) async throws {
        let controller = InvestigationController(cache: cache)
        let id = UUID(), otherID = UUID()
        enum Invalidate: CaseIterable { case dismiss, switchSessions, clear }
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
            case .clear: InvestigationController.removeCache(sessionID: id, cache: cache)
            }
            try expect(!controller.isPresented)
            controller.begin(anchor)
            waiting?.resume(returning: "Late reply")
            try await until { wasCancelled != nil }
            try expect(wasCancelled == true && records(controller).isEmpty)
            guard case .question = controller.presentation?.phase else { throw CheckFailure(description: "Late reply replaced a new question") }
            try expect(try cache.load(id).isEmpty && (try cache.load(otherID)).isEmpty)
        }
        controller.bind(sessionID: nil) { _, _ in "Unbound" }
        controller.begin(anchor)
        try expect(!controller.isPresented)
    }

    private func records(_ controller: InvestigationController) -> [InvestigationRecord] {
        controller.records(messageID: anchor.messageID, surface: anchor.surface)
    }

    private func until(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !ready() {
            guard ContinuousClock.now < deadline else { throw CheckFailure(description: "Timed out waiting for investigation") }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}
