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

    enum Response {
        case reply(InvestigationReply)
        case temporary(ChatLibrary, ChatStore)
    }

    private(set) var continuationError: String?
    private var onOpened: (@MainActor () -> Void)?
    var isContinuing: Bool { onOpened != nil }
    var canContinue: Bool {
        guard !isContinuing, let presentation else { return false }
        switch presentation.phase {
        case .loading, .answer: return true
        case .question, .failed: return false
        }
    }

    @ObservationIgnored private var temporary: (library: ChatLibrary, session: ChatStore)?
    @ObservationIgnored private var sessionID: UUID?
    typealias ReplyRequest = @MainActor (String, String) async throws -> Response
    typealias ResolveResults = @MainActor ([UUID]) -> [Message]
    @ObservationIgnored private var request: ReplyRequest?
    @ObservationIgnored private var resolveResults: ResolveResults?
    @ObservationIgnored private var task: Task<Void, Never>?

    deinit {
        task?.cancel()
        if let temporary { Task { @MainActor in temporary.library.discardInvestigation(temporary.session) } }
    }

    func bind(sessionID: UUID?, request: @escaping Request) {
        bind(sessionID: sessionID, resolveResults: { _ in [] }) { quote, query in
            .reply(try await InvestigationReply(answer: request(quote, query)))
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
        releaseSession()
        presentation = nil
    }

    private func releaseSession() {
        if let temporary {
            temporary.session.didFinish = nil
            temporary.library.discardInvestigation(temporary.session)
        }
        temporary = nil
        onOpened = nil
        continuationError = nil
    }

    func submit(_ query: String) {
        guard let presentation, case .question = presentation.phase, !query.allSatisfy(\.isWhitespace) else { return }
        start(query, in: presentation)
    }

    func retry() {
        guard !isContinuing, let presentation, case let .failed(query, _) = presentation.phase else { return }
        releaseSession()
        start(query, in: presentation)
    }

    private func start(_ query: String, in item: Presentation) {
        guard let sessionID, let request else { return }
        presentation?.phase = .loading(query: query)
        task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            do {
                let response = try await request(item.anchor.quote, query)
                guard let self, !Task.isCancelled, self.presentation?.id == item.id, self.sessionID == sessionID else {
                    if case let .temporary(library, session) = response { library.discardInvestigation(session) }
                    return
                }
                task = nil
                switch response {
                case let .reply(reply): finish { reply }
                case let .temporary(library, session):
                    temporary = (library, session)
                    session.didFinish = { [weak self, weak session] in
                        guard let self, let session, self.presentation?.id == item.id else { return }
                        self.finish { try session.investigationReply() }
                    }
                    if !session.busy { session.didFinish?() }
                    promoteIfReady()
                }
            } catch {
                guard let self, !Task.isCancelled, self.presentation?.id == item.id, self.sessionID == sessionID else { return }
                task = nil
                onOpened = nil
                if error is CancellationError || (error as? URLError)?.code == .cancelled { dismiss() }
                else { presentation?.phase = .failed(query: query, message: error.localizedDescription) }
            }
        }
    }

    private func finish(_ result: () throws -> InvestigationReply) {
        guard let item = presentation, case let .loading(query) = item.phase else { return }
        do {
            let reply = try result()
            guard !reply.answer.allSatisfy(\.isWhitespace) else { throw ExecError("No answer was returned.") }
            presentation?.phase = .answer(InvestigationRecord(id: item.id, anchor: item.anchor, query: query, reply: reply))
        } catch {
            presentation?.phase = .failed(query: query, message: error.localizedDescription)
        }
    }

    func continueInNewSession(onOpened: @escaping @MainActor () -> Void = {}) {
        guard canContinue else { return }
        continuationError = nil
        self.onOpened = onOpened
        promoteIfReady()
    }

    // Continue can arrive before /fork returns. Once promotion starts it owns
    // cleanup, even if activating the session unmounts the popup mid-request.
    private func promoteIfReady() {
        guard let onOpened, let temporary, let id = presentation?.id else { return }
        self.temporary = nil
        let (library, session) = temporary
        library.continueQuickSession(session, forkedFrom: sessionID, onOpened: { [weak self] in
            if self?.presentation?.id == id { self?.dismiss() }
            if library.current === session { onOpened() }
        }, onFailure: { [weak self] message in
            guard let self, self.presentation?.id == id else {
                library.discardInvestigation(session)
                return
            }
            self.temporary = temporary
            self.onOpened = nil
            self.continuationError = message
        })
    }
}
