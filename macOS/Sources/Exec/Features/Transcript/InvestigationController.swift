import Foundation
import Observation
import os

@MainActor @Observable final class InvestigationController {
    typealias Request = @MainActor (String, String) async throws -> String // quote, query

    struct Presentation: Identifiable {
        enum Phase {
            case question
            case loading(query: String)
            case failed(query: String, message: String)
            case answer(InvestigationRecord, saved: Bool)
        }

        let id = UUID()
        let anchor: InvestigationAnchor
        var phase: Phase
    }

    private(set) var presentation: Presentation?
    // Native sheet bindings can dismiss, but only begin/reopen can present content.
    var isPresented: Bool {
        get { presentation != nil }
        set { if !newValue { dismiss() } }
    }

    private var completed: [InvestigationRecord] = []
    private let cache: InvestigationCache
    @ObservationIgnored private var sessionID: UUID?
    typealias ReplyRequest = @MainActor (String, String) async throws -> InvestigationReply
    typealias ResolveResults = @MainActor ([UUID]) -> [Message]
    @ObservationIgnored private var request: ReplyRequest?
    @ObservationIgnored private var resolveResults: ResolveResults?
    @ObservationIgnored private var task: Task<Void, Never>?

    // Windows may share a cache; clearing a session must also invalidate pending late replies.
    private static let controllers = NSHashTable<InvestigationController>.weakObjects()
    private static let log = Logger(subsystem: "local.exec", category: "InvestigationCache")

    init(cache: InvestigationCache = InvestigationCache()) {
        self.cache = cache
        Self.controllers.add(self)
    }

    deinit { task?.cancel() }

    func bind(sessionID: UUID?, request: @escaping Request) {
        bind(sessionID: sessionID, resolveResults: { _ in [] }) { quote, query in
            try await InvestigationReply(answer: request(quote, query))
        }
    }

    func transcriptMessages(for record: InvestigationRecord) -> [Message] {
        guard case let .answer(current, _) = presentation?.phase, current == record,
              let ids = record.referencedResults, let resolveResults else { return record.transcriptMessages }
        return record.transcriptMessages + resolveResults(ids)
    }

    func bind(sessionID: UUID?, resolveResults: @escaping ResolveResults, request: @escaping ReplyRequest) {
        self.resolveResults = sessionID == nil ? nil : resolveResults
        self.request = sessionID == nil ? nil : request
        guard sessionID != self.sessionID else { return }
        dismiss()
        self.sessionID = sessionID
        do { completed = try sessionID.map(cache.load) ?? [] }
        catch {
            completed = []
            Self.log.error("Could not read the investigation cache.")
        }
    }

    func records(messageID: UUID, surface: String) -> [InvestigationRecord] {
        completed.filter { $0.anchor.messageID == messageID && $0.anchor.surface == surface }
    }

    func begin(_ anchor: InvestigationAnchor) {
        guard sessionID != nil, anchor.isValid else { return }
        dismiss()
        presentation = Presentation(anchor: anchor, phase: .question)
    }

    func reopen(_ record: InvestigationRecord) {
        // A selection callback can outlive a session change or cache deletion.
        guard let saved = completed.first(where: { $0.id == record.id }) else { return }
        dismiss()
        presentation = Presentation(anchor: saved.anchor, phase: .answer(saved, saved: true))
    }

    func dismiss() {
        task?.cancel()
        task = nil
        presentation = nil
    }

    func submit(_ query: String) {
        guard let presentation, case .question = presentation.phase, !query.allSatisfy(\.isWhitespace) else { return }
        start(query, in: presentation)
    }

    func retry() {
        guard let presentation, case let .failed(query, _) = presentation.phase else { return }
        start(query, in: presentation)
    }

    private func start(_ query: String, in item: Presentation) {
        guard let sessionID, let request else { return }
        presentation?.phase = .loading(query: query)
        task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            do {
                let reply = try await request(item.anchor.quote, query)
                guard !reply.answer.allSatisfy(\.isWhitespace) else { throw ExecError("No answer was returned.") }
                guard let self, !Task.isCancelled, self.presentation?.id == item.id, self.sessionID == sessionID else { return }
                let record = InvestigationRecord(id: UUID(), anchor: item.anchor, query: query, reply: reply)
                var saved = false
                do {
                    let records = try cache.append(record, sessionID: sessionID)
                    for controller in Self.bound(to: sessionID, cache: cache) { controller.completed = records }
                    saved = true
                } catch {
                    Self.log.error("Could not save a completed investigation.")
                }
                // A cache failure isn't an inference failure. Keep the answer visible without asking again.
                presentation?.phase = .answer(record, saved: saved)
                task = nil
            } catch {
                guard let self, !Task.isCancelled, self.presentation?.id == item.id, self.sessionID == sessionID else { return }
                if error is CancellationError || (error as? URLError)?.code == .cancelled { dismiss() }
                else {
                    presentation?.phase = .failed(query: query, message: error.localizedDescription)
                    task = nil
                }
            }
        }
    }

    static func removeCache(sessionID: UUID) {
        removeCache(sessionID: sessionID, cache: InvestigationCache())
    }

    static func removeCache(sessionID: UUID, cache: InvestigationCache) {
        for controller in bound(to: sessionID, cache: cache) {
            controller.dismiss()
            controller.completed = []
        }
        do { try cache.remove(sessionID) }
        catch { log.error("Could not remove the investigation cache.") }
    }

    private static func bound(to sessionID: UUID, cache: InvestigationCache) -> [InvestigationController] {
        controllers.allObjects.filter { $0.sessionID == sessionID && $0.cache == cache }
    }
}
