import Foundation
import Observation

@MainActor @Observable final class InvestigationController {
    typealias Request = @MainActor (String, String) async throws -> String // quote, query

    struct Presentation: Identifiable {
        enum Phase {
            case question
            case loading(query: String)
            case failed(query: String, message: String)
            case answer(InvestigationRecord)
        }

        let id = UUID()
        let anchor: InvestigationAnchor
        var phase: Phase
    }

    let loupe = InvestigationLoupeState()
    var canOfferLoupe: Bool { sessionID != nil && presentation == nil }

    private(set) var presentation: Presentation?
    // Native sheet bindings can dismiss, but only begin can present content.
    var isPresented: Bool {
        get { presentation != nil }
        set { if !newValue { dismiss() } }
    }

    var continuationError: String?
    @ObservationIgnored private var sessionID: UUID?
    typealias ReplyRequest = @MainActor (String, String) async throws -> InvestigationReply
    typealias ResolveResults = @MainActor ([UUID]) -> [Message]
    @ObservationIgnored private var request: ReplyRequest?
    @ObservationIgnored private var resolveResults: ResolveResults?
    @ObservationIgnored private var task: Task<Void, Never>?

    deinit { task?.cancel() }

    func bind(sessionID: UUID?, request: @escaping Request) {
        bind(sessionID: sessionID, resolveResults: { _ in [] }) { quote, query in
            try await InvestigationReply(answer: request(quote, query))
        }
    }

    func transcriptMessages(for record: InvestigationRecord) -> [Message] {
        guard case let .answer(current) = presentation?.phase, current.id == record.id,
              let ids = record.referencedResults, let resolveResults else { return record.transcriptMessages }
        return record.transcriptMessages + resolveResults(ids)
    }

    func bind(sessionID: UUID?, resolveResults: @escaping ResolveResults, request: @escaping ReplyRequest) {
        self.resolveResults = sessionID == nil ? nil : resolveResults
        self.request = sessionID == nil ? nil : request
        guard sessionID != self.sessionID else { return }
        dismiss()
        self.sessionID = sessionID
    }

    func begin(_ anchor: InvestigationAnchor) {
        guard sessionID != nil, anchor.isValid else { return }
        dismiss()
        presentation = Presentation(anchor: anchor, phase: .question)
    }

    func dismiss() {
        loupe.dismiss()
        task?.cancel()
        task = nil
        presentation = nil
        continuationError = nil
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
                let record = InvestigationRecord(id: item.id, anchor: item.anchor, query: query, reply: reply)
                presentation?.phase = .answer(record)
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
}
