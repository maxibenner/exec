import SwiftUI
import ExecRemote
import ExecTranscript

/// This preference names the client, not the saved Mac or its pairing identity.
@MainActor enum ClientLabel {
    static let key = "clientLabel"
    static let fallback = "iPhone"

    static func normalized(_ text: String) -> String {
        // Match the host's Unicode control check without removing emoji joiners.
        let cleaned = String(text.unicodeScalars.filter { $0.properties.generalCategory != .control })
        var label = ""
        for character in cleaned.drop(while: \.isWhitespace) {
            guard label.utf8.count + character.utf8.count <= 80 else { break }
            label.append(character)
        }
        // Truncation can leave a space at the end even if the input was trimmed.
        while label.last?.isWhitespace == true { label.removeLast() }
        return label.isEmpty ? fallback : label
    }
}

/// A short OS assertion, not a background socket/service. Nil means no time granted.
@MainActor protocol SendBackgroundTime {
    func begin(expiration: @escaping @MainActor @Sendable () -> Void) -> (() -> Void)?
}

@MainActor struct NoSendBackgroundTime: SendBackgroundTime {
    func begin(expiration: @escaping @MainActor @Sendable () -> Void) -> (() -> Void)? { nil }
}

protocol RemoteTransport: Sendable {
    var isConnected: Bool { get async }
    func connect(_ host: PairedHost) async throws -> RemoteHostType?
    func disconnect() async
    func changes() async throws -> AsyncThrowingStream<RemoteChangeNotification, Error>?
    func stopChanges() async
    func siteRead(_ conversation: UUID, messageID: UUID, path: String?, offset: UInt64, length: UInt32) async throws -> Data
    func uploadFile(_ conversationID: String, name: String, file: RemoteUploadFile) async throws -> RemoteJSON
    /// Command errors should carry RemoteFailure.kind when the transport can
    /// prove non-dispatch or API rejection. Unknown/cancelled delivery is uncertain.
    func request(_ method: String, _ path: String, body: RemoteJSON?) async throws -> RemoteJSON
}
extension RemoteTransport {
    // Legacy/test transports explicitly opt out. Errors must never imply fallback.
    func changes() async throws -> AsyncThrowingStream<RemoteChangeNotification, Error>? { nil }
    func stopChanges() async {}
    func uploadFile(_ conversationID: String, name: String, file: RemoteUploadFile) async throws -> RemoteJSON {
        throw RemoteFailure("File uploads are unavailable.", kind: .notDispatched)
    }
    func siteRead(_ conversation: UUID, messageID: UUID, path: String?, offset: UInt64, length: UInt32) async throws -> Data {
        throw RemoteFailure("Site reads are unavailable.")
    }
    func request(_ method: String, _ path: String) async throws -> RemoteJSON {
        try await request(method, path, body: nil)
    }
}
extension RelayClient: RemoteTransport {}

/// One directory write for the pairing credential and optional authenticated report.
struct PairingUpdate {
    let credential: PairedHost
    let reportedType: RemoteHostType?
}

@MainActor @Observable final class RemoteStore {
    static let hostConnectionRequiredMessage = "Connect to the host first."

    var host: PairedHost?
    var connected = false {
        didSet {
            if !connected { thinking.cancelPendingDelays(); immediateSend = nil }
        }
    }
    private(set) var isConnecting = false
    private(set) var hasLoadedLibrary = false
    // This aggregate is for diagnostics/tests, never for admitting UI actions.
    var busy: Bool { isConnecting || hasPendingCommands }
    var error: String? { didSet { connectionError = false } }
    private var connectionError = false
    // Presentation is independent of action errors and survives admitted retries.
    private(set) var hasConnectionFailure = false
    var showsConnectionFailure: Bool { host != nil && hasConnectionFailure && !connected }
    var visibleError: String? { connectionError ? nil : error }
    private enum MutationScope: Hashable {
        case library, creation, conversation(String), request(String)
        case inputCancellation(conversation: String, message: UUID)
    }
    private var mutations: Set<MutationScope> = []
    private enum SendFlight {
        case reserved(PendingMessage), dispatched(UUID)
        var id: UUID {
            switch self {
            case .reserved(let message): message.id
            case .dispatched(let id): id
            }
        }
    }
    private var sending: [String: SendFlight] = [:]
    private var acceptedOperations: [String: String] = [:]
    let thinking: ThinkingIndicatorLifecycle
    // A local Stop hides activity before its acknowledgement. Other writes
    // (notably an approval whose reply is in flight) are not a Stop.
    private var pendingStops: [String: String] = [:]
    private var cancellingOperations: [String: String] = [:]
    private var uncertainSends: Set<String> = []
    private var conversationConnections: [String: Int] = [:]
    var hasPendingCommands: Bool { !mutations.isEmpty || !sending.isEmpty }
    var canReconnect: Bool { hostIsActive && !isConnecting && !hasPendingCommands }
    var canForget: Bool { !hasPendingCommands }
    var isCreatingSession: Bool { mutations.contains(.creation) }
    var isSavingLibrary: Bool { mutations.contains(.library) }
    var canModifyHost: Bool { hostIsActive && connected && !needsHostCatchUp }
    var canEditSharedSettings: Bool { canModifyHost && hasLoadedLibrary && !isSavingLibrary }
    func isUpdatingConversation(_ id: String) -> Bool {
        mutations.contains(.conversation(id)) || mutations.contains {
            if case .inputCancellation(let conversation, _) = $0 { return conversation == id }
            return false
        }
    }

    struct DraftAttachment: Identifiable, Sendable {
        enum Kind: Sendable { case file, photo }

        let id = UUID()
        let kind: Kind
        let name: String
        let data: Data
        let file: RemoteUploadFile?
        let preview: Data?
        fileprivate let photo: RemoteImageCache.PhotoMetadata?
        fileprivate var uploaded: RemoteJSON?

        init(kind: Kind, name: String, data: Data, preview: Data? = nil) {
            self.kind = kind; self.name = name; self.data = data; self.preview = preview
            photo = kind == .photo ? RemoteImageCache.PhotoMetadata(data) : nil
            file = kind == .file ? RemoteUploadFile(data: data) : nil
        }

        init(name: String, file: RemoteUploadFile) {
            kind = .file; self.name = name; self.file = file
            data = Data(); preview = nil; photo = nil
        }

        fileprivate var provisionalImage: RemoteJSON? {
            guard let photo else { return nil }
            return .object(["id": .string(id.uuidString), "name": .string(name),
                            "width": .number(Double(photo.width)), "height": .number(Double(photo.height))])
        }
    }

    struct AttachmentTarget: Equatable {
        fileprivate let conversation: String
        fileprivate let selection: UUID
    }
    private var attachmentSelection = UUID()
    private var attachmentDrafts: [String: [DraftAttachment]] = [:]
    private var attachmentSends: [String: UUID] = [:]
    var draftAttachments: [DraftAttachment] { selected.flatMap { attachmentDrafts[$0] } ?? [] }
    var attachmentTarget: AttachmentTarget? {
        selected.map { AttachmentTarget(conversation: $0, selection: attachmentSelection) }
    }
    var isSendingAttachments: Bool {
        guard let id = selected else { return false }
        if case .reserved(let message) = sending[id], !message.attachments.isEmpty { return true }
        return attachmentSends[id] != nil
    }
    var canAttach: Bool {
        selected != nil && host != nil
    }
    func addAttachments(_ items: [DraftAttachment], to target: AttachmentTarget, error importError: String? = nil) {
        guard target == attachmentTarget, canAttach else { return }
        var attachments = draftAttachments
        var problem = importError
        for item in items {
            if item.kind == .photo {
                let sameKind = attachments.filter { $0.kind == .photo }
                guard item.data.count <= MessageImageLimits.bytes - sameKind.reduce(0, { $0 + $1.data.count }) else {
                    problem = "Attached photos must fit together within 32 MiB."; continue
                }
                let count = sameKind.count + 1
                guard count <= MessageImageLimits.count else {
                    problem = "You can attach up to 600 photos per message."; continue
                }
                let side = MessageImageLimits.maxSide(for: count)
                guard (sameKind + [item]).allSatisfy({ attachment in
                    guard let photo = attachment.photo else { return false }
                    return max(photo.width, photo.height) <= side
                }) else {
                    problem = "Each photo must be a valid image with sides of at most \(side) pixels for this group."; continue
                }
            }
            attachments.append(item)
        }
        attachmentDrafts[target.conversation] = attachments
        if let problem { error = problem }
    }
    func removeAttachment(_ id: UUID) {
        guard let selected else { return }
        attachmentDrafts[selected]?.removeAll { $0.id == id }
    }

    struct PendingMessage: Identifiable {
        let id = UUID()
        let conversationID: String
        let text: String
        let placement: RemoteOptimisticMessages.Placement
        let attachments: [DraftAttachment]
        var rowID: String { "local-\(id.uuidString)" }
        // Transient transcript input only; never an authoritative snapshot.
        var transcriptMessage: RemoteJSON {
            .object(["id": .string(rowID), "role": .string("user"), "text": .string(text),
                     "attachmentLabels": .array(attachments.filter { $0.photo == nil }.map { .string($0.name) }),
                     "images": .array(attachments.compactMap(\.provisionalImage)), "provisionalImages": .bool(true)])
        }
    }
    private enum MessageTarget: Equatable {
        case unresolved, newTurn, operation(String)
    }
    // Only the head can dispatch. Its receipt binds the rest to that operation;
    // a failed or uncertain send returns the whole remaining FIFO to the draft.
    private struct SendBuffer {
        var target: MessageTarget
        var messages: [PendingMessage] = []
        var validation: Task<Void, Never>?
    }
    private var buffers: [String: SendBuffer] = [:]
    var pendingMessage: PendingMessage? { selected.flatMap { buffers[$0]?.messages.first } }
    private var connectionNeedsReset = false
    var conversations: [RemoteJSON] = []
    private(set) var hasLoadedConversations = false
    var isLoadingConversations: Bool { !hasLoadedConversations && (busy || error == nil) }
    var models: [RemoteJSON] = []
    var library: RemoteJSON = .null
    private var pendingDefaultModelID: String?
    var defaultModelID: String { pendingDefaultModelID ?? library["defaultModel"].string ?? "" }
    var settings = RemoteSettingsDraft()
    private var settingsSaveTask: Task<Void, Never>?
    var selected: String? {
        didSet {
            guard selected != oldValue else { return }
            attachmentSelection = UUID()
            siteGeneration = UUID()
            immediateSend = nil
            snapshot = selected.flatMap { recentConversations.visit($0) ?? syncStates[$0]?.snapshot } ?? .null
            syncStates = syncStates.filter { needsTranscript($0.key) }
            transcriptViewStates = transcriptViewStates.filter { recentConversations.contains($0.key) }
            thinking.retain { recentConversations.contains($0) }
        }
    }
    var snapshot: RemoteJSON = .null {
        didSet {
            if snapshot.id != oldValue.id || snapshot["metadata"]["disabledTools"] != oldValue["metadata"]["disabledTools"] {
                siteGeneration = UUID()
            }
            sitePublications = nil
            recentConversations.update(snapshot)
            updateThinking(snapshot)
        }
    }
    var drafts: [String:String] = [:]
    private var optimisticMessages: [String: RemoteOptimisticMessages] = [:]
    /// Viewport intent belongs to a direct, foreground /turns send, not the
    /// optimistic row (whose identity is also used by queued input).
    private struct ImmediateSend {
        enum Phase {
            case submitting(latestRead: RemoteTranscriptSync?)
            case accepted(RemoteJSON)
            case delivered(messageID: String)
        }
        let conversationID: String
        let rowID: String
        let text: String
        let baseline: RemoteTranscriptSync
        var phase: Phase = .submitting(latestRead: nil)
        // Incremental reads retain prepended history in their assembled snapshot.
        var pagedMessageIDs: Set<String> = []

        func deliveredIndex(in state: RemoteTranscriptSync, receipt: RemoteJSON) -> Int? {
            let messages = state.snapshot["messages"].array
            let previous = baseline.snapshot["messages"].array
            let knownIDs = Set((previous + baseline.snapshot["pendingInput"].array).map(\.id))
            func isNewUser(_ message: RemoteJSON) -> Bool {
                message["role"].string == "user" && !message.id.isEmpty && !knownIDs.contains(message.id)
            }
            if receipt["messageID"] != .null {
                return messages.firstIndex { $0.id == receipt["messageID"].string && isNewUser($0) }
            }

            // Legacy ACKs identify only the operation. The optimistic mapper
            // can be more permissive; only pin with an intact pre-send tail,
            // the acknowledged operation, and a unique new matching user row.
            guard let operation = receipt["operationID"].string, !operation.isEmpty,
                  operation == state.snapshot["operation"]["id"].string,
                  operation != baseline.snapshot["operation"]["id"].string else { return nil }
            let start: Int
            if let tail = previous.last {
                guard let index = messages.firstIndex(where: { $0.id == tail.id }) else { return nil }
                start = index + 1
            } else {
                guard baseline.total == 0, state.offset == 0 else { return nil }
                start = 0
            }
            let matches = messages.indices.dropFirst(start).filter {
                isNewUser(messages[$0]) && messages[$0]["text"].string == text
            }
            return matches.count == 1 ? matches.first : nil
        }
    }
    private var immediateSend: ImmediateSend?
    private var deletions = RemoteSessionDeletions()
    // A notice can be acknowledged while a DELETE defers a resident history or
    // a send loses its acknowledgement. Keep it dirty until a read applies or it leaves cache.
    private var deferredHistoryRefreshes: Set<String> = []
    // Invalidate reads spanning local sends/deletions so they cannot roll back UI state.
    private var snapshotGeneration = 0
    var displaySnapshot: RemoteJSON {
        guard let selected else { return snapshot }
        let projected = optimisticMessages[selected]?.project(snapshot) ?? snapshot
        guard projected.id == selected, case .object(var fields) = projected else { return projected }
        let local = predispatchMessages(for: selected).filter { $0.placement == .transcript }
        guard !local.isEmpty else { return projected }
        fields["messages"] = .array(projected["messages"].array + local.map(\.transcriptMessage))
        return .object(fields)
    }
    var awaitingSendSnapshot: Bool { selected.flatMap { optimisticMessages[$0]?.awaitingSnapshot } ?? false }
    private var recentConversations = RecentConversationCache()
    @ObservationIgnored private var transcriptViewStates: [String: TranscriptViewState] = [:]
    private var syncStates: [String: RemoteTranscriptSync] = [:]
    // A validation read may finish after the three-entry UI cache evicts its session.
    private func needsTranscript(_ id: String) -> Bool {
        recentConversations.contains(id) || buffers[id] != nil || sending[id] != nil
    }
    private var readTickets: [String: Int] = [:]
    private struct ConversationReadContext: Equatable {
        let host: Int
        let connection: Int
        let snapshot: Int
    }
    @MainActor private final class ConversationRead {
        let context: ConversationReadContext
        let ticket: Int
        var task: Task<Void, Never>?
        private var result: Result<Bool, Error>?
        private var waiters: [UUID: CheckedContinuation<Bool, Error>] = [:]

        init(context: ConversationReadContext, ticket: Int) {
            self.context = context; self.ticket = ticket
        }
        // Cancelling one observer detaches only that waiter. The common read can
        // still warm the cache or satisfy another caller, without blocking scene
        // teardown/background-send handoff on Task.value's uncancellable wait.
        func value() async throws -> Bool {
            let id = UUID()
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await withCheckedThrowingContinuation { continuation in
                    if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                    else if let result { continuation.resume(with: result) }
                    else { waiters[id] = continuation }
                }
            } onCancel: {
                Task { @MainActor in self.waiters.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
            }
        }
        func finish(_ result: Result<Bool, Error>) {
            guard self.result == nil else { return }
            self.result = result
            let pending = waiters.values
            waiters.removeAll()
            for waiter in pending { waiter.resume(with: result) }
        }
    }
    @ObservationIgnored private var conversationReads: [String: ConversationRead] = [:]
    private var conversationReadContext: ConversationReadContext {
        .init(host: hostGeneration, connection: connectionGeneration, snapshot: snapshotGeneration)
    }
    private(set) var loadingConversations: Set<String> = []
    private var loadingEarlier: [String: UUID] = [:]
    var isLoadingEarlierMessages: Bool { selected.map { loadingEarlier[$0] != nil } ?? false }
    var hasEarlierMessages: Bool { selected.flatMap { syncStates[$0]?.hasEarlier } ?? false }
    private var hostGeneration = 0
    private var connectionGeneration = 0 { didSet { imageRatios.removeAll() } }
    private var catalogReadTicket = 0
    private var toolAvailabilityRevision = 0
    fileprivate struct ToolAvailabilityContext: Equatable {
        let query: RemoteSessionCreation.AvailabilityQuery
        let host: Int
        let backend: [String?]
        let connection: Int
    }
    struct ToolAvailabilityRequest: Equatable {
        fileprivate let context: ToolAvailabilityContext
        fileprivate let connected: Bool
        fileprivate let revision: Int
    }
    private var toolAvailabilityContext: ToolAvailabilityContext?
    private var toolAvailabilityStatuses: [String: Bool] = [:]
    @ObservationIgnored private var toolAvailabilityReadTicket = 0
    @ObservationIgnored private var toolAvailabilityUnsupportedContext: ToolAvailabilityContext?
    private(set) var observationGeneration = 0
    private var observationTask: Task<Void, Never>?
    private(set) var lastChangeNotification: RemoteChangeNotification?
    private(set) var reconnectDelay = 1.5
    private let sleep: @Sendable (Double) async throws -> Void
    private enum ImageMode: Hashable { case cacheOnly, download, metadata }
    // Never serve a publication from a retained navigation snapshot after a
    // session switch, revocation or host replacement. Recheck after each read.
    @ObservationIgnored private var sitePublications: Set<UUID>?
    private(set) var siteGeneration = UUID()
    private struct ImageID: Hashable {
        let conversation: UUID
        let messageID: String
        let key: RemoteImageCache.Key
    }
    private struct ImageRequest: Hashable {
        let image: ImageID
        let mode: ImageMode
    }
    private struct ImageResult: Sendable {
        var bytes: (Data, String)?
        var ratio: CGFloat?
    }
    private struct ImageFlight {
        let owner: UUID
        let connection: Int
        let task: Task<ImageResult, Error>
    }
    @ObservationIgnored private var imageFlights: [ImageRequest: ImageFlight] = [:]
    // Presence with a nil value records a checked but unavailable ratio.
    @ObservationIgnored private var imageRatios: [ImageID: CGFloat?] = [:]
    private let imageCache: RemoteImageCache
    private struct UploadedPhoto {
        let conversation: UUID
        let asset: UUID
        let attachment: DraftAttachment
    }
    // Keep a small hot set for the immediate handoff and when protected disk
    // storage is unavailable. Older assets still use the ordinary disk cache.
    @ObservationIgnored private var recentUploadedPhotos: [UploadedPhoto] = []
    @ObservationIgnored private var imageReads: [UUID: UUID] = [:]
    @ObservationIgnored private var imageCatalog: Set<UUID>?
    private let client: any RemoteTransport
    private let backgroundTime: any SendBackgroundTime
    private var backgroundEnd: (() -> Void)?
    private var backgroundToken: UUID?
    private var sendIntents: Set<UUID> = []
    private var sendTasks: [UUID: Task<Void, Never>] = [:]
    private var sceneIsBackground = false
    private var sceneGeneration = 0
    private var sceneObserver: Task<Void, Never>?
    private var backgroundSetup: Task<Void, Never>?
    private var sceneDisconnect: Task<Void, Never>?
    private var disconnectScheduled = false
    private var hostIsActive: Bool
    private var needsHostCatchUp = false
    @ObservationIgnored private var connectionWork: Task<Void, Never>?
    // Only the switcher retains a fully applied notice across disconnects.
    @ObservationIgnored private var cachedHostNotice: RemoteChangeNotification?
    private let clientLabel: () -> String?
    private let saveHost: (PairingUpdate) throws -> Void
    @ObservationIgnored private var pendingPairingUpdate: PairingUpdate?
    private let forgetHost: () throws -> Void
    init(client: any RemoteTransport = RelayClient(),
         imageCache: RemoteImageCache? = nil,
         backgroundTime: any SendBackgroundTime = NoSendBackgroundTime(),
         clientLabel: @escaping () -> String? = { nil },
         loadHost: () throws -> PairedHost? = { nil },
         saveHost: @escaping (PairingUpdate) throws -> Void = { _ in },
         forgetHost: @escaping () throws -> Void = {},
         sleep: @escaping @Sendable (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
         thinkingSleep: @escaping @Sendable (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
         hostIsActive: Bool = true) {
        // Synthetic stores never inspect or prune the app's persistent files.
        self.imageCache = imageCache ?? (client is RelayClient ? .standard :
            RemoteImageCache(root: URL.temporaryDirectory.appending(path: UUID().uuidString)))
        self.thinking = ThinkingIndicatorLifecycle(sleep: thinkingSleep)
        self.client = client; self.backgroundTime = backgroundTime
        self.clientLabel = clientLabel
        self.saveHost = saveHost; self.forgetHost = forgetHost
        self.hostIsActive = hostIsActive
        self.sleep = sleep
        do {
            host = try loadHost()
            // A newly saved invitation may point at the same host as a previous
            // pairing. Do not inherit its bytes before the new handshake.
            if let host, host.invitation.secret != nil { self.imageCache.purge(.init(host)) }
        } catch { self.error = error.localizedDescription }
    }
    private func updateThinking(_ value: RemoteJSON) {
        let id = value["id"].string ?? ""
        let stopPending = pendingStops[id].map { $0 == value["operation"]["id"].string } ?? false
        let mutatingBeforeEntry = mutations.contains(.conversation(id)) && value["activeToolCallID"].string?.isEmpty != false
        thinking.update(value, suppressed: stopPending || cancellingOperations[id] != nil ||
                        deletions.pendingIDs.contains(id) || mutatingBeforeEntry, connected: connected)
    }
    var active: Bool { RemoteMessageSubmission.isActive(snapshot) || currentOperationID != nil }
    private var currentOperationID: String? {
        guard let id = selected else { return nil }
        if let accepted = acceptedOperations[id] { return accepted }
        return RemoteMessageSubmission.isActive(snapshot) ? snapshot["operation"]["id"].string : nil
    }
    private func isCancelling(_ id: String) -> Bool {
        let value = syncStates[id]?.snapshot ?? conversations.first(where: { $0.id == id }) ?? .null
        return cancellingOperations[id] != nil || value["operation"]["state"].string == "cancelling"
    }
    var canSend: Bool {
        guard hostIsActive, host != nil, let id = selected,
              !draftAttachments.isEmpty || !(drafts[id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return !isUpdatingConversation(id) && !isCancelling(id) && !uncertainSends.contains(id)
    }
    var canStop: Bool {
        guard canModifyHost, let id = selected, currentOperationID != nil, sending[id] == nil else { return false }
        return !mutations.contains(.conversation(id)) && !isCancelling(id)
    }
    enum ApprovalChoice {
        case alwaysDeny, allowForSession, allowOnce

        var approved: Bool { self != .alwaysDeny }
        var remember: Bool { self != .allowOnce }
    }

    /// The immutable approval the user actually saw, never a lookup at task entry.
    struct ApprovalTarget: Hashable, Sendable {
        let conversationID: String
        let operationID: String
        let approvalID: String

        init?(snapshot: RemoteJSON) {
            guard let conversation = snapshot["id"].string, !conversation.isEmpty,
                  let operation = snapshot["approval"]["operationID"].string, !operation.isEmpty,
                  let approval = snapshot["approval"]["id"].string, !approval.isEmpty else { return nil }
            conversationID = conversation; operationID = operation; approvalID = approval
        }
    }
    var canApprove: Bool {
        ApprovalTarget(snapshot: snapshot).map { canApprove($0) } ?? false
    }
    func canApprove(_ target: ApprovalTarget) -> Bool {
        guard canModifyHost, selected == target.conversationID, sending[target.conversationID] == nil,
              ApprovalTarget(snapshot: snapshot) == target,
              snapshot["operation"]["id"].string == target.operationID,
              snapshot["operation"]["state"].string == "awaiting_approval" else { return false }
        return !mutations.contains(.conversation(target.conversationID)) && !isCancelling(target.conversationID)
    }
    func canDeleteConversation(_ value: RemoteJSON) -> Bool {
        // DELETE serializes with local writes; the host cancels and settles any active run.
        canModifyHost && !isUpdatingConversation(value.id) && sending[value.id] == nil
    }
    private func scope(for path: String) -> MutationScope {
        if path == "/v1/library" { return .library }
        if path == "/v1/conversations" { return .creation }
        let parts = path.split(separator: "/")
        if parts.count >= 3, parts[0] == "v1", parts[1] == "conversations" { return .conversation(String(parts[2])) }
        return .request(path)
    }
    private func showConnectionError(_ failure: Error) {
        guard !Task.isCancelled, !(failure is CancellationError) else { return }
        hasConnectionFailure = true
        // The banner must never hide an uncertain-delivery warning or other action error.
        guard error == nil || connectionError else { return }
        error = failure.localizedDescription
        connectionError = true
    }
    private func recordDisconnectedFailure(_ failure: Error, connection: Int) async {
        guard connection == connectionGeneration, !Task.isCancelled, !(failure is CancellationError) else { return }
        let transportConnected = await client.isConnected
        guard connection == connectionGeneration, !Task.isCancelled else { return }
        if !transportConnected { connected = false; showConnectionError(failure) }
    }

    func transcriptViewState(for id: String?) -> TranscriptViewState? {
        guard let id, recentConversations.contains(id) else { return nil }
        return transcriptViewStates[id] ?? TranscriptViewState(generation: hostGeneration)
    }
    func saveTranscriptViewState(_ value: TranscriptViewState, for id: String) {
        guard value.generation == hostGeneration, recentConversations.contains(id) else { return }
        transcriptViewStates[id] = value
    }
    func transcriptSendPin(for id: String) -> TranscriptSendPin? {
        guard let send = immediateSend, send.conversationID == id, case .delivered = send.phase else { return nil }
        let rowID = send.rowID
        return TranscriptSendPin(rowID: rowID) { [weak self] in
            guard let self, let send = self.immediateSend, send.rowID == rowID,
                  send.conversationID == id, case .delivered = send.phase else { return false }
            self.immediateSend = nil
            return true
        }
    }
    private func matchedImmediateSend(_ send: ImmediateSend, receipt: RemoteJSON,
                                      in state: RemoteTranscriptSync) -> ImmediateSend? {
        guard let index = send.deliveredIndex(in: state, receipt: receipt) else { return nil }
        let messageID = state.snapshot["messages"].array[index].id
        // Projection relabels messages in place. Check the confirmed canonical
        // row is the one that actually inherited this send's local ID.
        guard !send.pagedMessageIDs.contains(messageID),
              let projected = optimisticMessages[send.conversationID]?.project(state.snapshot)["messages"].array,
              projected.indices.contains(index), projected[index].id == send.rowID else { return nil }
        var send = send
        send.phase = .delivered(messageID: messageID)
        return send
    }
    private func recordLiveTranscript(_ state: RemoteTranscriptSync) {
        guard var send = immediateSend, send.conversationID == state.snapshot.id else { return }
        switch send.phase {
        case .submitting:
            send.phase = .submitting(latestRead: state)
            immediateSend = send
        case .accepted(let receipt):
            // /turns commits before ACK. If the first post-ACK live page can't
            // confirm delivery, don't wait for old history to supply a match.
            immediateSend = matchedImmediateSend(send, receipt: receipt, in: state)
        case .delivered(let messageID):
            if !state.snapshot["messages"].array.contains(where: { $0.id == messageID }) { immediateSend = nil }
        }
    }
    // A provisional UUID is valid only on its own still-local row. After upload
    // match by the host's immutable asset UUID, not a row ID or filename.
    private func localAttachment(_ conversationID: String, _ rowID: String, _ asset: UUID, in cid: UUID) -> DraftAttachment? {
        if selected == conversationID,
           let message = predispatchMessages(for: conversationID).first(where: { $0.rowID == rowID }),
           let item = message.attachments.first(where: { $0.id == asset && $0.photo != nil }) { return item }
        return recentUploadedPhotos.last { $0.conversation == cid && $0.asset == asset }?.attachment
    }

    func localImage(_ conversationID: String, _ rowID: String, _ asset: UUID) -> (id: UUID, data: Data, mime: String, preview: Data?)? {
        guard hostIsActive, let host, host.invitation.secret == nil,
              let cid = UUID(uuidString: conversationID), canReadImages(in: cid),
              let item = localAttachment(conversationID, rowID, asset, in: cid), let photo = item.photo else { return nil }
        return (item.id, item.data, photo.mediaType, item.preview)
    }

    private func canReadImages(in cid: UUID) -> Bool {
        imageCatalog?.contains(cid) != false && !deletions.pendingIDs.contains { UUID(uuidString: $0) == cid }
    }

    private func seedUploadedPhotos(_ attachments: [DraftAttachment], in conversationID: String) {
        guard !attachments.isEmpty, hostIsActive, let host, host.invitation.secret == nil,
              let cid = UUID(uuidString: conversationID), canReadImages(in: cid) else { return }
        let namespace = RemoteImageCache.Namespace(host)
        for item in attachments {
            guard let photo = item.photo, let reference = item.uploaded, let asset = UUID(uuidString: reference.id),
                  photo.matches(reference, byteCount: item.data.count) else { continue }
            recentUploadedPhotos.removeAll { $0.conversation == cid && $0.asset == asset }
            recentUploadedPhotos.append(.init(conversation: cid, asset: asset, attachment: item))
            imageCache.seedUpload(item.data, namespace, cid, asset: asset, mediaType: photo.mediaType)
        }
        while recentUploadedPhotos.count > 32
            || recentUploadedPhotos.reduce(0, { $0 + $1.attachment.data.count }) > MessageImageLimits.bytes {
            recentUploadedPhotos.removeFirst()
        }
    }

    func imageData(_ conversationID: String, _ messageID: String, _ source: MarkdownImageSource,
                   _ cacheOnly: Bool) async throws -> (Data, String)? {
        try await resolveImage(conversationID, messageID, source, cacheOnly ? .cacheOnly : .download).bytes
    }

    func imageRatio(_ conversationID: String, _ messageID: String, _ source: MarkdownImageSource) async -> CGFloat? {
        try? await resolveImage(conversationID, messageID, source, .metadata).ratio
    }

    func siteRead(_ conversationID: String, _ messageID: UUID, _ path: String?, _ offset: UInt64, _ length: UInt32) async throws -> Data {
        let owner = siteGeneration, connection = connectionGeneration
        guard let cid = UUID(uuidString: conversationID) else { throw RemoteFailure("Invalid conversation identifier.") }
        func checkCurrent() throws {
            try Task.checkCancellation()
            guard hostIsActive, let host, host.invitation.secret == nil, connected else {
                throw RemoteFailure(Self.hostConnectionRequiredMessage)
            }
            guard siteGeneration == owner, connectionGeneration == connection,
                  selected == conversationID, snapshot.id == conversationID else { throw CancellationError() }
            if sitePublications == nil {
                sitePublications = Set(RemoteTranscriptRow.project(snapshot).compactMap { row -> UUID? in
                    guard case let .site(site) = row.content, site.onlineURL == nil else { return nil }
                    return site.messageID
                })
            }
            guard sitePublications?.contains(messageID) == true else { throw CancellationError() }
        }
        try checkCurrent()
        let bytes = try await client.siteRead(cid, messageID: messageID, path: path, offset: offset, length: length)
        try checkCurrent()
        return bytes
    }

    private func rememberRatio(_ ratio: CGFloat?, for id: ImageID) {
        // A late empty metadata reply must not replace dimensions from a full download.
        if ratio == nil, imageRatios[id] != nil { return }
        if imageRatios.count >= 2048, imageRatios[id] == nil, let first = imageRatios.keys.first {
            imageRatios.removeValue(forKey: first)
        }
        imageRatios.updateValue(ratio, forKey: id)
    }

    private func resolveImage(_ conversationID: String, _ messageID: String, _ source: MarkdownImageSource,
                              _ mode: ImageMode) async throws -> ImageResult {
        guard conversationID.utf8.count == 36, let cid = UUID(uuidString: conversationID) else {
            throw RemoteFailure("Invalid conversation identifier.")
        }
        guard hostIsActive, let host, host.invitation.secret == nil else {
            throw RemoteFailure(Self.hostConnectionRequiredMessage)
        }
        guard canReadImages(in: cid) else {
            throw RemoteFailure("Conversation is no longer available.")
        }
        let namespace = RemoteImageCache.Namespace(host), connection = connectionGeneration, token = UUID()
        imageReads[token] = cid
        defer { imageReads.removeValue(forKey: token) }
        func checkCurrent() throws {
            try Task.checkCancellation()
            guard hostIsActive, imageReads[token] == cid, connection == connectionGeneration,
                  self.host.map(RemoteImageCache.Namespace.init) == namespace else { throw CancellationError() }
        }
        try checkCurrent()
        if case let .asset(asset) = source,
           let item = localAttachment(conversationID, messageID, asset, in: cid), let photo = item.photo {
            let ratio = CGFloat(photo.width) / CGFloat(photo.height)
            if mode == .metadata { return ImageResult(ratio: ratio) }
            return ImageResult(bytes: (item.data, photo.mediaType), ratio: ratio)
        }
        let id = ImageID(conversation: cid, messageID: messageID, key: .init(messageID: messageID, source: source))
        if mode == .metadata {
            if let memo = imageRatios[id] { return ImageResult(ratio: memo) }
            // A remote URL would require downloading bytes just to measure it.
            if case .https = source { return ImageResult() }
            guard connected else { return ImageResult() }
        }
        let request = ImageRequest(image: id, mode: mode)
        let task: Task<ImageResult, Error>
        if let flight = imageFlights[request], flight.connection == connection, imageReads[flight.owner] == cid {
            task = flight.task
        } else {
            task = Task { @MainActor in
                try checkCurrent()
                if mode != .metadata {
                    let cached = await imageCache.read(namespace, cid, id.key)
                    try checkCurrent()
                    if cached != nil || mode == .cacheOnly { return ImageResult(bytes: cached) }
                }
                guard connected else { throw RemoteFailure(Self.hostConnectionRequiredMessage) }
                let response: RemoteJSON
                do { response = try await requestImage(id, source: source, metadataOnly: mode == .metadata) }
                catch {
                    try checkCurrent()
                    if mode == .metadata { rememberRatio(nil, for: id) }
                    throw error
                }
                try checkCurrent()
                let ratio = Self.aspectRatio(response)
                if mode == .metadata {
                    rememberRatio(ratio, for: id)
                    return ImageResult(ratio: ratio)
                }
                let bytes = try await imageCache.store(response, namespace, cid, id.key)
                try checkCurrent()
                if let ratio { rememberRatio(ratio, for: id) }
                return ImageResult(bytes: bytes, ratio: ratio)
            }
            imageFlights[request] = ImageFlight(owner: token, connection: connection, task: task)
        }
        defer { if imageFlights[request]?.owner == token { imageFlights.removeValue(forKey: request) } }
        // One recycled cell must not cancel another reader's request. Each waiter still
        // verifies its own cancellation and host/conversation lifetime before returning.
        let result = await task.result
        try checkCurrent()
        if mode == .download, selected == conversationID, case let .failure(failure) = result,
           !(failure is CancellationError) {
            // Tiles have a retry state; show the actionable reason only for an explicit tap.
            error = failure.localizedDescription
        }
        return try result.get()
    }

    private static func aspectRatio(_ response: RemoteJSON) -> CGFloat? {
        guard let width = response["width"].number, let height = response["height"].number,
              width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        let ratio = CGFloat(width / height)
        return ratio.isFinite && ratio > 0 ? ratio : nil
    }

    private func requestImage(_ id: ImageID, source: MarkdownImageSource, metadataOnly: Bool) async throws -> RemoteJSON {
        let base = "/v1/conversations/\(id.conversation.uuidString.lowercased())"
        let value: String
        switch source {
        case let .asset(asset):
            let uuid = asset.uuidString.lowercased()
            if !metadataOnly { return try await client.request("GET", "\(base)/images/\(uuid)") }
            value = "asset:" + uuid
        case let .workspace(path):
            guard !path.contains("://") else { throw RemoteFailure("Invalid workspace image path.") }
            value = path
        case let .https(url):
            guard url.prefix(8).lowercased() == "https://" else { throw RemoteFailure("Invalid HTTPS image URL.") }
            value = url
        }
        do {
            return try await client.request("POST", "\(base)/message-image", body: .object([
                "messageID": .string(id.messageID), "source": .string(value), "metadataOnly": .bool(metadataOnly)
            ]))
        } catch let failure as RemoteFailure where failure.statusCode == 403
                  && failure.message == "This operation is unavailable to remote devices." {
            throw RemoteFailure("Update and relaunch Exec on the host to preview this image.",
                                kind: failure.kind, statusCode: failure.statusCode)
        }
    }

    /// Call on the discarded store after the saved-host directory commits a forget.
    func purgeCachedImages() {
        siteGeneration = UUID()
        imageReads.removeAll(); imageRatios.removeAll(); imageCatalog = nil
        recentUploadedPhotos.removeAll()
        if let host { imageCache.purge(.init(host)) }
    }

    func pair(_ text: String) async {
        guard !isConnecting, !hasPendingCommands else { return }
        do {
            let invitation = try PairingInvitation.parse(text)
            let host = PairedHost(invitation: invitation, deviceName: ClientLabel.fallback)
            // Preserve the identity even when pairing acknowledgement is lost.
            try saveHost(PairingUpdate(credential: host, reportedType: nil))
            clearConversationState()
            replaceCredential(host)
            await connect()
        } catch { self.error = error.localizedDescription }
    }
    func connect(resetBackoff: Bool = true) async {
        guard let host, canReconnect, !Task.isCancelled, !sceneIsBackground || backgroundEnd != nil else { return }
        cancelConversationReads()
        connectionGeneration += 1
        snapshotGeneration += 1
        let generation = connectionGeneration
        isConnecting = true; connected = false; connectionNeedsReset = false
        if connectionError { error = nil }
        let task = Task {
            defer { isConnecting = false; connectionWork = nil }
            await runConnection(host, generation: generation, resetBackoff: resetBackoff)
        }
        connectionWork = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: { task.cancel() }
    }

    private func runConnection(_ credential: PairedHost, generation: Int, resetBackoff: Bool) async {
        var host = credential
        guard hostIsActive, generation == connectionGeneration, !Task.isCancelled else { return }
        do {
            // Only reads may be interrupted here; pending commands gate reconnect.
            let wasConnected = await client.isConnected
            guard generation == connectionGeneration, !Task.isCancelled else { return }
            if wasConnected { await client.disconnect() }
            guard generation == connectionGeneration, !Task.isCancelled else { return }
            // Label only the encrypted hello; keep the saved pairing identity untouched.
            var handshake = credential
            handshake.deviceName = ClientLabel.normalized(clientLabel() ?? ClientLabel.fallback)
            let reportedType = try await client.connect(handshake)
            guard generation == connectionGeneration, !Task.isCancelled else { return }
            hasConnectionFailure = false
            host.invitation.secret = nil
            // The paired key is already in memory. Never require a Keychain write
            // while locked; its WhenUnlockedThisDeviceOnly protection is unchanged.
            pendingPairingUpdate = PairingUpdate(credential: host, reportedType: reportedType ?? pendingPairingUpdate?.reportedType)
            if !sceneIsBackground { persistPendingPairingUpdate() }
            self.host = host
            connected = true
            if sceneIsBackground {
                scheduleBuffers()
                return // Handoff needs only a fresh target read, not models/catalog.
            }
            if connectionError { error = nil }
            let models = try await client.request("GET", "/v1/models").array
            guard generation == connectionGeneration, !Task.isCancelled else { return }
            self.models = models
            // A reactivated Mac already has a usable catalog. Its first notice
            // will catch up changed revisions; legacy peers fall back to polling.
            if !needsHostCatchUp { try await refresh() }
            guard generation == connectionGeneration, !Task.isCancelled else { return }
            scheduleBuffers()
            if resetBackoff { reconnectDelay = 1.5 }
        } catch {
            guard generation == connectionGeneration, !Task.isCancelled, !(error is CancellationError) else { return }
            let transportConnected = await client.isConnected
            guard generation == connectionGeneration, !Task.isCancelled else { return }
            connected = transportConnected
            if connected {
                self.error = error.localizedDescription
                // A failed catalog read must not strand input on a healthy socket.
                // Each queue still requires its own successful conversation read.
                scheduleBuffers()
            } else { showConnectionError(error) }
            reconnectDelay = min(reconnectDelay * 2, 30)
        }
    }

    private func persistPendingPairingUpdate() {
        guard let pendingPairingUpdate else { return }
        do {
            try saveHost(pendingPairingUpdate)
            self.pendingPairingUpdate = nil
        } catch {
            // Keep the accepted key and metadata in memory without blocking an authenticated session.
            self.error = error.localizedDescription
        }
    }

    enum SceneState { case active, inactive, background }

    func activateHost() {
        hostIsActive = true
        // Cached rows can be displayed before they are safe mutation targets.
        needsHostCatchUp = hasLoadedConversations
        reconnectDelay = 1.5
    }

    func replaceCredential(_ credential: PairedHost) {
        purgeCachedImages()
        if host.map(RemoteImageCache.Namespace.init) != .init(credential) { imageCache.purge(.init(credential)) }
        host = credential
        pendingPairingUpdate = nil
        cachedHostNotice = nil
    }

    /// Caches stay resident, but no work can reconnect this store while another
    /// host is selected. Drain all socket owners before releasing the old host.
    func deactivateHost() async {
        hostIsActive = false
        recentUploadedPhotos.removeAll()
        sceneGeneration += 1
        observationGeneration += 1
        let observation = observationTask, scene = sceneObserver
        let setup = backgroundSetup, teardown = sceneDisconnect, connection = connectionWork
        observation?.cancel(); scene?.cancel(); setup?.cancel(); connection?.cancel()
        restoreAllBuffers() // Restore not-yet-sent text to this host's draft.
        if let lastChangeNotification { cachedHostNotice = lastChangeNotification }
        await disconnectConnection()
        await observation?.value
        await scene?.value
        await setup?.value
        await teardown?.value
        await connection?.value
        observationTask = nil; sceneObserver = nil; backgroundSetup = nil; sceneDisconnect = nil
        disconnectScheduled = false; sceneIsBackground = false
    }

    /// Synchronous scene intent; temporary inactivity does not replace the owner.
    func sceneChanged(_ state: SceneState) {
        guard hostIsActive, state != .inactive else { return }
        if state == .active {
            guard sceneIsBackground || sceneObserver == nil else { return }
            sceneIsBackground = false
            sceneGeneration += 1
            disconnectScheduled = false
            backgroundSetup?.cancel()
            let setup = backgroundSetup, teardown = sceneDisconnect, generation = sceneGeneration
            sceneObserver = Task {
                await setup?.value
                await teardown?.value
                guard !Task.isCancelled, generation == sceneGeneration, !sceneIsBackground else { return }
                // A background send can authenticate while the Keychain is locked.
                persistPendingPairingUpdate()
                await observe()
            }
            return
        }
        guard !sceneIsBackground else { return }
        sceneIsBackground = true
        immediateSend = nil
        sceneGeneration += 1
        // Pause read observation, without invoking observe()'s owner teardown.
        observationGeneration += 1
        observationTask?.cancel()
        sceneObserver?.cancel(); sceneObserver = nil
        if backgroundEnd == nil {
            stopSendWork()
            disconnectIfBackgroundIdle()
            return
        }
        let predecessor = observationTask, setup = backgroundSetup, teardown = sceneDisconnect
        let generation = sceneGeneration
        backgroundSetup = Task {
            // A rapid foreground/background cycle may still be draining an old
            // connect or disconnect. Neither may race this handoff's connection.
            await setup?.value
            await teardown?.value
            await predecessor?.value
            guard !Task.isCancelled, generation == sceneGeneration, sceneIsBackground,
                  backgroundEnd != nil, !buffers.isEmpty else { return }
            // At most one connection attempt for already-admitted input. No backoff
            // loop or polling survives in the background.
            if !connected { await connect() }
            guard !Task.isCancelled, generation == sceneGeneration, sceneIsBackground else { return }
            if connected { scheduleBuffers() }
            else { restoreAllBuffers() }
        }
    }

    private func beginSendIntent(_ id: UUID) {
        if sendIntents.isEmpty {
            let token = UUID()
            backgroundToken = token
            backgroundEnd = backgroundTime.begin { [weak self] in
                guard let self, backgroundToken == token else { return }
                endBackgroundTime()
                // Returning to the foreground wins over a late expiration.
                if sceneIsBackground {
                    stopSendWork()
                    disconnectIfBackgroundIdle()
                }
            }
        }
        sendIntents.insert(id)
    }
    private func endBackgroundTime() {
        backgroundToken = nil
        let end = backgroundEnd
        backgroundEnd = nil
        end?()
    }
    private func finishSendIntent(_ id: UUID) {
        guard sendIntents.remove(id) != nil else { return }
        sendTasks.removeValue(forKey: id)
        if sendIntents.isEmpty {
            if sceneIsBackground { backgroundSetup?.cancel() }
            endBackgroundTime()
            disconnectIfBackgroundIdle()
        }
    }
    private func stopSendWork() {
        backgroundSetup?.cancel()
        restoreAllBuffers()
        for task in sendTasks.values { task.cancel() }
    }
    private func disconnectIfBackgroundIdle() {
        guard hostIsActive, sceneIsBackground, backgroundEnd == nil, !disconnectScheduled else { return }
        disconnectScheduled = true
        let generation = sceneGeneration, predecessor = sceneDisconnect
        sceneDisconnect = Task {
            await predecessor?.value
            guard generation == sceneGeneration, sceneIsBackground, backgroundEnd == nil else { return }
            await disconnectConnection()
        }
    }

    func suspend() async {
        restoreAllBuffers()
        observationGeneration += 1
        // Retain the teardown chain so a concurrent foreground owner awaits it.
        observationTask?.cancel()
        await disconnectConnection()
    }
    private func disconnectConnection() async {
        cancelConversationReads()
        lastChangeNotification = nil
        connectionGeneration += 1
        snapshotGeneration += 1
        connected = false
        await client.disconnect()
    }
    func forget() async {
        guard canForget else { return }
        do {
            try forgetHost()
            purgeCachedImages()
            clearConversationState()
            host = nil
            pendingPairingUpdate = nil
            // Keep the foreground observer alive for a subsequent pairing.
            await disconnectConnection()
            error = nil
        } catch { self.error = error.localizedDescription }
    }
    /// Key the visible selector's task to configuration, backend identity,
    /// connection, shared settings changes and catalog revision notices.
    func toolAvailabilityRequest(model: RemoteJSON, settings: RemoteJSON) -> ToolAvailabilityRequest {
        toolAvailabilityRequest(query: .init(model: model, settings: settings))
    }
    private func toolAvailabilityRequest(query: RemoteSessionCreation.AvailabilityQuery) -> ToolAvailabilityRequest {
        .init(context: .init(query: query, host: hostGeneration,
                             backend: [host?.invitation.relay, host?.invitation.route, host?.invitation.hostKey],
                             connection: connectionGeneration),
              connected: connected, revision: toolAvailabilityRevision)
    }
    func toolAvailability(for request: ToolAvailabilityRequest) -> [String: Bool] {
        guard connected, request.context == toolAvailabilityRequest(query: request.context.query).context,
              request.context == toolAvailabilityContext else { return [:] }
        return toolAvailabilityStatuses
    }
    /// POST is a read here, like folder browsing: no mutation scope, selection
    /// writes, shared defaults or automatic retry. The screen owns cancellation.
    func refreshToolAvailability(_ request: ToolAvailabilityRequest) async {
        guard !Task.isCancelled, request.connected, !request.context.query.model.isEmpty,
              request == toolAvailabilityRequest(query: request.context.query) else { return }
        toolAvailabilityReadTicket += 1
        let ticket = toolAvailabilityReadTicket
        if toolAvailabilityContext != request.context {
            toolAvailabilityContext = request.context
            if !toolAvailabilityStatuses.isEmpty { toolAvailabilityStatuses = [:] }
        }
        if let unsupported = toolAvailabilityUnsupportedContext,
           unsupported.host == request.context.host, unsupported.backend == request.context.backend,
           unsupported.connection == request.context.connection { return }
        do {
            let response = try await client.request("POST", "/v1/tools/availability", body: request.context.query.body)
            guard !Task.isCancelled, ticket == toolAvailabilityReadTicket,
                  request == toolAvailabilityRequest(query: request.context.query) else { return }
            guard case .object = response else { return }
            let statuses = RemoteSessionCreation.availabilityStatuses(response)
            if statuses != toolAvailabilityStatuses { toolAvailabilityStatuses = statuses }
        } catch {
            guard !Task.isCancelled, !(error is CancellationError), ticket == toolAvailabilityReadTicket,
                  request == toolAvailabilityRequest(query: request.context.query) else { return }
            if let status = (error as? RemoteFailure)?.statusCode, [404, 405, 501].contains(status) {
                // Older hosts stay conservatively unknown. Re-probe only on a
                // new connection, not on each catalog notice or model edit.
                toolAvailabilityUnsupportedContext = request.context
            } else {
                await recordDisconnectedFailure(error, connection: request.context.connection)
            }
            // Keep the last successful same-context booleans on read failure.
        }
    }
    func browseFolders(_ path: String?, showHidden: Bool) async throws -> RemoteJSON {
        guard connected else { throw RemoteFailure(Self.hostConnectionRequiredMessage) }
        let connection = connectionGeneration
        do {
            return try await client.request("POST", "/v1/workspaces/browse", body: .object([
                "path": .optional(path), "showHidden": .bool(showHidden)
            ]))
        } catch {
            await recordDisconnectedFailure(error, connection: connection)
            throw error
        }
    }
    private func cancelConversationReads() {
        for read in conversationReads.values {
            read.task?.cancel()
            read.finish(.failure(CancellationError()))
        }
        conversationReads.removeAll()
        loadingConversations.removeAll()
        loadingEarlier.removeAll()
    }
    private func clearConversationState() {
        cancelConversationReads()
        restoreAllBuffers()
        hasConnectionFailure = false
        hostGeneration += 1
        toolAvailabilityContext = nil
        if !toolAvailabilityStatuses.isEmpty { toolAvailabilityStatuses = [:] }
        toolAvailabilityUnsupportedContext = nil
        thinking.reset()
        transcriptViewStates.removeAll()
        settings = RemoteSettingsDraft()
        recentConversations = RecentConversationCache()
        syncStates = [:]; readTickets = [:]; loadingEarlier = [:]; loadingConversations = []
        pendingStops = [:]; cancelledAwaitingRead = [:]
        conversationConnections = [:]; acceptedOperations = [:]; cancellingOperations = [:]; uncertainSends = []
        models = []; library = .null; hasLoadedLibrary = false; pendingDefaultModelID = nil
        optimisticMessages = [:]
        deletions = RemoteSessionDeletions(); deferredHistoryRefreshes = []
        snapshotGeneration += 1
        selected = nil; snapshot = .null; conversations = []; drafts = [:]; attachmentDrafts = [:]; attachmentSends = [:]
        hasLoadedConversations = false
    }
    @discardableResult func refresh() async throws -> Bool {
        guard hostIsActive, !Task.isCancelled else { return false }
        let generation = hostGeneration, connection = connectionGeneration, readGeneration = snapshotGeneration
        // Prioritize the visible turn on explicit/full refreshes.
        let visibleID = selected
        var readFailure: Error?
        if let id = visibleID {
            do { try await refreshConversation(id) }
            catch { readFailure = error }
        }
        guard generation == hostGeneration, connection == connectionGeneration,
              readGeneration == snapshotGeneration, !Task.isCancelled else { return false }
        guard try await refreshCatalog() else { return false }
        if selected == visibleID, let readFailure { throw readFailure }
        return true
    }
    @discardableResult private func refreshCatalog(invalidateToolAvailability: Bool = false) async throws -> Bool {
        let generation = hostGeneration, readGeneration = snapshotGeneration, connection = connectionGeneration
        catalogReadTicket += 1
        let ticket = catalogReadTicket
        let list: [RemoteJSON], settings: RemoteJSON
        do {
            guard case .array(let rows) = try await client.request("GET", "/v1/conversations") else {
                throw RemoteFailure("Invalid conversation catalog.")
            }
            list = rows
            guard generation == hostGeneration, connection == connectionGeneration, !Task.isCancelled,
                  readGeneration == snapshotGeneration, ticket == catalogReadTicket else { return false }
            settings = try await client.request("GET", "/v1/library")
        } catch {
            guard generation == hostGeneration, connection == connectionGeneration, !Task.isCancelled,
                  readGeneration == snapshotGeneration, ticket == catalogReadTicket else { return false }
            throw error
        }
        guard generation == hostGeneration, connection == connectionGeneration, !Task.isCancelled,
              readGeneration == snapshotGeneration, ticket == catalogReadTicket else { return false }
        guard case .object = settings else { throw RemoteFailure("Invalid shared settings response. Refresh the library before editing.") }
        // Identical legacy polling reads must not cancel a slow selector task.
        // A catalog revision notice can still signal capability/auth changes
        // without changing the library payload itself.
        if invalidateToolAvailability || !hasLoadedLibrary || library != settings {
            toolAvailabilityRevision += 1
        }
        conversations = deletions.reconcile(list); library = settings
        hasLoadedConversations = true; hasLoadedLibrary = true
        let ids = Set(conversations.compactMap { $0["id"].string }).union(deletions.pendingIDs)
        // Only a complete, well-formed UUID catalog is authoritative for disk
        // cleanup. Presentation also supports synthetic rows with non-UUID IDs.
        if let host, list.allSatisfy({ $0["id"].string.flatMap(UUID.init(uuidString:)) != nil }) {
            let retained = Set(ids.compactMap(UUID.init(uuidString:)))
            if retained != imageCatalog {
                imageCatalog = retained
                imageReads = imageReads.filter { retained.contains($0.value) }
                imageRatios = imageRatios.filter { retained.contains($0.key.conversation) }
                recentUploadedPhotos.removeAll { !retained.contains($0.conversation) }
                imageCache.retain(retained, on: .init(host))
            }
        }
        for id in buffers.keys where !ids.contains(id) { restoreBuffer(for: id) }
        recentConversations.retain(ids)
        deferredHistoryRefreshes = deferredHistoryRefreshes.filter { recentConversations.contains($0) }
        syncStates = syncStates.filter { needsTranscript($0.key) }
        transcriptViewStates = transcriptViewStates.filter { recentConversations.contains($0.key) }
        thinking.retain { recentConversations.contains($0) }
        optimisticMessages = optimisticMessages.filter { ids.contains($0.key) }
        if let id = selected, !ids.contains(id) { selected = nil; snapshot = .null }
        return true
    }
    /// Equivalent readers share one store-owned request. A notice received after
    /// a read started may require a later read, but never invalidates the usable
    /// baseline merely by queueing that follow-up.
    @discardableResult private func refreshConversation(_ id: String, newerThan minimumTicket: Int? = nil) async throws -> Bool {
        let context = conversationReadContext
        while let read = conversationReads[id], read.context == context,
              read.ticket == readTickets[id] {
            let applied = try await read.value()
            guard let minimumTicket, read.ticket <= minimumTicket else { return applied }
            guard applied, context == conversationReadContext, !Task.isCancelled else { return false }
            // Recheck after awaiting: another waiter may already have started
            // the fresh incremental read that this caller needs too.
            if conversationReads[id]?.ticket == read.ticket { conversationReads.removeValue(forKey: id) }
        }
        guard context == conversationReadContext, !Task.isCancelled else { return false }
        let ticket = readTickets[id, default: 0] + 1
        readTickets[id] = ticket
        let read = ConversationRead(context: context, ticket: ticket)
        conversationReads[id] = read
        read.task = Task {
            do { read.finish(.success(try await readConversation(id, context: context, ticket: ticket))) }
            catch { read.finish(.failure(error)) }
            if conversationReads[id] === read { conversationReads.removeValue(forKey: id) }
        }
        return try await read.value()
    }
    private func readConversation(_ id: String, context: ConversationReadContext, ticket: Int) async throws -> Bool {
        guard hostIsActive, context == conversationReadContext, !Task.isCancelled, ticket == readTickets[id] else { return false }
        let generation = context.host, connection = context.connection, readGeneration = context.snapshot
        loadingConversations.insert(id)
        defer {
            if generation == hostGeneration, ticket == readTickets[id] {
                loadingConversations.remove(id)
            }
        }
        let path = "/v1/conversations/\(id)/sync"
        let value: RemoteJSON
        do {
            value = try await client.request("GET", syncStates[id]?.refreshPath(path) ?? path)
        } catch {
            guard generation == hostGeneration, connection == connectionGeneration, !Task.isCancelled,
                  readGeneration == snapshotGeneration, ticket == readTickets[id] else { return false }
            throw error
        }
        guard generation == hostGeneration, connection == connectionGeneration, !Task.isCancelled,
              readGeneration == snapshotGeneration, ticket == readTickets[id] else { return false }
        guard needsTranscript(id) else { return true }
        let state = try syncStates[id].map { try $0.refreshed(value) } ?? RemoteTranscriptSync.initial(value)
        syncStates[id] = state
        conversationConnections[id] = connection
        uncertainSends.remove(id)
        cancelledAwaitingRead.removeValue(forKey: id)
        deferredHistoryRefreshes.remove(id)
        acceptedOperations.removeValue(forKey: id)
        if sending[id] == nil {
            if cancellingOperations[id] != state.snapshot["operation"]["id"].string
                || !RemoteMessageSubmission.isActive(state.snapshot) {
                cancellingOperations.removeValue(forKey: id)
            }
        }
        recentConversations.update(state.snapshot)
        updateThinking(state.snapshot)
        optimisticMessages[id]?.reconcile(state)
        // Transcript notices can arrive without a catalog revision. Keep the
        // row authoritative when returning to the session list.
        if let index = conversations.firstIndex(where: { $0.id == id }),
           case .object(var summary) = conversations[index] {
            summary["operation"] = state.snapshot["operation"]
            conversations[index] = .object(summary)
        }
        if selected == id {
            snapshot = state.snapshot
            recordLiveTranscript(state)
        }
        return true
    }
    func loadEarlier() async {
        guard connected, let id = selected, loadingEarlier[id] == nil,
              let state = syncStates[id], let path = state.earlierPath("/v1/conversations/\(id)/sync") else { return }
        let token = UUID()
        loadingEarlier[id] = token
        defer { if loadingEarlier[id] == token { loadingEarlier.removeValue(forKey: id) } }
        let generation = hostGeneration, readGeneration = snapshotGeneration, connection = connectionGeneration
        let first = state.snapshot["messages"].array.first?["id"].string
        do {
            let value = try await client.request("GET", path)
            guard generation == hostGeneration, connection == connectionGeneration, !Task.isCancelled,
                  readGeneration == snapshotGeneration,
                  selected == id, let current = syncStates[id],
                  current.snapshot["messages"].array.first?["id"].string == first else { return }
            let older = try current.prepending(value)
            if immediateSend?.conversationID == id {
                immediateSend?.pagedMessageIDs.formUnion(value["snapshot"]["messages"].array.map(\.id))
            }
            syncStates[id] = older
            optimisticMessages[id]?.reconcile(older.snapshot)
            snapshot = older.snapshot
        } catch {
            guard generation == hostGeneration, connection == connectionGeneration,
                  readGeneration == snapshotGeneration, !Task.isCancelled, selected == id else { return }
            await reportReadFailure(error, connection: connection)
        }
    }
    func observe() async {
        guard hostIsActive, !Task.isCancelled else { return }
        let predecessor = observationTask
        predecessor?.cancel()
        observationGeneration += 1
        let generation = observationGeneration
        let task = Task {
            // Task cancellation alone does not await AsyncStream.onTermination.
            // Chain owners, including replacements during subscription/read, and
            // explicitly release the transport consumer before the next can open.
            await predecessor?.value
            guard isObserving(generation) else { return }
            await runObservation(generation)
            await client.stopChanges()
        }
        observationTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        // A cancelled old scene task must not disconnect a newer observer.
        if generation == observationGeneration { await suspend() }
    }
    private func isObserving(_ generation: Int) -> Bool {
        generation == observationGeneration && !Task.isCancelled
    }
    private func runObservation(_ generation: Int) async {
        while isObserving(generation) {
            if host != nil, !isConnecting {
                if connectionNeedsReset, !hasPendingCommands {
                    await disconnectConnection()
                    connectionNeedsReset = false
                }
                let connection = connectionGeneration
                let transportConnected = await client.isConnected
                guard isObserving(generation) else { return }
                guard connection == connectionGeneration else { continue }
                if !transportConnected {
                    if connected { showConnectionError(RemoteFailure("Host connection lost.")) }
                    connected = false
                }
                if !connected { await connect(resetBackoff: false) }
                guard isObserving(generation) else { return }
                if connected {
                    let observedHost = hostGeneration, connection = connectionGeneration
                    do {
                        lastChangeNotification = nil
                        if let stream = try await client.changes() {
                            for try await notice in stream {
                                guard isObserving(generation) else { return }
                                guard observedHost == hostGeneration, connection == connectionGeneration else { break }
                                try await consume(notice, generation: generation)
                                guard isObserving(generation) else { return }
                                guard observedHost == hostGeneration, connection == connectionGeneration else { break }
                                lastChangeNotification = notice
                                finishHostCatchUp()
                                reconnectDelay = 1.5
                            }
                            guard isObserving(generation) else { return }
                            throw RemoteFailure("Change notification stream ended.")
                        } else {
                            // Only an explicit unsupported capability/endpoint permits polling.
                            guard isObserving(generation), connection == connectionGeneration else { continue }
                            reconnectDelay = 1.5
                            while isObserving(generation), connected,
                                  observedHost == hostGeneration, connection == connectionGeneration {
                                if needsHostCatchUp {
                                    let refreshed = try await refresh()
                                    guard isObserving(generation), connected,
                                          observedHost == hostGeneration, connection == connectionGeneration else { break }
                                    if refreshed { finishHostCatchUp() }
                                } else {
                                    await poll(reconnect: false)
                                }
                                guard isObserving(generation), connected,
                                      observedHost == hostGeneration, connection == connectionGeneration else { break }
                                try await sleep(active || awaitingSendSnapshot ? 0.5 : 1.5)
                            }
                        }
                    } catch {
                        guard isObserving(generation), !(error is CancellationError) else { return }
                        guard observedHost == hostGeneration, connection == connectionGeneration else { continue }
                        showConnectionError(error)
                        reconnectDelay = min(reconnectDelay * 2, 30)
                        connected = false; connectionNeedsReset = true
                        // Let an acknowledged/dispatched command finish before resetting reads.
                        if !hasPendingCommands {
                            await disconnectConnection()
                            connectionNeedsReset = false
                        }
                    }
                }
            }
            guard isObserving(generation) else { return }
            do { try await sleep(reconnectDelay) } catch { return }
        }
    }
    private func finishHostCatchUp() {
        guard needsHostCatchUp else { return }
        needsHostCatchUp = false
        cachedHostNotice = nil
        scheduleBuffers()
    }
    private func consume(_ notice: RemoteChangeNotification, generation: Int) async throws {
        guard !notice.epoch.isEmpty, !notice.catalog.isEmpty,
              notice.conversations.allSatisfy({ !$0.key.isEmpty && !$0.value.isEmpty }) else {
            throw RemoteFailure("Invalid change notification.")
        }
        let previous = lastChangeNotification ?? cachedHostNotice
        // Only a read started after this notice can establish its revision. A
        // pre-existing baseline is still published before incremental catch-up.
        let minimumReadTickets = readTickets
        let host = hostGeneration, connection = connectionGeneration
        let catchUp = previous == nil || previous?.epoch != notice.epoch
        // Do not acknowledge a revision whose read was invalidated by a send,
        // deletion or newer activation read. Catch up even if no further notice
        // arrives. Rejections/malformed pages throw into bounded reconnect backoff.
        while isObserving(generation), host == hostGeneration, connection == connectionGeneration {
            let readGeneration = snapshotGeneration
            if catchUp || previous?.catalog != notice.catalog {
                guard try await refreshCatalog(invalidateToolAvailability: true) else { continue }
            }
            guard isObserving(generation), host == hostGeneration, connection == connectionGeneration else { return }
            var residents = Set(readTickets.keys.filter { recentConversations.contains($0) })
            if let selected { residents.insert(selected) }
            let ordered = residents.sorted { lhs, rhs in
                if lhs == selected { return rhs != selected }
                if rhs == selected { return false }
                return lhs < rhs
            }
            var applied = true
            deferredHistoryRefreshes = deferredHistoryRefreshes.intersection(residents)
            for id in ordered where catchUp || deferredHistoryRefreshes.contains(id)
                || notice.conversations[id] != previous?.conversations[id] || (id == selected && syncStates[id] == nil) {
                guard isObserving(generation), host == hostGeneration, connection == connectionGeneration else { return }
                // Don't race a pending DELETE with a history read that could
                // reject and disconnect its still-unacknowledged command.
                guard recentConversations.contains(id) else { continue }
                if deletions.pendingIDs.contains(id) {
                    deferredHistoryRefreshes.insert(id)
                    continue // no spinning/reads while DELETE is pending
                }
                if try await refreshConversation(id, newerThan: minimumReadTickets[id]) {
                    deferredHistoryRefreshes.remove(id)
                } else { applied = false }
            }
            if applied, readGeneration == snapshotGeneration { return }
        }
    }
    // Legacy foreground recovery reads authoritative state, never commands.
    // A reconnect must re-probe changes(), rather than pinning fallback forever.
    func poll(reconnect: Bool = true) async {
        guard hostIsActive, host != nil, !isConnecting, !Task.isCancelled, !sceneIsBackground else { return }
        let generation = connectionGeneration
        let transportConnected = await client.isConnected
        guard generation == connectionGeneration, !Task.isCancelled else { return }
        if !transportConnected {
            if connected { showConnectionError(RemoteFailure("Host connection lost.")) }
            connected = false
        }
        if !connected {
            if reconnect { await connect() }
            return
        }
        do {
            if let id = selected, active || awaitingSendSnapshot { try await refreshConversation(id) }
            else { try await refresh() }
        } catch {
            await reportReadFailure(error, connection: generation)
        }
    }
    @discardableResult func open(_ id: String) -> Task<Void, Never> {
        guard hostIsActive else { return Task {} }
        selected = id
        if needsHostCatchUp, !connected { return Task {} } // The resumed observer fills a cold selection.
        let generation = hostGeneration, connection = connectionGeneration
        // Store-owned reads can finish and warm the cache after navigation.
        // Cancelling a dispatched read only detaches its caller; the socket drains it.
        return Task {
            guard generation == hostGeneration, connection == connectionGeneration else { return }
            do {
                try await refreshConversation(id)
            } catch {
                if generation == hostGeneration, connection == connectionGeneration, selected == id {
                    await reportReadFailure(error, connection: connection)
                }
            }
        }
    }
    func refreshSettings(editing: Bool = false) {
        guard hasLoadedLibrary else { return }
        settings.refresh(library, editing: editing)
    }
    func showSettings() {
        refreshSettings()
        settings.isPresented = true
    }
    @discardableResult func setDefaultModel(_ modelID: String) -> Task<Void, Never>? {
        guard canEditSharedSettings, modelID != defaultModelID else { return nil }
        let generation = hostGeneration, connection = connectionGeneration
        let selection: RemoteJSON = modelID.isEmpty ? .null : .string(modelID)
        mutations.insert(.library)
        error = nil
        pendingDefaultModelID = modelID
        return Task {
            var failure: Error?
            do {
                let value = try await client.request("PATCH", "/v1/library", body: .object(["defaultModel": selection]))
                if generation == hostGeneration, case .object = value, value["defaultModel"] == selection {
                    // A read started before the receipt must not undo the confirmed choice.
                    catalogReadTicket += 1
                    if library != value { toolAvailabilityRevision += 1 }
                    library = value
                }
            } catch { failure = error }
            mutations.remove(.library)
            guard generation == hostGeneration else { return }
            pendingDefaultModelID = nil
            if let failure { await recordDisconnectedFailure(failure, connection: connection) }
        }
    }

    @discardableResult func finishSettings() -> Task<Void, Never>? {
        guard settings.isPresented else { return nil }
        guard hasLoadedLibrary, settings.hasUnsavedChanges else { settings.dismiss(); return nil }
        guard canEditSharedSettings, settingsSaveTask == nil else { return nil }
        let prompt = settings.prompt, generation = hostGeneration, connection = connectionGeneration
        let body: RemoteJSON = .object(["settings": .object(["systemPrompt": .string(prompt)])])
        mutations.insert(.library); error = nil; settings.error = nil
        settings.dismiss()
        let task = Task {
            do {
                let value = try await client.request("PATCH", "/v1/library", body: body)
                mutations.remove(.library); settingsSaveTask = nil
                guard generation == hostGeneration else { return }
                settings.accept(prompt)
                library = value
            } catch {
                mutations.remove(.library); settingsSaveTask = nil
                guard generation == hostGeneration else { return }
                settings.fail(error)
                await recordDisconnectedFailure(error, connection: connection)
                return
            }
            // Readback is independent of the acknowledged write's admission lock.
            do { try await refresh() }
            catch { if generation == hostGeneration { await reportReadFailure(error, connection: connection) } }
        }
        settingsSaveTask = task
        return task
    }
    func mutate(_ method: String, _ path: String, _ body: RemoteJSON, onSuccess: ((RemoteJSON) -> Void)? = nil) async {
        let scope = scope(for: path), generation = hostGeneration, connection = connectionGeneration
        guard canModifyHost, !mutations.contains(scope) else { return }
        if scope == .library, !canEditSharedSettings { return }
        if case .conversation(let id) = scope {
            // A queued-input save must not prevent explicit Stop or approval.
            let controlsActiveRun = method == "POST" && (path.hasSuffix("/cancel") || path.hasSuffix("/approvals"))
            if sending[id] != nil || (!controlsActiveRun && isUpdatingConversation(id)) { return }
        }
        mutations.insert(scope); error = nil
        do {
            let value = try await client.request(method, path, body: body)
            mutations.remove(scope)
            guard generation == hostGeneration else { return }
            onSuccess?(value)
            scheduleBuffers()
        } catch {
            mutations.remove(scope)
            guard generation == hostGeneration else { return }
            self.error = error.localizedDescription
            await recordDisconnectedFailure(error, connection: connection)
            scheduleBuffers()
            return
        }
        do { try await refresh() }
        catch { if generation == hostGeneration { await reportReadFailure(error, connection: connection) } }
    }
    func deleteConversation(_ id: String) async {
        guard let conversation = conversations.first(where: { $0.id == id }), canDeleteConversation(conversation) else { return }
        restoreBuffer(for: id)
        mutations.insert(.conversation(id)); error = nil
        let generation = hostGeneration, connection = connectionGeneration
        snapshotGeneration += 1
        deletions.begin(conversation)
        withAnimation { conversations = deletions.project(conversations) }
        if selected == id { selected = nil }
        do {
            _ = try await client.request("DELETE", "/v1/conversations/\(id)")
            mutations.remove(.conversation(id))
            guard generation == hostGeneration else { return }
            snapshotGeneration += 1
            deletions.accept(id)
            if let host, let cid = UUID(uuidString: id) {
                imageReads = imageReads.filter { $0.value != cid }
                imageRatios = imageRatios.filter { $0.key.conversation != cid }
                recentUploadedPhotos.removeAll { $0.conversation == cid }
                imageCatalog?.remove(cid)
                imageCache.purge(.init(host), conversation: cid)
            }
            recentConversations.remove(id)
            thinking.remove(id)
            transcriptViewStates.removeValue(forKey: id)
            deferredHistoryRefreshes.remove(id)
            syncStates.removeValue(forKey: id)
            conversationConnections.removeValue(forKey: id)
            readTickets[id, default: 0] += 1
            optimisticMessages.removeValue(forKey: id)
            acceptedOperations.removeValue(forKey: id)
            cancellingOperations.removeValue(forKey: id)
            uncertainSends.remove(id)
            cancelledAwaitingRead.removeValue(forKey: id)
            drafts.removeValue(forKey: id)
            attachmentDrafts.removeValue(forKey: id)
        } catch {
            mutations.remove(.conversation(id))
            guard generation == hostGeneration else { return }
            snapshotGeneration += 1
            if let restored = deletions.fail(id), !conversations.contains(where: { $0.id == id }) {
                withAnimation { conversations.append(restored) }
            }
            self.error = error.localizedDescription
            await recordDisconnectedFailure(error, connection: connection)
            return
        }
        // Acceptance is final. A later refresh error must not resurrect the row.
        do { try await refresh() }
        catch { if generation == hostGeneration { await reportReadFailure(error, connection: connection) } }
    }
    private func messageTarget(_ id: String) -> MessageTarget {
        if sending[id] != nil { return .unresolved } // Wait for the receipt.
        if let operation = acceptedOperations[id] { return .operation(operation) }
        let value = syncStates[id]?.snapshot ?? conversations.first(where: { $0.id == id }) ?? .null
        guard value["id"].string == id else { return .unresolved }
        if RemoteMessageSubmission.isActive(value) {
            return value["operation"]["id"].string.map(MessageTarget.operation) ?? .unresolved
        }
        return .newTurn
    }
    /// Capture text/target and acquire background time in the button action, not
    /// in a later SwiftUI task that may start only after the scene backgrounds.
    @discardableResult func beginSend() -> Task<Void, Never>? {
        guard !sceneIsBackground, canSend, let id = selected else { return nil }
        let text = drafts[id] ?? "", attachments = draftAttachments
        let target = messageTarget(id)
        // A catalog entry can guide validation, but is not a resident transcript.
        // Capture appearance once; later validation must not recolor or reroute input.
        let placement: RemoteOptimisticMessages.Placement = buffers[id] == nil && target == .newTurn && snapshot.id == id
            && !RemoteMessageSubmission.isActive(snapshot) ? .transcript : .queue
        let message = PendingMessage(conversationID: id, text: text, placement: placement, attachments: attachments)
        beginSendIntent(message.id)
        drafts[id] = ""
        attachmentDrafts.removeValue(forKey: id)
        if canModifyHost, conversationConnections[id] == connectionGeneration, syncStates[id] != nil, buffers[id] == nil,
           sending[id] == nil, target != .unresolved {
            if target == .newTurn, let baseline = syncStates[id] {
                immediateSend = ImmediateSend(conversationID: id, rowID: message.rowID, text: text, baseline: baseline)
            }
            return reserveSend(message, target: target)
        }
        buffers[id, default: SendBuffer(target: target)].messages.append(message)
        scheduleBuffer(for: id)
        return nil
    }
    private func reserveSend(_ message: PendingMessage, target: MessageTarget) -> Task<Void, Never> {
        // Reserve synchronously so another tap cannot overtake this one.
        sending[message.conversationID] = .reserved(message)
        let task = Task { await performSend(message, target: target) }
        sendTasks[message.id] = task
        return task
    }
    func send() async { await beginSend()?.value }
    private func performSend(_ message: PendingMessage, target: MessageTarget) async {
        let id = message.conversationID, text = message.text, intent = message.id
        let generation = hostGeneration, connection = connectionGeneration
        var attachments = message.attachments
        defer {
            if attachmentSends[id] == intent { attachmentSends.removeValue(forKey: id) }
            finishSendIntent(intent)
        }
        func canDispatch() -> Bool {
            !Task.isCancelled && hostIsActive && connected && sending[id]?.id == intent
                && (!sceneIsBackground || backgroundEnd != nil) && !isUpdatingConversation(id) && !isCancelling(id)
                && generation == hostGeneration && connection == connectionGeneration
        }
        func restoreUnsent() {
            guard generation == hostGeneration else { return }
            if immediateSend?.rowID == message.rowID { immediateSend = nil }
            if sending[id]?.id == intent { sending.removeValue(forKey: id) }
            restoreBuffer(for: id)
            restoreDraft(text, attachments: attachments, for: id)
        }
        guard canDispatch() else { restoreUnsent(); return }
        let path: String
        var body: [String: RemoteJSON] = ["text": .string(text)]
        switch target {
        case .newTurn: path = "/v1/conversations/\(id)/turns"
        case .operation(let operation):
            path = "/v1/conversations/\(id)/steer"; body["operationID"] = .string(operation)
        default: restoreUnsent(); return
        }
        if !attachments.isEmpty {
            attachmentSends[id] = intent
            var images: [RemoteJSON] = [], files: [RemoteJSON] = []
            do {
                for index in attachments.indices {
                    guard canDispatch() else { restoreUnsent(); return }
                    let item = attachments[index], photo = item.kind == .photo
                    let reference: RemoteJSON
                    if let uploaded = item.uploaded { reference = uploaded }
                    else {
                        if let file = item.file {
                            reference = try await client.uploadFile(id, name: item.name, file: file)
                        } else {
                            reference = try await client.request("POST", "/v1/conversations/\(id)/images", body: .object([
                                "name": .string(item.name), "base64": .string(item.data.base64EncodedString())]))
                        }
                        guard UUID(uuidString: reference.id) != nil else {
                            throw RemoteFailure("The host returned an invalid attachment reference.", kind: .notDispatched)
                        }
                        attachments[index].uploaded = reference
                    }
                    if photo { images.append(reference) } else { files.append(.string(reference.id)) }
                }
                guard canDispatch() else { restoreUnsent(); return }
                // Uploading can outlast an operation. Never convert a steer into a new turn.
                let refreshed = try await refreshConversation(id, newerThan: readTickets[id, default: 0])
                guard canDispatch() else { restoreUnsent(); return }
                guard refreshed, messageTargetAfterUpload(id) == target else {
                    throw RemoteFailure("The conversation changed while preparing attachments.", kind: .notDispatched)
                }
                body["images"] = .array(images)
                body["files"] = .array(files)
            } catch {
                restoreUnsent()
                guard generation == hostGeneration, !Task.isCancelled else { return }
                if selected == id { self.error = "\(error.localizedDescription) Your message is back in the draft." }
                if !sceneIsBackground { await recordDisconnectedFailure(error, connection: connection) }
                return
            }
        }
        // A change notice can expose the canonical row before the send ACK.
        // Publish the scoped bytes first, without waiting on disk in the send path.
        seedUploadedPhotos(attachments, in: id)
        sending[id] = .dispatched(intent); error = nil; snapshotGeneration += 1
        let localID = optimisticMessages[id, default: RemoteOptimisticMessages()].begin(
            text: text, snapshot: syncStates[id]?.snapshot ?? .null, placement: message.placement, id: message.rowID,
            attachmentLabels: attachments.filter { $0.kind == .file }.map(\.name), images: body["images"]?.array ?? [])
        do {
            let response = try await client.request("POST", path, body: .object(body))
            guard generation == hostGeneration else { return }
            let needsSnapshot = optimisticMessages[id]?.accept(localID, response: response) ?? false
            if var send = immediateSend, send.rowID == localID, case .submitting(let read) = send.phase {
                send.phase = .accepted(response)
                immediateSend = read.flatMap { matchedImmediateSend(send, receipt: response, in: $0) } ?? send
            }
            if let operation = response["operationID"].string, !operation.isEmpty,
               target == .newTurn || target == .operation(operation) {
                if needsSnapshot { acceptedOperations[id] = operation }
                else { acceptedOperations.removeValue(forKey: id) }
                buffers[id]?.target = .operation(operation)
            } else {
                restoreBuffer(for: id)
            }
            sending.removeValue(forKey: id)
            if attachmentSends[id] == intent { attachmentSends.removeValue(forKey: id) }
            snapshotGeneration += 1
            scheduleBuffer(for: id)
            finishSendIntent(intent) // ACK, not history download, ends the assertion.
        } catch {
            guard generation == hostGeneration else { return }
            if immediateSend?.rowID == localID { immediateSend = nil }
            sending.removeValue(forKey: id)
            snapshotGeneration += 1
            optimisticMessages[id]?.remove(localID)
            // The dependent input is definitely unsent. Restore drafts in
            // order, but never replay the command that crossed dispatch.
            restoreBuffer(for: id)
            // An uncertain command may already have consumed the uploaded resources.
            let kind = (error as? RemoteFailure)?.kind ?? .uncertain
            if kind == .uncertain {
                for index in attachments.indices { attachments[index].uploaded = nil }
            }
            restoreDraft(text, attachments: attachments, for: id)
            switch kind {
            case .notDispatched, .rejected:
                self.error = "\(error.localizedDescription) Your message is back in the draft."
            case .uncertain:
                uncertainSends.insert(id)
                deferredHistoryRefreshes.insert(id)
                self.error = "Message delivery could not be confirmed. \(error.localizedDescription) Check the refreshed conversation before sending again."
            }
            finishSendIntent(intent)
            guard !sceneIsBackground else { return }
            await recordDisconnectedFailure(error, connection: connection)
            guard kind == .uncertain, generation == hostGeneration, connection == connectionGeneration,
                  connected, !Task.isCancelled else { return }
            // One read-only recovery attempt, even if the host emits no revision
            // after a lost reply. A failed read stays dirty for the next notice or
            // foreground catch-up; it must not replace the delivery warning.
            do { try await refreshConversation(id) }
            catch { await recordDisconnectedFailure(error, connection: connection) }
            return
        }
        guard !sceneIsBackground, !Task.isCancelled else { return }
        do { try await refreshConversation(id) }
        catch { if generation == hostGeneration { await reportReadFailure(error, connection: connection) } }
    }
    private func messageTargetAfterUpload(_ id: String) -> MessageTarget {
        guard let value = syncStates[id]?.snapshot else { return .unresolved }
        if RemoteMessageSubmission.isActive(value) {
            return value["operation"]["id"].string.map(MessageTarget.operation) ?? .unresolved
        }
        return .newTurn
    }
    private func restoreDraft(_ text: String, attachments: [DraftAttachment] = [], for id: String) {
        if !text.isEmpty {
            let newer = drafts[id] ?? ""
            drafts[id] = newer.isEmpty ? text : text + "\n\n" + newer
        }
        if !attachments.isEmpty { attachmentDrafts[id] = attachments + (attachmentDrafts[id] ?? []) }
    }
    // Include the synchronous button action / task handoff as well as all
    // buffered follow-ups. Neither is part of the reconciliation baseline.
    private func predispatchMessages(for id: String) -> [PendingMessage] {
        var messages: [PendingMessage] = []
        if case .reserved(let message) = sending[id] { messages.append(message) }
        if let buffer = buffers[id] { messages += buffer.messages }
        return messages
    }

    func queuedMessages(for conversationID: String) -> [RemoteJSON] {
        guard selected == conversationID else { return [] }
        let value = displaySnapshot
        var rows = value.id == conversationID ? value["pendingInput"].array : []
        rows += predispatchMessages(for: conversationID).filter { $0.placement == .queue }.map(\.transcriptMessage)
        guard !rows.isEmpty else { return [] }
        var seen = Set(value.id == conversationID ? value["messages"].array.map(\.id) : [])
        return rows.filter { !$0.id.isEmpty && seen.insert($0.id).inserted }
    }

    private var queuedInputUnsupportedConnection: Int?
    // Other rows remain actionable while a cancellation awaits readback.
    private var cancelledAwaitingRead: [String: Set<UUID>] = [:]

    private func queuedInputTarget(rowID: String, conversationID id: String) -> (operationID: String, messageID: String, scope: MutationScope)? {
        guard selected == id, snapshot.id == id, host != nil, canModifyHost, !sceneIsBackground,
              conversationConnections[id] == connectionGeneration,
              queuedInputUnsupportedConnection != connectionGeneration,
              !mutations.contains(.conversation(id)), !isCancelling(id), sending[id] == nil,
              acceptedOperations[id] == nil, !uncertainSends.contains(id),
              snapshot["storageError"] == .null,
              let operationID = snapshot["operation"]["id"].string, UUID(uuidString: operationID) != nil,
              let messageID = (optimisticMessages[id] ?? RemoteOptimisticMessages())
                .pendingMessageID(for: rowID, in: snapshot),
              let message = UUID(uuidString: messageID),
              cancelledAwaitingRead[id]?.contains(message) != true else { return nil }
        let scope = MutationScope.inputCancellation(conversation: id, message: message)
        guard !mutations.contains(scope) else { return nil }
        return (operationID, messageID, scope)
    }

    func canCancelQueuedMessage(rowID: String, conversationID: String) -> Bool {
        guard selected == conversationID else { return false }
        if buffers[conversationID]?.messages.contains(where: { $0.rowID == rowID }) == true { return true }
        return queuedInputTarget(rowID: rowID, conversationID: conversationID) != nil
    }

    func cancelQueuedMessage(rowID: String, conversationID: String) async {
        guard !Task.isCancelled, selected == conversationID else { return }
        if buffers[conversationID]?.messages.contains(where: { $0.rowID == rowID }) == true {
            cancelPendingMessage(rowID: rowID)
            return
        }
        guard let target = queuedInputTarget(rowID: rowID, conversationID: conversationID) else { return }
        let scope = target.scope
        let generation = hostGeneration, connection = connectionGeneration
        mutations.insert(scope)
        var failure: (any Error)?
        do {
            let response = try await client.request("POST", "/v1/conversations/\(conversationID)/cancel-input", body: .object([
                "operationID": .string(target.operationID), "messageID": .string(target.messageID)
            ]))
            guard response["messageID"].string == target.messageID else {
                throw RemoteFailure("The host did not confirm the requested message ID.")
            }
        } catch {
            failure = error
        }
        mutations.remove(scope)
        guard generation == hostGeneration, connection == connectionGeneration else { return }
        // Neither a reply nor a failure edits the queue locally. Discard reads
        // spanning this command; require a fresh read before targeting it again.
        if case .inputCancellation(_, let message) = scope {
            cancelledAwaitingRead[conversationID, default: []].insert(message)
        }
        snapshotGeneration += 1
        deferredHistoryRefreshes.insert(conversationID)
        if let failure {
            let remote = failure as? RemoteFailure
            // Older paired hosts deny this route at the allowlist, before lookup.
            if let status = remote?.statusCode, [403, 405, 501].contains(status) {
                queuedInputUnsupportedConnection = connection
            }
            let stale = remote?.statusCode == 409 && remote?.kind == .rejected
            if !stale, !Task.isCancelled, !(failure is CancellationError), selected == conversationID {
                self.error = (remote?.kind ?? .uncertain) == .uncertain
                    ? "Could not confirm the queued message was canceled. \(failure.localizedDescription)"
                    : failure.localizedDescription
            }
        }
        scheduleBuffer(for: conversationID)
        // A canceled waiter may have detached from a dispatched POST. Recovery
        // still reads on the same peer, and never replays the command.
        await Task {
            if let failure { await recordDisconnectedFailure(failure, connection: connection) }
            guard generation == hostGeneration, connection == connectionGeneration,
                  connected, !sceneIsBackground, recentConversations.contains(conversationID) else { return }
            do { try await refreshConversation(conversationID) }
            catch { await recordDisconnectedFailure(error, connection: connection) }
        }.value
    }

    // Menus can outlive their row or its acceptance. Never cancel a replacement.
    func cancelPendingMessage(rowID: String) {
        guard let id = selected,
              let index = buffers[id]?.messages.firstIndex(where: { $0.rowID == rowID }),
              let message = buffers[id]?.messages.remove(at: index) else { return }
        if index == 0 {
            buffers[id]?.validation?.cancel()
            buffers[id]?.validation = nil
            if buffers[id]?.messages.isEmpty == true { buffers.removeValue(forKey: id) }
            scheduleBuffer(for: id)
        }
        restoreDraft(message.text, attachments: message.attachments, for: id)
        finishSendIntent(message.id)
    }
    private func restoreBuffer(for id: String) {
        guard let buffer = buffers.removeValue(forKey: id) else { return }
        buffer.validation?.cancel()
        for message in buffer.messages.reversed() {
            restoreDraft(message.text, attachments: message.attachments, for: id)
            finishSendIntent(message.id)
        }
    }
    private func restoreAllBuffers() {
        for id in buffers.keys { restoreBuffer(for: id) }
    }
    private func scheduleBuffers() {
        for id in buffers.keys { scheduleBuffer(for: id) }
    }
    private func scheduleBuffer(for id: String) {
        guard hostIsActive, connected, sceneIsBackground ? backgroundEnd != nil : canModifyHost,
              sending[id] == nil, !isUpdatingConversation(id),
              buffers[id]?.validation == nil, let head = buffers[id]?.messages.first else { return }
        let generation = hostGeneration, connection = connectionGeneration
        buffers[id]?.validation = Task {
            defer {
                if buffers[id]?.messages.first?.id == head.id {
                    buffers[id]?.validation = nil
                    // A replacement connection may finish while the old read drains.
                    if connection != connectionGeneration { scheduleBuffer(for: id) }
                }
            }
            do {
                // Revalidate the original conversation, independent of navigation.
                while connected, connection == connectionGeneration, !Task.isCancelled {
                    guard try await refreshConversation(id) else {
                        guard !Task.isCancelled, connection == connectionGeneration else { return }
                        if sceneIsBackground { restoreBuffer(for: id); return }
                        await Task.yield(); continue
                    }
                    guard generation == hostGeneration, connection == connectionGeneration, connected,
                          !Task.isCancelled, buffers[id]?.messages.first?.id == head.id,
                          var target = buffers[id]?.target, !isUpdatingConversation(id) else { return }
                    guard let value = syncStates[id]?.snapshot, value.id == id else {
                        restoreBuffer(for: id); return
                    }
                    if target == .unresolved, !RemoteMessageSubmission.isActive(value) { target = .newTurn }
                    let valid: Bool
                    switch target {
                    case .newTurn: valid = !RemoteMessageSubmission.isActive(value)
                    case .operation(let operation):
                        valid = value["operation"]["id"].string == operation
                            && ["running", "awaiting_approval"].contains(value["operation"]["state"].string ?? "")
                    case .unresolved: valid = false
                    }
                    guard valid, !isCancelling(id) else {
                        restoreBuffer(for: id)
                        error = "The conversation changed. Unsent messages were returned to your draft."
                        return
                    }
                    // Remove before handing off: a dispatched command is never replayed.
                    buffers[id]?.messages.removeFirst()
                    buffers[id]?.validation = nil
                    if buffers[id]?.messages.isEmpty == true { buffers.removeValue(forKey: id) }
                    _ = reserveSend(head, target: target)
                    return
                }
            } catch {
                guard generation == hostGeneration, !Task.isCancelled else { return }
                await recordDisconnectedFailure(error, connection: connection)
                guard connection == connectionGeneration, !Task.isCancelled,
                      buffers[id]?.messages.first?.id == head.id else { return }
                if connected || sceneIsBackground {
                    restoreBuffer(for: id)
                    self.error = "Could not verify the conversation. Unsent messages were returned to your draft."
                }
            }
        }
    }
    private func reportReadFailure(_ failure: Error, connection: Int) async {
        guard connection == connectionGeneration, !Task.isCancelled, !(failure is CancellationError) else { return }
        let transportConnected = await client.isConnected
        guard connection == connectionGeneration, !Task.isCancelled else { return }
        // An API rejection does not mean the WebSocket was lost.
        if !transportConnected { connected = false; showConnectionError(failure) }
        else { error = failure.localizedDescription }
    }
    func stop() async {
        guard canStop, let id = selected, let operation = currentOperationID else { return }
        restoreBuffer(for: id)
        pendingStops[id] = operation
        thinking.remove(id)
        await mutate("POST", "/v1/conversations/\(id)/cancel", .object(["operationID": .string(operation)])) { _ in
            self.cancellingOperations[id] = operation
        }
        if pendingStops[id] == operation { pendingStops.removeValue(forKey: id) }
        if let value = syncStates[id]?.snapshot { updateThinking(value) }
    }
    func approve(_ target: ApprovalTarget, choice: ApprovalChoice) async {
        guard canApprove(target) else { return }
        await mutate("POST", "/v1/conversations/\(target.conversationID)/approvals", .object([
            "approvalID": .string(target.approvalID), "operationID": .string(target.operationID),
            "approved": .bool(choice.approved), "remember": .bool(choice.remember)
        ]))
    }
}

/// The settings draft and presentation outlive any individual sheet instance.
struct RemoteSettingsDraft {
    var prompt = ""
    var error: String?
    var isPresented = false
    private var savedPrompt: String?
    private var isDismissing = false
    private var reopenAfterDismissal = false
    var hasUnsavedChanges: Bool { savedPrompt.map { prompt != $0 } ?? false }
    var actionTitle: String { hasUnsavedChanges ? "Apply" : "Done" }

    mutating func refresh(_ library: RemoteJSON, editing: Bool = false) {
        // Reads must not replace a dirty draft, including an unfocused failed save.
        guard savedPrompt == nil || (!hasUnsavedChanges && !editing) else { return }
        prompt = library["settings"]["systemPrompt"].string ?? ""
        savedPrompt = prompt
    }
    mutating func accept(_ prompt: String) { savedPrompt = prompt }
    mutating func dismiss() {
        isDismissing = true
        isPresented = false
    }
    mutating func didDismiss() {
        isDismissing = false
        if reopenAfterDismissal {
            reopenAfterDismissal = false
            isPresented = true
        }
    }
    mutating func fail(_ failure: Error) {
        error = "Could not confirm settings were saved. \(failure.localizedDescription) Your edits are preserved; check the host before applying again."
        // A fast rejection can arrive during the sheet's dismissal animation.
        // Wait for the actual presentation owner to finish before reopening.
        if isDismissing { reopenAfterDismissal = true }
        else { isPresented = true }
    }
}

extension RemoteJSON { var id: String { self["id"].string ?? "" } }
