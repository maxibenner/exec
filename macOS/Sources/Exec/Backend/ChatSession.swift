#if canImport(ExecRemote)
import ExecRemote
#endif
import Foundation
import Observation
import CryptoKit

/// Window-local presentation of a Rust conversation. No inference loop, tool executor,
/// provider context, checkpoint writer or recovery logic lives in the frontend.
@MainActor @Observable final class ChatStore: Identifiable {
    let id = UUID()
    let provider: any ChatProvider
    private(set) var isTemporary: Bool
    private var api: AgentAPI { provider.api }
    var models: [ChatModel] = []
    var selectedModel = ""
    var selectedEffort: String?
    var systemPrompt = ""
    var searchModel = ""
    var effectiveSearchModel: String? { provider.effectiveSearchModel(searchModel, for: selectedModel) }
    var toolAvailabilityQuery: ToolAvailabilityQuery {
        ToolAvailabilityQuery(names: SessionTool.names, conversationID: currentSessionID,
                              model: requestModelID, searchModel: effectiveSearchModel,
                              captureFrontendID: api.desktop.frontendID)
    }
    var model: ChatModel? { models.first { $0.id == selectedModel } }
    var effectiveEffort: String? { model?.efforts.contains { $0.id == selectedEffort } == true ? selectedEffort : nil }
    var account: String? { provider.account }
    var hasUsableModel: Bool { model != nil && provider.isModelAvailable(selectedModel) && !hasUnsavedChanges && !deletedRemotely }
    var requestModelID: String { selectedModel }
    private(set) var messages: [Message] = []
    private(set) var queuedMessages: [Message] = []
    // Presentation intent from a local /turns receipt, never from queue or history snapshots.
    private(set) var latestImmediateSendID: UUID?
    private(set) var deletedRemotely = false { didSet { updateThinkingIndicator() } }
    var composerDraft = ComposerDraft()
    var draft: String {
        get { composerDraft.text }
        set { composerDraft = ComposerDraft(newValue) }
    }
    var draftImages: [ImageAttachment] = []
    var draftFiles: [FileAttachment] = []
    private var uploadedFiles: [UUID: (session: UUID, file: AgentFile)] = [:]
    @ObservationIgnored private var uploadingFile = false
    @ObservationIgnored private var lastImport: Task<Void, Never>?
    private var pendingImports = 0
    var isImportingAttachments: Bool { pendingImports > 0 }
    var hasUnsentDraft: Bool { !submissions.isEmpty || !composerDraft.parts.isEmpty || !draftImages.isEmpty || !draftFiles.isEmpty || isImportingAttachments || (!deletedRemotely && snapshot?.pendingInput.isEmpty == false) }
    var error: String?
    private(set) var currentSessionID: UUID?
    private(set) var workspace: Workspace?
    private var workspaceChosen = false
    // A nil folder is a valid selection. Only a fresh, unconfigured draft needs a picker.
    var hasWorkspaceSelection: Bool { workspaceChosen || currentSessionID != nil || workspace != nil }
    private var commitInheritedWorkspace = false
    private var restoringGeneration: UUID? { didSet { updateThinkingIndicator() } }
    var isRestoringSession: Bool { restoringGeneration != nil }
    private(set) var isSending = false
    private(set) var isCompacting = false { didSet { updateThinkingIndicator() } }
    private(set) var isStopping = false { didSet { updateThinkingIndicator() } }
    private(set) var isSaving = false
    private(set) var hasUnsavedChanges = false
    private struct Submission {
        let draft: ComposerDraft
        let text: String
        let images: [ImageAttachment]
        let files: [FileAttachment]
        let model: String
        let operationID: UUID?
        let compaction: Task<UUID?, Never>?
    }
    private var submissions: [Submission] = []
    @ObservationIgnored private var submissionWaitingForSave: CheckedContinuation<Void, Never>?
    private var submitting = false
    private var acceptedOperationID: UUID?
    // Keep sync provenance attached to its immutable value. Direct command/restore
    // snapshots carry none. Observation need not compare entire histories again.
    private enum SnapshotSource {
        case direct(AgentSnapshot), sync(AgentTranscriptState)
        var value: AgentSnapshot {
            switch self { case .direct(let value): value; case .sync(let state): state.snapshot }
        }
        var state: AgentTranscriptState? { if case .sync(let state) = self { state } else { nil } }
    }
    private var received: SnapshotSource? { didSet { updateThinkingIndicator() } }
    private var snapshot: AgentSnapshot? { received?.value }
    @ObservationIgnored private var projectedVersion: AgentTranscriptState.Version?
    private var operationActive: Bool { snapshot?.operation?.active == true }
    private var backendBusy: Bool { isRestoringSession || submitting || compactionTask != nil || operationActive || isStopping || clearTask != nil }
    var busy: Bool { !deletedRemotely && (backendBusy || commandTask != nil) }
    var isWaiting: Bool { !deletedRemotely && !isStopping && snapshot?.operation?.state == "running" && snapshot?.activeToolName == "wait" }
    private var compactionTask: Task<UUID?, Never>?
    private var commandTask: Task<Void, Never>?
    private var pendingCommands: [(key: String, action: @MainActor () async throws -> Void)] = []
    private var providerRemovalPending = false
    private var commandsClosed = false { didSet { updateThinkingIndicator() } }
    var canRequestCommands: Bool { !commandsClosed && !providerRemovalPending && !isRestoringSession && !configurationUncertain }

    /// Coalesce repeat actions, bind them to this conversation, and never send an idle-only
    /// mutation against a running backend operation. Settings use their latest chosen value.
    func whenIdle(_ key: String, action: @escaping @MainActor () async throws -> Void) {
        guard canRequestCommands else { return }
        if let index = pendingCommands.firstIndex(where: { $0.key == key }) { pendingCommands[index].action = action }
        else { pendingCommands.append((key, action)) }
        drainCommands()
    }
    private func drainCommands() {
        if scheduleLiveSave() { return }
        guard !commandsClosed, !providerRemovalPending, !configurationUncertain, !backendBusy, !isSaving, commandTask == nil,
              currentSessionID != nil || workspaceChosen || !pendingCommands.isEmpty,
              settingsDirty || !pendingCommands.isEmpty else { return }
        commandTask = Task {
            defer { commandTask = nil; updateSleepActivity(); _ = scheduleLiveSave() }
            await saveTask?.value
            do {
                while !backendBusy && !commandsClosed && !providerRemovalPending {
                    try Task.checkCancellation()
                    if settingsDirty {
                        isSaving = true
                        do { try await persistConfiguration() }
                        catch { isSaving = false; throw error }
                        isSaving = false
                    }
                    guard !pendingCommands.isEmpty else { break }
                    let command = pendingCommands.removeFirst()
                    try await command.action()
                }
            } catch {
                pendingCommands.removeAll()
                if commandsClosed, error is CancellationError { return }
                self.error = error.localizedDescription
            }
        }
    }
    /// Discard queued actions like Stop, without deleting history or closing the presentation.
    func pauseForProviderRemoval(_ id: String) -> Bool {
        let model = snapshot?.model ?? selectedModel
        let search = snapshot?.configuration.settings.searchModel ?? searchModel
        guard provider.providerID(for: model) == id
            || (!disabledTools.contains("web_search") && provider.providerID(for: search) == id)
            || ((snapshot?.activeToolName == "generate_image" || snapshot?.approval?.call.name == "generate_image") && connectionsSupportImages(id)) else { return false }
        providerRemovalPending = true
        pendingCommands.removeAll()
        commandTask?.cancel()
        return true
    }
    private func connectionsSupportImages(_ id: String) -> Bool {
        provider.connections.contains { $0.id == id && $0.supportsImageGeneration }
    }
    func finishProviderRemoval() {
        providerRemovalPending = false
        drainCommands()
    }
    func cancelPendingCommands() {
        commandsClosed = true
        if uploadingFile { task?.cancel() }
        pendingCommands.removeAll()
        commandTask?.cancel()
    }
    var isWorking: Bool { busy }
    private(set) var showsThinkingIndicator = false
    var toolActivityLabel: String? { showsThinkingIndicator ? snapshot?.toolActivityLabel : nil }
    private var thinkingOperationID: UUID?
    private var thinkingDelayTask: Task<Void, Never>?

    /// Track each idle gap even while this session's transcript is unmounted.
    /// A different operation is a fresh gap, even without an intervening terminal snapshot.
    private func updateThinkingIndicator() {
        let executing = snapshot?.hasExecutingTool == true
        let operationID = !commandsClosed && !deletedRemotely && !isStopping && !isRestoringSession &&
            (executing || !isCompacting) && snapshot?.showsThinkingIndicator == true ? snapshot?.operation?.id : nil
        if let operationID, executing {
            thinkingDelayTask?.cancel()
            thinkingDelayTask = nil
            thinkingOperationID = operationID
            showsThinkingIndicator = true
            return
        }
        guard operationID != thinkingOperationID else { return }
        thinkingDelayTask?.cancel()
        thinkingDelayTask = nil
        showsThinkingIndicator = false
        thinkingOperationID = operationID
        guard let operationID else { return }
        thinkingDelayTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) }
            catch { return }
            guard !Task.isCancelled, let self, self.thinkingOperationID == operationID else { return }
            self.thinkingDelayTask = nil
            self.showsThinkingIndicator = true
        }
    }
    var canEditDraft: Bool { !isRestoringSession }
    var canSelectWorkspace: Bool {
        canRequestCommands && !deletedRemotely && !deletionPending && !hasUnsavedChanges &&
            (currentSessionID != nil || (!workspaceChosen && messages.isEmpty && !busy && !isSaving))
    }
    private(set) var autoApproveTools: Bool
    private(set) var permissions: ToolPermissions
    var disabledTools: Set<String> { permissions.disabled }
    var askTools: Set<String> { permissions.ask }
    var isSubagent: Bool { snapshot?.metadata.parent != nil }
    var canSelectTools: Bool {
        canRequestCommands && !isSubagent && !deletedRemotely && !deletionPending && !hasUnsavedChanges
    }
    private(set) var contextUsage: ContextUsage?
    private(set) var needsInitialWorkspaceSelection = false
    let tools = ToolApprovalState()
    var summary: SessionSummary? {
        guard var summary = snapshot.map(SessionSummary.init) else { return nil }
        if deletedRemotely {
            guard hasUnsentDraft else { return nil }
            summary.title = "Unsent draft"; summary.customTitle = nil
        }
        return summary
    }
    private static let observationLossMessage = "Lost connection to this conversation. Reopen it to reconnect; work may still be running."
    private static let deletedDraftMessage = "This conversation was deleted. Copy your unsent draft before closing it."

    /// A deleted remote conversation never resumes or resaves. Keep any local
    /// unsent draft available for copying rather than discarding another device's work.
    @discardableResult func markDeletedRemotely() -> Bool {
        guard !deletionPending, !hasUnsavedChanges,
              task == nil, compactionTask == nil, commandTask == nil, stopTask == nil, clearTask == nil, !isSaving, !isRestoringSession else { return false }
        closePresentation()
        deletedRemotely = true
        isSending = false; isCompacting = false; isStopping = false
        try? tools.apply(nil)
        messages = []
        queuedMessages = []
        conversationImages.updateReferences([])
        conversationImages.cache.removeAll()
        // Confirmed deletion replaces only presentation warnings, never a real
        // operation/configuration failure. A stale remote `cancelling` snapshot
        // is not a local cancellation task and must not pin a removed child.
        if error == Self.observationLossMessage || error == Self.deletedDraftMessage { error = nil }
        if error == nil, hasUnsentDraft { error = Self.deletedDraftMessage }
        return true
    }
    var didCheckpoint: (() async throws -> Void)?
    /// Confirm against the catalog before exposing a read failure. A superseded
    /// read is not evidence of removal, even when its response omitted this session.
    enum CatalogPresence { case present, removed, superseded }
    var confirmPresence: (() async throws -> CatalogPresence)?
    var didFinish: (() -> Void)?
    var didObserveCompletion: ((_ operationID: UUID, _ hadSnapshot: Bool) -> Void)?
    var completedTurnID: UUID? { snapshot?.completedTurnID }
    private var task: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    private var observer: Task<Void, Never>?
    private var transcriptReader: AgentTranscriptReader?
    private var observerGeneration = UUID()
    private var resynchronizingGeneration: UUID?
    private var observationLost = false
    private(set) var deletionPending = false
    private var settingsDirty = false
    private var configurationUncertain = false
    private var stopTask: Task<Void, Never>?
    private var clearTask: Task<Void, Never>?
    private var pendingIDs: [String: UUID] = [:]
    // Persisted result UUID -> verified parent row position. A live row may still
    // use its pending UUID, and paged snapshots may replace or drop whole rows.
    private var investigationRows: [UUID: Int] = [:]
    let conversationImages = ConversationImages()

    // Moving a shared TranscriptState between windows can mount the next view before
    // the outgoing view disappears. Only the current mount can release the binding.
    @ObservationIgnored private var investigationMount: UUID?
    var investigationSessionID: UUID? {
        canRequestCommands && !deletedRemotely && !deletionPending && clearTask == nil ? currentSessionID : nil
    }

    func bindInvestigations(_ controller: InvestigationController, mount: UUID, library: ChatLibrary) {
        if investigationMount != mount { controller.dismiss() }
        investigationMount = mount
        let id = investigationSessionID
        controller.bind(sessionID: id, resolveResults: { [weak self] ids in
            guard let self, let id, investigationSessionID == id, investigationMount == mount else { return [] }
            return ids.compactMap { storedID in
                guard let index = investigationRows[storedID], messages.indices.contains(index),
                      let tool = messages[index].toolResult else { return nil }
                // Use the real projected result with its persisted identity in the popup;
                // unlike the parent row, it never went through a pending state here.
                return Message(id: storedID, role: .tool, text: messages[index].text, toolResult: tool)
            }
        }) { [weak self] quote, query in
            guard let self, let id, investigationSessionID == id, investigationMount == mount else { throw CancellationError() }
            let session = try await library.newInvestigation(from: self, quote: quote, query: query)
            return .temporary(library, session)
        }
    }

    func investigationReply() throws -> InvestigationReply {
        if let failure = snapshot?.storageError ?? snapshot?.operation?.error { throw ExecError(failure) }
        // Only the response after the appended question belongs in the popup.
        guard let snapshot, snapshot.operation?.state == "completed" || snapshot.operation == nil,
              let last = snapshot.messages.last, last.role == "assistant", last.status == nil || last.status == "completed",
              snapshot.messages.dropLast().last?.role == "user" else { throw ExecError("No answer was returned.") }
        return InvestigationReply(answer: last.text, references: snapshot.referencedResults ?? .null)
    }

    func unbindInvestigations(_ controller: InvestigationController, mount: UUID) {
        guard mount == investigationMount else { return }
        investigationMount = nil
        controller.bind(sessionID: nil) { _, _ in throw CancellationError() }
    }

    /// Only this lookup uses the authenticated transport. WebKit gets a URL,
    /// never the helper request, headers, or session credentials.
    func siteURL(for site: SitePublication) async throws -> URL {
        try Task.checkCancellation()
        guard let id = currentSessionID, !commandsClosed, !deletedRemotely else { throw CancellationError() }
        if site.root == nil, let online = SitePublication.webURL(site.path) { return online }
        let response = try await api.request("POST", AgentAPI.path(id, "/site"),
                                             .object(["messageId": .string(site.messageID.uuidString.lowercased())]))
        try Task.checkCancellation()
        guard currentSessionID == id, !commandsClosed, !deletedRemotely else { throw CancellationError() }
        guard let url = response["url"].string.flatMap(SitePublication.webURL) else {
            throw ExecError("The backend returned an invalid site URL.")
        }
        return url
    }

    private var failedImageIDs: Set<UUID> = []
    private var imageTask: Task<Void, Never>?
    private let sleepPrevention: SessionSleepPrevention
    private let observationSleep: @Sendable (Duration) async throws -> Void
    private var sleepActivity: NSObjectProtocol?

    init(provider: any ChatProvider, workspace: Workspace? = nil, defaultAutoApproveTools: Bool = true, disabledTools: Set<String> = [],
         askTools: Set<String>? = nil, isTemporary: Bool = false, sleepPrevention: SessionSleepPrevention = .system,
         observationSleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.provider = provider
        self.isTemporary = isTemporary
        self.workspace = workspace
        self.autoApproveTools = defaultAutoApproveTools
        self.permissions = ToolPermissions(disabled: disabledTools, ask: askTools, autoApprove: defaultAutoApproveTools)
        self.sleepPrevention = sleepPrevention
        self.observationSleep = observationSleep
        tools.resolve = { [weak self] operation, approval, approved, remember in
            guard let self, let id = self.currentSessionID else { return }
            do {
                _ = try await self.api.request("POST", AgentAPI.path(id, "/approvals"), .object([
                    "operationID": .string(operation.uuidString.lowercased()), "approvalID": .string(approval.uuidString.lowercased()),
                    "approved": .bool(approved), "remember": .bool(remember)]))
            } catch {
                // The decision may have committed. Refresh even an unchanged approval
                // through a fresh authoritative reader; never resend the decision.
                try? await self.resynchronize(id)
                throw error
            }
        }
        tools.reportError = { [weak self] in self?.error = $0 }
    }

    func installModels(_ models: [ChatModel], cached: Bool = false) {
        // Catalog capabilities can change during an upload or a running turn. Refresh them
        // without changing the model/configuration of a busy conversation.
        self.models = models
        if !busy, selectedModel.isEmpty { selectedModel = models.first?.id ?? "" }
    }
    func requestInitialWorkspaceSelection() { needsInitialWorkspaceSelection = !hasWorkspaceSelection }
    func consumeInitialWorkspaceSelection() { needsInitialWorkspaceSelection = false }
    func setInitialWorkspace(_ workspace: Workspace?) throws {
        guard canSelectWorkspace, currentSessionID == nil else { throw ExecError("This conversation already has a workspace selection.") }
        self.workspace = workspace
        workspaceChosen = true
        needsInitialWorkspaceSelection = false
    }
    func waitUntilIdle() async { _ = await compactionTask?.value; await task?.value; await clearTask?.value }
    func waitForPendingSave() async { while let saveTask { await saveTask.value } }

    private var settings: AgentSettings {
        AgentSettings(systemPrompt: systemPrompt, autoApprove: autoApproveTools,
                      effort: selectedEffort, searchModel: effectiveSearchModel)
    }
    func setPermissions(_ value: ToolPermissions) {
        guard canSelectTools, permissions != value else { return }
        permissions = value
        settingsDirty = true
        if !scheduleLiveSave() { scheduleSave() }
    }
    func setPermission(_ capability: ToolCapability, _ permission: ToolPermission) {
        var edited = permissions
        edited[capability] = permission
        setPermissions(edited)
    }
    private var permissionOverrides: [String: AgentJSON] {
        guard let snapshot, snapshot.permissions != permissions, case .object(let patch) = permissions.patch else { return [:] }
        return patch
    }
    private var pendingWorkspace: Workspace?
    func changeWorkspace(_ value: Workspace) {
        guard canSelectWorkspace, currentSessionID != nil else { return }
        pendingWorkspace = value
        drainCommands()
    }

    // Live fields share the submission/save boundary, not the lifetime of a turn.
    // Never flush a queued model or effort change just to change folders or tools.
    private func scheduleLiveSave() -> Bool {
        guard let id = currentSessionID, canRequestCommands, !deletedRemotely, !deletionPending,
              saveTask == nil, !isSaving, !submitting, commandTask == nil, clearTask == nil, stopTask == nil,
              pendingWorkspace != nil || (operationActive && settingsDirty && !permissionOverrides.isEmpty) else { return false }
        isSaving = true
        saveTask = Task {
            defer { isSaving = false; saveTask = nil; drainCommands() }
            guard currentSessionID == id, canRequestCommands, !deletionPending else { return }
            pauseObservation()
            transcriptReader = nil
            defer { observe() }
            do {
                if let folder = pendingWorkspace {
                    pendingWorkspace = nil
                    let value = try await api.request("PUT", AgentAPI.path(id, "/workspace"),
                                                      .object(["workspace": .string(folder.root.path)]))
                    let saved = try value.decoded(AgentSnapshot.self)
                    guard saved.id == id else { throw ExecError("Workspace update returned the wrong conversation.") }
                    try apply(saved, preserveSettings: true)
                }
                if settingsDirty { try await persistPermissions(id) }
            } catch {
                // A failed request may already have committed. Recover by reading, never replay it.
                self.error = error.localizedDescription
                if !permissionOverrides.isEmpty {
                    configurationUncertain = true
                    hasUnsavedChanges = true
                }
                try? await resynchronize(id)
            }
        }
        return true
    }
    private func persistPermissions(_ id: UUID) async throws {
        let overrides = permissionOverrides
        guard !overrides.isEmpty else { return }
        let submitted = permissions
        let value = try await api.request("PATCH", AgentAPI.path(id), .object(overrides))
        let saved = try value.decoded(AgentSnapshot.self)
        guard saved.id == id else { throw ExecError("Permission update returned the wrong conversation.") }
        try apply(.direct(saved), preserveSettings: true, submitted: submitted)
    }
    private var canReconcileQueuedInput: Bool {
        canRequestCommands && !deletedRemotely && !deletionPending && !isStopping
    }
    private var cancellingInputIDs: Set<UUID> = []
    @ObservationIgnored private var inputCancellations: [Task<Void, Never>] = []
    var canCancelQueuedInput: Bool {
        let cancelling = !cancellingInputIDs.isEmpty
        return canReconcileQueuedInput && !hasUnsavedChanges && !observationLost &&
            (cancelling || (resynchronizingGeneration != observerGeneration && !isSaving && saveTask == nil)) &&
            task == nil && compactionTask == nil && commandTask == nil && clearTask == nil &&
            currentSessionID != nil && snapshot?.operation != nil && queuedMessages.contains { !cancellingInputIDs.contains($0.id) }
    }
    func cancelQueuedInput(_ messageID: UUID) {
        guard canCancelQueuedInput, let id = currentSessionID, let operationID = snapshot?.operation?.id,
              queuedMessages.contains(where: { $0.id == messageID }), cancellingInputIDs.insert(messageID).inserted else { return }
        // Independent, exact-ID writes can proceed even while an earlier snapshot is in flight.
        inputCancellations.append(Task {
            guard canReconcileQueuedInput, currentSessionID == id, snapshot?.operation?.id == operationID,
                  queuedMessages.contains(where: { $0.id == messageID }) else { return }
            do {
                let receipt = try await api.request("POST", AgentAPI.path(id, "/cancel-input"), .object([
                    "operationID": .string(operationID.uuidString.lowercased()), "messageID": .string(messageID.uuidString.lowercased())]))
                guard receipt["messageID"].string.flatMap(UUID.init(uuidString:)) == messageID else {
                    throw ExecError("The backend did not confirm the queued message ID.")
                }
            } catch {
                guard canReconcileQueuedInput, currentSessionID == id else { return }
                self.error = "Could not cancel queued message: \(error.localizedDescription)"
            }
        })
        guard saveTask == nil else { return }
        isSaving = true
        saveTask = Task {
            defer { cancellingInputIDs.removeAll(); isSaving = false; saveTask = nil; drainCommands() }
            // Serialize reads, not writes. Only authoritative snapshots remove or promote rows.
            repeat {
                while !inputCancellations.isEmpty { await inputCancellations.removeFirst().value }
                guard canReconcileQueuedInput, currentSessionID == id else { return }
                do { try await resynchronize(id) }
                catch {
                    if canReconcileQueuedInput, currentSessionID == id, self.error == nil {
                        self.error = "Could not refresh queued messages: \(error.localizedDescription)"
                    }
                }
            } while !inputCancellations.isEmpty
        }
    }
    func scheduleSave(force: Bool = false) {
        settingsDirty = true
        commitInheritedWorkspace = commitInheritedWorkspace || force
        guard !busy, !providerRemovalPending, !isSaving, saveTask == nil, !commandsClosed else { return }
        saveTask = Task {
            defer { saveTask = nil; drainCommands() }
            do { try await saveIfIdle() }
            catch { self.error = error.localizedDescription }
        }
    }
    func saveIfIdle(force: Bool = false) async throws {
        guard !busy, !providerRemovalPending, !isSaving else { return }
        isSaving = true
        defer {
            isSaving = false
            submissionWaitingForSave?.resume()
            submissionWaitingForSave = nil
            drainCommands()
        }
        try await persistConfiguration(allowInheritedWorkspace: force)
    }
    private func persistConfiguration(allowInheritedWorkspace: Bool = false) async throws {
        guard !deletedRemotely else { throw ExecError("This conversation was deleted.") }
        guard !configurationUncertain else { throw ExecError("The previous configuration request could not be confirmed. Reopen the conversation before making further changes.") }
        guard hasWorkspaceSelection, !selectedModel.isEmpty else { return }
        // Do not create a durable conversation solely for an inherited workspace.
        guard currentSessionID != nil || workspaceChosen || commitInheritedWorkspace || allowInheritedWorkspace else { return }
        var desiredSettings = settings
        let desiredModel = selectedModel
        pauseObservation()
        transcriptReader = nil
        defer { observe() }
        do {
            if let id = currentSessionID {
                if snapshot?.model != desiredModel {
                    let value = try await api.request("PUT", AgentAPI.path(id, "/model"), .object(["model": .string(desiredModel)]))
                    try apply(value.decoded(AgentSnapshot.self), preserveSettings: true)
                }
                // Keep the backend’s legacy fallback; permission changes belong in metadata.
                desiredSettings.autoApprove = autoApproveTools
                if snapshot?.configuration.settings != desiredSettings {
                    let value = try await api.send("PUT", AgentAPI.path(id, "/settings"), body: desiredSettings)
                    try apply(value.decoded(AgentSnapshot.self), preserveSettings: true)
                }
                try await persistPermissions(id)
            } else {
                struct Create: Encodable {
                    let model: String
                    let workspace: AgentJSON // Encode an explicit null, never omit the key.
                    let settings: AgentSettings
                    let disabledTools: [String]
                    let askTools: [String]
                    let temporary: Bool?
                }
                let submitted = permissions
                let value = try await api.send("POST", "/v1/conversations", body: Create(
                    model: desiredModel, workspace: workspace.map { .string($0.root.path) } ?? .null, settings: desiredSettings,
                    disabledTools: submitted.disabled.sorted(), askTools: submitted.ask.sorted(), temporary: isTemporary ? true : nil))
                try apply(.direct(value.decoded(AgentSnapshot.self)), preserveSettings: true, submitted: submitted)
            }
            // Auto follows the acknowledgement, so it isn't a local edit to save again.
            desiredSettings.autoApprove = autoApproveTools
            settingsDirty = settings != desiredSettings || selectedModel != desiredModel || !permissionOverrides.isEmpty
            hasUnsavedChanges = false
            if settingsDirty { try await persistConfiguration() }
        } catch {
            // Configuration/create may have committed. Do not retry an uncertain write.
            configurationUncertain = true
            pendingCommands.removeAll()
            hasUnsavedChanges = true
            throw error
        }
        try await didCheckpoint?()
    }

    func promoteQuickSession() async throws {
        // Only serialize local writes (including creation and turn acceptance).
        // A running model, tool or pending approval stays live on the same ID.
        await waitForPendingSave()
        if submitting { await task?.value }
        await commandTask?.value
        await clearTask?.value
        guard isTemporary, let id = currentSessionID, !deletionPending else {
            throw ExecError(error ?? "The Quick Session could not be saved.")
        }
        pauseObservation()
        defer { observe() }
        let response = try await api.request("POST", AgentAPI.path(id, "/promote"), .object([:]))
        let saved = try response.decoded(AgentSnapshot.self)
        guard saved.id == id, response["metadata"]["temporary"] != .bool(true) else {
            throw ExecError("The Quick Session could not be saved.")
        }
        try apply(saved, preserveSettings: true)
        isTemporary = false
    }

    func loadSession(_ id: UUID) async throws {
        pauseObservation()
        let generation = observerGeneration
        restoringGeneration = generation
        defer { if restoringGeneration == generation { restoringGeneration = nil } }
        let reader = api.transcriptReader(id)
        let value = try await reader.readState()
        guard observerGeneration == generation, !Task.isCancelled else { throw CancellationError() }
        transcriptReader = reader
        settingsDirty = false
        configurationUncertain = false
        try apply(value)
        observe()
    }
    func reconnectIfNeeded() {
        guard !deletedRemotely, !deletionPending, observationLost || configurationUncertain, let id = currentSessionID, task == nil, compactionTask == nil else { return }
        task = Task {
            defer { task = nil }
            do { try await loadSession(id); error = snapshot?.storageError ?? snapshot?.operation?.error }
            catch { self.error = error.localizedDescription }
        }
    }
    private func pauseObservation() {
        projectedVersion = nil
        observerGeneration = UUID()
        observer?.cancel()
        observer = nil
        // A cancelled consumer owns its old reader until it unwinds. Never let a
        // replacement observer share that reader's iterator/cancellation cleanup.
        transcriptReader = nil
    }
    private func resynchronize(_ id: UUID) async throws {
        pauseObservation()
        let generation = observerGeneration
        resynchronizingGeneration = generation
        defer {
            if resynchronizingGeneration == generation { resynchronizingGeneration = nil }
            if observerGeneration == generation { observe() }
        }
        let reader = api.transcriptReader(id)
        let value = try await reader.readState()
        guard observerGeneration == generation, !Task.isCancelled else {
            await reader.close()
            return
        }
        transcriptReader = reader
        try apply(value)
    }
    func beginDeletion() {
        deletionPending = true
        pauseObservation()
    }
    func resumeAfterFailedDeletion() {
        deletionPending = false
        observe()
    }
    private func observe() {
        observer?.cancel()
        guard !commandsClosed, !deletedRemotely, !deletionPending, let id = currentSessionID else { return }
        let generation = UUID()
        observerGeneration = generation
        observationLost = false
        let reader = transcriptReader ?? api.transcriptReader(id)
        transcriptReader = reader
        let sleep = observationSleep
        observer = Task { [weak self] in
            var reader = reader
            var failures = 0
            var delay = 250
            // Retry only authoritative reads. A healthy changes connection cannot
            // recover a lost transcript lease by itself, so keep a bounded-backoff
            // recovery loop until reads succeed or this presentation is closed.
            while !Task.isCancelled {
                guard self?.observerGeneration == generation else { return }
                do {
                    while true {
                        let snapshot = try await reader.nextState()
                        guard let self, self.observerGeneration == generation, !Task.isCancelled else { return }
                        try self.apply(snapshot)
                        self.observationLost = false
                        if self.error == Self.observationLossMessage { self.error = nil }
                        failures = 0
                        delay = 250
                    }
                } catch {
                    await reader.close()
                    // Keep the last authoritative operation state during a read failure.
                }
                guard let self, self.observerGeneration == generation, !Task.isCancelled else { return }
                failures += 1
                if failures >= 2 {
                    if !self.observationLost {
                        let presence = (try? await self.confirmPresence?()) ?? .present
                        // Catalog reconciliation may close or replace this observer.
                        guard self.observerGeneration == generation, !Task.isCancelled else { return }
                        self.observationLost = true
                        if presence == .present, self.error == nil { self.error = Self.observationLossMessage }
                    }
                    do { try await sleep(.milliseconds(delay)) } catch { return }
                    delay = min(delay * 2, 8_000)
                }
                guard self.observerGeneration == generation, !Task.isCancelled else { return }
                // A stale cursor or rejected snapshot requires fresh authoritative
                // state. Neither reconnecting nor closing a lease replays a mutation.
                reader = self.api.transcriptReader(id)
                self.transcriptReader = reader
            }
        }
    }
    enum ProjectionChange { case reconstructed, streamingText }

    @discardableResult func apply(_ value: AgentSnapshot, preserveSettings: Bool = false) throws -> ProjectionChange {
        try apply(.direct(value), preserveSettings: preserveSettings)
    }
    @discardableResult func apply(_ state: AgentTranscriptState) throws -> ProjectionChange {
        try apply(.sync(state), preserveSettings: false)
    }
    @discardableResult private func apply(_ source: SnapshotSource, preserveSettings: Bool, submitted: ToolPermissions? = nil) throws -> ProjectionChange {
        let value = source.value, predecessor = projectedVersion
        projectedVersion = nil // Never bless a rejected, partial, or only partially projected snapshot.
        if let id = currentSessionID, id != value.id { throw ExecError("The backend returned a different conversation.") }
        if let state = source.state, state.offset != 0 { throw ExecError("Incomplete conversation history.") }
        let wasActive = operationActive
        let hadSnapshot = snapshot != nil
        let change: ProjectionChange
        if source.state?.replacesStreamingText(of: predecessor) == true, let tail = value.messages.last,
           let row = messages.last, row.id == tail.id, row.role == .assistant, row.status == .streaming {
            // Exactly one plain terminal assistant, no pending cards/inputs. The
            // already-projected prefix, persisted result -> row indices, pending
            // IDs and (empty) reference set all still belong to this predecessor.
            messages[messages.count - 1].text = tail.text
            change = .streamingText
        } else {
            messages = try projectMessages(value)
            conversationImages.updateReferences(value.imageReferences)
            if !value.pendingInput.isEmpty || !queuedMessages.isEmpty { updateQueuedMessages(from: value) }
            change = .reconstructed
        }
        // Compare with the submitted value on acknowledgements so a second edit
        // (including a reversion) made during the request is not lost.
        if let base = submitted ?? (settingsDirty ? snapshot?.permissions : nil) {
            permissions = value.permissions.mergingEdits(from: base, to: permissions)
        } else {
            permissions = value.permissions
        }
        received = source
        currentSessionID = value.id
        if !commandsClosed { conversationImages.direct.connect(value.id, transport: api.transport) }
        workspace = value.workspace.map { Workspace(root: URL(fileURLWithPath: $0)) }
        if !preserveSettings && !settingsDirty {
            selectedModel = value.model
            selectedEffort = value.configuration.settings.effort
            systemPrompt = value.configuration.settings.systemPrompt
            searchModel = value.configuration.settings.searchModel ?? ""
        }
        // Live policy follows authoritative state even while idle-only edits are queued.
        autoApproveTools = value.configuration.settings.autoApprove
        contextUsage = value.contextUsage
        hasUnsavedChanges = configurationUncertain || value.storageError != nil
        if let failure = value.storageError ?? value.operation?.error { error = failure }
        isStopping = stopTask != nil || value.operation?.state == "cancelling"
        isSending = value.operation?.active == true && !isCompacting
        if !operationActive { isCompacting = false }
        try tools.apply(value.approval)
        // Hydration/upload can change native rows independently of the wire
        // transcript. Deliberately never seed reuse from image-bearing history.
        if conversationImages.references.isEmpty && !commandsClosed && !deletedRemotely && !deletionPending {
            projectedVersion = source.state?.version
        }
        updateSleepActivity()
        loadImages()
        if !operationActive { drainCommands() }
        if let completionID = value.completedTurnID, !deletedRemotely, !deletionPending, !commandsClosed {
            didObserveCompletion?(completionID, hadSnapshot)
        }
        if wasActive && !operationActive {
            didFinish?()
            Task { [weak self] in
                do { try await self?.didCheckpoint?() }
                catch { self?.error = error.localizedDescription }
            }
        }
        return change
    }
    private func projectMessages(_ snapshot: AgentSnapshot) throws -> [Message] {
        var indices: [UUID: Int] = [:], ids = pendingIDs
        do {
            let rows = try snapshot.transcript(images: conversationImages.cache, pendingIDs: &ids) { id, index in
                indices[id] = index
            }
            pendingIDs = ids
            investigationRows = indices
            return rows
        } catch {
            investigationRows = [:]
            throw error
        }
    }

    private func updateQueuedMessages(from snapshot: AgentSnapshot) {
        guard !deletedRemotely else { return }
        queuedMessages = snapshot.queuedMessages(images: conversationImages.cache)
    }
    private func nextImageToLoad() -> AgentImage? {
        conversationImages.references.values.first { conversationImages.cache[$0.id] == nil && !failedImageIDs.contains($0.id) }
    }
    private func loadImages() {
        guard imageTask == nil, nextImageToLoad() != nil else { return }
        imageTask = Task { [weak self] in
            guard let self else { return }
            defer { imageTask = nil }
            while !Task.isCancelled, let ref = nextImageToLoad() {
                do {
                    guard (1...ImageAttachment.maximumTotalBytes).contains(ref.byteCount) else {
                        throw ExecError("The backend returned an invalid image size.")
                    }
                    let value = try await api.get("/v1/images/\(ref.id.uuidString.lowercased())")
                    try Task.checkCancellation()
                    guard conversationImages.references[ref.id] == ref else { continue }
                    guard let base64 = value["base64"].string, base64.utf8.count == (ref.byteCount + 2) / 3 * 4,
                          let data = Data(base64Encoded: base64), data.count == ref.byteCount,
                          SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == ref.sha256 else {
                        throw ExecError("The backend returned an invalid image.")
                    }
                    conversationImages.cache[ref.id] = ImageAttachment(id: ref.id, name: ref.name, mediaType: ref.mediaType, data: data)
                    if let snapshot = self.snapshot {
                        if snapshot.pendingInput.contains(where: { $0.images?.contains(where: { $0.id == ref.id }) == true }) {
                            updateQueuedMessages(from: snapshot)
                        }
                        // Project the latest authoritative text, not a row saved before the image request.
                        messages = try projectMessages(snapshot)
                    }
                } catch {
                    guard !Task.isCancelled else { break }
                    guard conversationImages.references[ref.id] == ref else { continue }
                    failedImageIDs.insert(ref.id); self.error = error.localizedDescription
                }
            }
        }
    }
    @discardableResult func importAttachments(_ load: @escaping @MainActor () async throws -> AttachmentDrop.Batch) -> Task<Void, Never>? {
        guard canEditDraft else { return nil }
        pendingImports += 1
        let previous = lastImport
        let next = Task {
            await previous?.value
            defer {
                pendingImports -= 1
                if pendingImports == 0 { lastImport = nil }
            }
            do {
                let batch = try await load()
                let original = draftImages
                var combined = original + batch.images
                guard combined.count <= ImageAttachment.maximumCount else { throw ExecError("Attach up to 600 images.") }
                if ImageAttachment.maximumSide(count: combined.count) < ImageAttachment.maximumSide(count: original.count),
                   !original.isEmpty {
                    let side = ImageAttachment.maximumSide(count: combined.count)
                    let resized = try await Task.detached(priority: .userInitiated) {
                        try original.map { try ImageDrop.fit($0, maximumSide: side) }
                    }.value
                    guard draftImages == original else { throw ExecError("The draft changed during import. Drop the images again.") }
                    combined = resized + batch.images
                }
                try ImageAttachment.validate(combined)
                try FileAttachment.validate(draftFiles + batch.files, images: combined)
                draftImages = combined
                draftFiles += batch.files
            } catch { self.error = error.localizedDescription }
        }
        lastImport = next
        return next
    }

    private func uploadFile(_ file: FileAttachment, session: UUID) async throws -> AgentFile {
        let path = AgentAPI.path(session, "/files")
        let ref: AgentFile
        let byteCount: Int
        let digest: String
        if let staged = file.staged {
            uploadingFile = true
            defer { uploadingFile = false }
            let response = try await api.transport.uploadFile(path, name: file.name, fromFile: staged.url)
            ref = try JSONDecoder().decode(AgentFile.self, from: response)
            byteCount = staged.byteCount
            digest = staged.sha256
        } else {
            let value = try await api.request("POST", path, .object([
                "name": .string(file.name), "base64": .string(file.data.base64EncodedString())]))
            ref = try value.decoded(AgentFile.self)
            byteCount = file.data.count
            digest = SHA256.hash(data: file.data).map { String(format: "%02x", $0) }.joined()
        }
        guard ref.name == file.name, ref.byteCount == byteCount, ref.sha256.lowercased() == digest else {
            throw ExecError("The backend returned an invalid file attachment.")
        }
        return ref
    }

    // Uploads can suspend. A queued model choice or a replacement operation must not
    // authorize native audio for a different target; the ordinary file IDs still go through.
    private func confirmsAudioTarget(_ modelID: String, sessionID: UUID, operationID: UUID?) -> Bool {
        guard let snapshot, snapshot.id == sessionID, snapshot.model == modelID, selectedModel == modelID,
              model?.acceptsAudio == true, provider.isModelAvailable(modelID) else { return false }
        return (snapshot.operation?.active == true ? snapshot.operation?.id : nil) == operationID
    }

    private var canPrepareSubmission: Bool {
        canRequestCommands && hasUsableModel && !deletionPending && !isStopping && clearTask == nil && !Task.isCancelled
    }

    func send() {
        let expanded = composerDraft.text
        let trimmed = expanded.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !draftImages.isEmpty || !draftFiles.isEmpty,
              canPrepareSubmission, !isImportingAttachments, task == nil || submitting,
              commandTask == nil || compactionTask != nil || isSaving,
              !isSaving || pendingCommands.isEmpty else { return }
        // Never trim a paste at the edge of a message (e.g. indented code or a final newline).
        let text = composerDraft.hasPastes ? expanded : trimmed
        guard !submissions.contains(where: { $0.text == text && $0.images == draftImages && $0.files == draftFiles }) else { return }
        submissions.append(Submission(draft: composerDraft, text: text, images: draftImages, files: draftFiles,
                                      model: selectedModel, operationID: operationActive ? snapshot?.operation?.id : nil,
                                      compaction: compactionTask))
        draft = ""
        draftImages = []
        draftFiles = []
        guard !submitting else { return }
        submitting = true
        if compactionTask == nil { acceptedOperationID = nil }
        error = nil
        task = Task {
            defer {
                if clearTask == nil { restoreUnsentSubmissions() }
                submitting = false; task = nil; updateSleepActivity(); drainCommands()
            }
            await waitForPendingSave()
            // A direct saveIfIdle (unlike scheduleSave) has no saveTask.
            if isSaving {
                if let commandTask { await commandTask.value }
                else { await withCheckedContinuation { submissionWaitingForSave = $0 } }
            }
            await drainSubmissions()
        }
    }

    private func restoreUnsentSubmissions() {
        guard !submissions.isEmpty else { return }
        // Keep paste provenance and any edits made while awaiting the receipt.
        let parts = (submissions.map { $0.draft.parts } + [composerDraft.parts]).filter { !$0.isEmpty }
        composerDraft = ComposerDraft(parts: Array(parts.joined(separator: [.text("\n")])))
        draftImages = submissions.flatMap(\.images) + draftImages
        draftFiles = submissions.flatMap(\.files) + draftFiles
        submissions.removeAll()
    }

    private func drainSubmissions() async {
        while let input = submissions.first, canPrepareSubmission {
            let inputImages = input.images, inputFiles = input.files
            let modelAtSend = input.model
            // A follow-up sent before the first receipt can now see the accepted operation.
            // Never replace a target that was already known at submit time.
            var steeringOperationID = input.operationID ?? (operationActive ? snapshot?.operation?.id : nil)
            var requestDispatched = false
            do {
                if let pendingCompaction = input.compaction {
                    // Wait only for acceptance, not completion. Bind this single send to
                    // that operation; a failed/uncertain compaction must not start a turn.
                    guard let operationID = await pendingCompaction.value,
                          canPrepareSubmission else { return }
                    steeringOperationID = operationID
                }
                if snapshot?.metadata.parent != nil, steeringOperationID == nil,
                   let id = currentSessionID {
                    // A child can be opened between creation and its first turn.
                    // Refresh before choosing a route; never submit a competing turn.
                    try await resynchronize(id)
                    guard canPrepareSubmission else { return }
                    guard operationActive, let operation = snapshot?.operation else {
                        throw ExecError("This sub-agent is no longer running. Send a new task in the parent session.")
                    }
                    steeringOperationID = operation.id
                }
                if steeringOperationID == nil {
                    acceptedOperationID = nil
                    try await persistConfiguration(allowInheritedWorkspace: true)
                    guard canPrepareSubmission else { return }
                }
                guard let id = currentSessionID else { throw ExecError("Choose a workspace and model before sending a message.") }
                // Select the local capture adapter, without granting screen or OS access.
                if steeringOperationID == nil, api.desktop.frontendID != nil, !api.desktop.enabled.contains(id) {
                    try await api.desktop.setEnabled(true, for: id)
                    guard canPrepareSubmission else { return }
                }
                try ImageAttachment.validate(inputImages)
                try FileAttachment.validate(inputFiles, images: inputImages)
                var images: [AgentImage] = []
                for image in inputImages {
                    let value = try await api.request("POST", AgentAPI.path(id, "/images"), .object([
                        "name": .string(image.name), "base64": .string(image.data.base64EncodedString())]))
                    guard canPrepareSubmission else { return }
                    let ref = try value.decoded(AgentImage.self)
                    conversationImages.cache[ref.id] = ImageAttachment(id: ref.id, name: ref.name, mediaType: ref.mediaType, data: image.data)
                    images.append(ref)
                }
                var files: [String] = []
                var audio: [String] = []
                var nativeBytes = inputImages.reduce(0) { $0 + $1.data.count }
                for file in inputFiles {
                    let ref: AgentFile
                    if let uploaded = uploadedFiles[file.id], uploaded.session == id {
                        ref = uploaded.file
                    } else {
                        ref = try await uploadFile(file, session: id)
                        guard canPrepareSubmission else { return }
                        uploadedFiles[file.id] = (session: id, file: ref)
                    }
                    let managedID = ref.id.uuidString.lowercased()
                    files.append(managedID)
                    if FileAttachment.isAudio(ref.name) { audio.append(managedID); nativeBytes += ref.byteCount }
                }
                guard canPrepareSubmission else { return }
                let includeAudio = !audio.isEmpty && audio.count <= 4 && nativeBytes <= ImageAttachment.maximumTotalBytes && confirmsAudioTarget(modelAtSend, sessionID: id, operationID: steeringOperationID)
                struct Input: Encodable {
                    let operationID: String?
                    let text: String
                    let images: [AgentImage]
                    let files: [String]
                    let audio: [String]?
                    let pasteRanges: [MessagePasteRange]?
                }
                let ranges = input.draft.pasteRanges
                let body = Input(operationID: steeringOperationID?.uuidString.lowercased(), text: input.text,
                                 images: images, files: files, audio: includeAudio ? audio : nil,
                                 pasteRanges: ranges.isEmpty ? nil : ranges)
                requestDispatched = true
                if steeringOperationID != nil {
                    // Keep the original operation target even if it finishes during upload.
                    // A rejected/uncertain queue request must never become a new turn.
                    _ = try await api.send("POST", AgentAPI.path(id, "/steer"), body: body)
                } else {
                    let receipt = try await api.send("POST", AgentAPI.path(id, "/turns"), body: body)
                    acceptedOperationID = receipt["operationID"].string.flatMap(UUID.init(uuidString:))
                    latestImmediateSendID = receipt["messageID"].string.flatMap(UUID.init(uuidString:))
                }
                submissions.removeFirst() // A failed refresh must not restore accepted input.
                for file in inputFiles { uploadedFiles.removeValue(forKey: file.id) }
                // A full read reconciles even if the operation settled before HTTP acknowledgement.
                try await resynchronize(id)
                try await didCheckpoint?()
            } catch {
                if !requestDispatched, Task.isCancelled { return }
                self.error = error.localizedDescription
                // Never resubmit. A lost acknowledgement can follow accepted input or effects.
                if requestDispatched, let id = currentSessionID { try? await resynchronize(id) }
                return
            }
        }
    }
    var canClear: Bool {
        canRequestCommands && !deletedRemotely && !deletionPending && clearTask == nil && commandTask == nil && !isSaving &&
            !hasUnsavedChanges && currentSessionID != nil
    }
    func clear() {
        guard canClear, let id = currentSessionID else { return }
        let originalDraft = composerDraft
        // Block further submissions and let any dispatched request settle before resetting.
        let pendingSubmission = task
        let pendingStop = stopTask
        let clearBeforeSaving = operationActive || pendingSubmission != nil || pendingStop != nil
        clearTask = Task {
            defer {
                // Restore only after Clear has consumed its own unchanged command.
                restoreUnsentSubmissions()
                clearTask = nil; updateSleepActivity(); drainCommands()
            }
            do {
                await pendingSubmission?.value
                await pendingStop?.value
                await waitForPendingSave()
                if !clearBeforeSaving { try await persistConfiguration() }
                try Task.checkCancellation()
                pauseObservation()
                transcriptReader = nil
                defer { observe() }
                do {
                    let value = try await api.request("POST", AgentAPI.path(id, "/clear"), .object([:]))
                    try apply(value.decoded(AgentSnapshot.self), preserveSettings: clearBeforeSaving)
                } catch {
                    // The reset may have committed. Reconcile by reading, never repeat it.
                    configurationUncertain = true
                    hasUnsavedChanges = true
                    pendingCommands.removeAll()
                    throw error
                }
                acceptedOperationID = nil
                pendingIDs.removeAll()
                imageTask?.cancel()
                conversationImages.cache.removeAll()
                conversationImages.direct.clear()
                failedImageIDs.removeAll()
                uploadedFiles.removeAll()
                error = nil
                if clearBeforeSaving { try await persistConfiguration() }
                if composerDraft == originalDraft, let command = originalDraft.command,
                   command.page == .clear || (command.page == nil && ComposerCommand.Page.clear.matches(command.query)) {
                    draft = ""
                }
                try await didCheckpoint?()
            } catch { self.error = error.localizedDescription }
        }
    }

    var canCompact: Bool {
        // Capability belongs to the backend's model, not a queued local selection.
        canRequestCommands && !messages.isEmpty && snapshot?.model == selectedModel &&
            snapshot?.supportsCompaction == true && snapshot?.pendingInput.isEmpty == true
    }
    func compact() {
        guard canCompact else { return }
        whenIdle("compact") { [weak self] in
            guard let self else { return }
            guard self.canCompact, self.snapshot?.pendingInput.isEmpty != false else {
                throw ExecError("Compaction is unavailable for the selected model or pending input.")
            }
            self.compactNow()
            _ = await self.compactionTask?.value
        }
    }
    private func compactNow() {
        guard !backendBusy, !isSaving, let id = currentSessionID else { return }
        acceptedOperationID = nil
        isCompacting = true
        compactionTask = Task {
            defer { compactionTask = nil; updateSleepActivity(); drainCommands() }
            do {
                let receipt = try await api.request("POST", AgentAPI.path(id, "/compact"), .object([:]))
                guard let operationID = receipt["operationID"].string.flatMap(UUID.init(uuidString:)) else {
                    throw ExecError("The backend did not confirm the compaction operation.")
                }
                acceptedOperationID = operationID
                try await resynchronize(id)
                return operationID
            } catch {
                self.error = error.localizedDescription
                isCompacting = operationActive
                return nil
            }
        }
    }
    func stop() {
        guard stopTask == nil, clearTask == nil else { return }
        pendingCommands.removeAll()
        commandTask?.cancel()
        // A video can take arbitrarily long. Cancel only during preparation, never after dispatch.
        if uploadingFile { task?.cancel() }
        // A submit may still be awaiting its receipt. Wait for its single request,
        // then target the operation actually accepted; never cancel by session alone.
        let pending = task
        let pendingCompaction = compactionTask
        let requestedID = operationActive ? snapshot?.operation?.id : nil
        isStopping = true
        stopTask = Task {
            _ = await pendingCompaction?.value
            await pending?.value
            defer { stopTask = nil; isStopping = operationActive && snapshot?.operation?.state == "cancelling"; updateSleepActivity(); drainCommands() }
            guard let id = currentSessionID else { return }
            pauseObservation()
            defer { observe() }
            do {
                let reader = api.transcriptReader(id)
                let current = try await reader.read()
                transcriptReader = reader
                try apply(current)
                guard let operation = current.operation, operation.active else { return }
                guard let target = requestedID ?? (pending != nil || pendingCompaction != nil ? acceptedOperationID : nil), operation.id == target else {
                    throw ExecError("The active operation changed or its acceptance could not be confirmed. Inspect the conversation before stopping it.")
                }
                _ = try await api.request("POST", AgentAPI.path(id, "/cancel"), .object(["operationID": .string(operation.id.uuidString.lowercased())]))
                // Explicit stop waits for cleanup even when the observer disconnected.
                while true {
                    let value = try await reader.read()
                    try apply(value)
                    if value.operation?.active != true || value.operation?.id != target { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
            } catch {
                // Confirmed quit can close the change stream while Stop is still
                // reading it. Don't show that expected teardown as a Stop failure.
                if commandsClosed, error is CancellationError { return }
                // The parent may save the interrupted result and remove its child
                // before this cleanup read. Only confirmed absence makes a 404
                // expected; cancellation/transport/storage failures remain actionable.
                if isSubagent, (error as? AgentHTTPError)?.status == 404,
                   (try? await confirmPresence?()) == .removed { return }
                self.error = error.localizedDescription
                isStopping = false
            }
        }
    }
    var canRequestFork: Bool { canFork }
    var canFork: Bool { canRequestCommands && !deletedRemotely && !hasUnsavedChanges && currentSessionID != nil }
    // Omit unchanged fields so the backend inherits its latest source snapshot.
    private var pendingForkOverrides: [String: AgentJSON] {
        guard let snapshot else { return [:] }
        let saved = snapshot.configuration.settings
        var overrides = permissionOverrides
        let modelChanged = selectedModel != snapshot.model
        if modelChanged { overrides["model"] = .string(selectedModel) }
        if selectedEffort != saved.effort { overrides["effort"] = selectedEffort.map { .string($0) } ?? .null }
        if systemPrompt != saved.systemPrompt { overrides["systemPrompt"] = .string(systemPrompt) }
        if modelChanged || searchModel != (saved.searchModel ?? ""), effectiveSearchModel != saved.searchModel {
            overrides["searchModel"] = effectiveSearchModel.map { .string($0) } ?? .null
        }
        return overrides
    }
    func copyConversation(from source: ChatStore, investigation: (quote: String, query: String)? = nil) async throws {
        await source.waitForPendingSave()
        try Task.checkCancellation()
        if investigation == nil && !source.busy && !source.pendingForkOverrides.isEmpty {
            try await source.saveIfIdle()
            try Task.checkCancellation()
        }
        guard source.canFork, let id = source.currentSessionID else { throw ExecError("Cannot fork this conversation right now.") }
        guard investigation == nil || source.investigationSessionID == id else { throw CancellationError() }
        var overrides = source.pendingForkOverrides
        if let investigation {
            overrides["investigation"] = .object(["quote": .string(investigation.quote), "query": .string(investigation.query),
                                                  "temporary": .bool(true)])
        }
        let fork = { [api, overrides] in try await api.request("POST", AgentAPI.path(id, "/fork"), .object(overrides)) }
        // Once submitted, let a temporary fork return its ID even if the popup
        // closes. The controller can then discard it instead of leaking a chat.
        let value = if investigation != nil { try await Task { try await fork() }.value } else { try await fork() }
        let saved = try value.decoded(AgentSnapshot.self)
        if investigation != nil, saved.id == id { throw ExecError("The backend returned the original conversation.") }
        try apply(saved)
        observe()
    }
    private func updateSleepActivity() {
        if busy && sleepActivity == nil { sleepActivity = sleepPrevention.begin() }
        if !busy, let activity = sleepActivity { sleepPrevention.end(activity); sleepActivity = nil }
    }
    func closePresentation() {
        cancelPendingCommands()
        pauseObservation()
        transcriptReader = nil
        imageTask?.cancel(); imageTask = nil
        conversationImages.direct.disconnect()
        if let activity = sleepActivity { sleepPrevention.end(activity); sleepActivity = nil }
    }
}
