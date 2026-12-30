#if canImport(ExecRemote)
import ExecRemote
#endif
import Foundation
import Observation

/// Native navigation/account presentation. Rust owns all durable conversation state.
@MainActor @Observable final class ChatLibrary {
    private(set) var current: ChatStore
    private(set) var models: [ChatModel] = []
    enum SettingsTab: CaseIterable { case modelsAndTools, appearance, tools, systemPrompt, accounts, remoteAccess, usage, updates }
    var settingsTab = SettingsTab.modelsAndTools
    private var accountError: String?
    private var synchronizationError: String?
    var connectionError: String? {
        get { accountError ?? synchronizationError }
        set { accountError = newValue; synchronizationError = nil }
    }
    private(set) var pendingProviderRemoval: ProviderConnection?
    private(set) var openingSessionID: UUID?
    var navigating: Bool { openingTask != nil || !mutations.isEmpty }
    private enum ProviderChange { case adding, browserSignIn, removing, renaming }
    private var providerChange: ProviderChange?
    private struct ProviderAddition {
        let id: String
        let credential: String?
        let name: String?
    }
    private var queuedAddition: ProviderAddition?
    var showsConnectionProgress: Bool { providerChange == .adding || removingProvider }
    var authenticating: Bool { showsConnectionProgress || providerChange == .browserSignIn }
    var removingProvider: Bool { providerChange == .removing }
    private var navigationError: String?
    private var modelRefreshError: String?
    private var savedSummaries: [SessionSummary] = []
    @ObservationIgnored var didApplyCatalog: (@MainActor ([SessionSummary], [SessionSummary]) -> Void)?
    private var unreadCompletionIDs: Set<UUID> = []
    // The catalog and resident can see the same completion in either order, even
    // after a visit or eviction. Remember it for the lifetime of this session.
    @ObservationIgnored private var observedCompletionIDs: [UUID: Set<UUID>] = [:]
    private var sidebarOrder: [UUID] = []
    private var pendingSidebarOrder: [UUID]?
    private var sidebarRevision = 0
    var isReorderingSessions: Bool { pendingSidebarOrder != nil }
    private(set) var pendingNewConversation: ChatStore?
    private var catalogRequest = 0
    private(set) var openConversations: [ChatStore] = []
    private(set) var quickSessions: [ChatStore] = []
    private(set) var detachedSessionIDs: Set<UUID> = []
    private var loading: ChatStore?
    private var openingTask: Task<Void, Never>?
    private var selectionRequest = 0
    private var mutations: [(task: Task<Void, Never>, target: ChatStore?)] = []
    private var deletingIDs: Set<UUID> = []
    private var accountTask: Task<Void, Never>?
    private var modelTask: Task<Void, Never>?
    private var defaultsTask: Task<Void, Never>?
    private var defaultsRevision = 0
    private var accountGeneration = 0
    private var registeringIDs: Set<UUID> = []
    private let provider: any ChatProvider
    let organizer: Organizer
    private let sessions: SessionCatalog
    private let preferences: UserDefaults
    private static let modelCacheKey = "chat.modelCatalog"
    private let residentLimit: Int
    private var restoringDefaults = false
    private var synchronization: Task<Void, Never>?
    private let synchronizationSleep: @Sendable (Duration) async throws -> Void
    // Keep the last acknowledged remote state across settings presentations, scoped
    // to this library's backend. Pairing QR content remains local to the view.
    let remoteAccessSettings: RemoteAccessSettings
    private struct UsageCache: Codable {
        var accounts: [String: String] = [:]
        var usage: CachedAccountUsage? // Legacy default OpenAI report.
        var usageByProvider: [String: CachedAccountUsage]?
        var balances: [String: [AccountBalance]] = [:]
    }
    private static let usageCacheKey = "chat.accountUsage"
    private var usageAccounts: [String: String] = [:]
    private var cachedUsage: [String: CachedAccountUsage] = [:]
    private var balances: [String: [AccountBalance]] = [:]
    func accountUsageReport(for providerID: String) -> CachedAccountUsage? {
        matchesUsageAccount(providerID) ? cachedUsage[providerID] : nil
    }
    private(set) var systemPrompt = ""
    private(set) var savingSystemPrompt = false
    var defaultModel = "" { didSet { if defaultModel != oldValue { defaultEffort = nil }; saveDefaults() } }
    var defaultEffort: String? { didSet { saveDefaults() } }
    var automaticTitles = true { didSet { saveDefaults() } }
    private(set) var defaultAutoApproveTools = true
    private(set) var defaultDisabledTools: Set<String> = ["shell"]
    private(set) var defaultAskTools: Set<String>?
    var defaultPermissions: ToolPermissions {
        ToolPermissions(disabled: defaultDisabledTools, ask: defaultAskTools, autoApprove: defaultAutoApproveTools)
    }
    func setDefaultPermissions(_ permissions: ToolPermissions) {
        guard permissions != defaultPermissions else { return }
        defaultDisabledTools = permissions.disabled
        defaultAskTools = permissions.ask
        saveDefaults()
    }
    var defaultSessionModel: ChatModel? { models.first { $0.id == defaultModel } ?? models.first }
    private var newConversationModel: String { defaultSessionModel?.id ?? defaultModel }
    var toolAvailabilityAPI: AgentAPI { provider.api }
    var defaultToolAvailabilityQuery: ToolAvailabilityQuery {
        ToolAvailabilityQuery(names: SessionTool.names, model: newConversationModel,
                              captureFrontendID: provider.api.desktop.frontendID)
    }
    var effectiveDefaultModel: String { defaultModel.isEmpty ? "" : defaultSessionModel?.id ?? "" }
    var effectiveDefaultEffort: String? { defaultSessionModel?.efforts.contains { $0.id == defaultEffort } == true ? defaultEffort : nil }
    func setDefaultEffort(_ effort: String?) { defaultEffort = effort }

    init(provider: any ChatProvider, preferences: UserDefaults = .standard, residentLimit: Int = 8,
         remoteAccessProfileName: String? = nil,
         synchronizationSleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.synchronizationSleep = synchronizationSleep
        self.provider = provider
        self.preferences = preferences
        self.residentLimit = max(1, residentLimit)
        organizer = Organizer(preferences: preferences)
        sessions = SessionCatalog(api: provider.api, preferences: preferences)
        let remoteToggleCache = remoteAccessProfileName.map {
            RemoteAccessSettings.ToggleCache(preferences: preferences, profileName: $0)
        }
        remoteAccessSettings = RemoteAccessSettings(api: provider.api, toggleCache: remoteToggleCache)
        current = ChatStore(provider: provider, disabledTools: ["shell"])
        if let data = preferences.data(forKey: Self.modelCacheKey),
           let cached = try? JSONDecoder().decode([ChatModel].self, from: data) {
            models = cached
            current.installModels(cached)
        }
        if let data = preferences.data(forKey: Self.usageCacheKey),
           let cached = try? JSONDecoder().decode(UsageCache.self, from: data) {
            usageAccounts = cached.accounts
            cachedUsage = cached.usageByProvider ?? [:]
            if let legacy = cached.usage, cachedUsage["openai"] == nil { cachedUsage["openai"] = legacy }
            balances = cached.balances
        }
        organizer.library = self
        observe(current)
        openConversations = [current]
    }
    func restore() async throws {
        guard try await sessions.restore() else { throw AgentHTTPError(status: 409, message: "Shared settings are busy.") }
        restoringDefaults = true
        let config = sessions.configuration
        automaticTitles = config.automaticTitles
        defaultModel = config.defaultModel ?? ""
        defaultEffort = config.settings.effort
        systemPrompt = config.settings.systemPrompt
        defaultAutoApproveTools = config.settings.autoApprove
        defaultDisabledTools = Set(config.defaultDisabledTools)
        defaultAskTools = config.defaultAskTools.map(Set.init)
        restoringDefaults = false
        current = try makeConversation()
        openConversations = [current]
        try await provider.refreshConnections()
        models = models.filter { provider.isModelAvailable($0.id) }
        cacheModels()
        for item in conversations { applyModels(to: item) }
        try await refreshCatalog()
        if let id = sessions.selected, savedSummaries.contains(where: { $0.id == id && !$0.unreadable }) {
            try await current.loadSession(id)
        }
        refreshModels()
    }
    func saveSystemPrompt(_ prompt: String) async throws {
        guard prompt != systemPrompt, !savingSystemPrompt else { return }
        savingSystemPrompt = true
        defer { savingSystemPrompt = false }
        try await sessions.update { $0.settings.systemPrompt = prompt }
        systemPrompt = sessions.configuration.settings.systemPrompt
        for item in openConversations {
            item.systemPrompt = systemPrompt
            item.scheduleSave()
        }
    }
    private func saveDefaults() {
        guard !restoringDefaults else { return }
        defaultsRevision += 1
        guard defaultsTask == nil else { return }
        defaultsTask = Task {
            defer { defaultsTask = nil }
            await Task.yield()
            while true {
                let revision = defaultsRevision
                let model = defaultModel.isEmpty ? nil : defaultModel
                let effort = defaultEffort
                let titles = automaticTitles
                let disabledTools = defaultDisabledTools.sorted()
                let askTools = defaultAskTools?.sorted()
                do {
                    try await sessions.update {
                        $0.defaultModel = model
                        $0.automaticTitles = titles
                        $0.defaultDisabledTools = disabledTools
                        $0.settings.effort = effort
                        $0.defaultAskTools = askTools
                    }
                }
                catch {
                    navigationError = error.localizedDescription
                    // Only a newer explicit edit may follow a definite validation
                    // rejection. An uncertain write still requires read-only recovery.
                    guard (error as? AgentHTTPError)?.status == 400, revision != defaultsRevision else { return }
                }
                if revision == defaultsRevision { return }
            }
        }
    }
    var sidebarSessions: [SessionSummary] {
        sessionList.filter { $0.parent == nil && !detachedSessionIDs.contains($0.id) }
    }
    func childSessions(of id: UUID?) -> [SessionSummary] {
        guard let id else { return [] }
        return sessionList.filter { $0.parent?.sessionId == id }
    }
    func hasConversation(_ conversation: ChatStore) -> Bool { conversation.hasWorkspaceSelection || !conversation.messages.isEmpty }
    var sessionList: [SessionSummary] {
        var summaries = Dictionary(uniqueKeysWithValues: savedSummaries.map { ($0.id, $0) })
        for item in openConversations { if let summary = item.summary { summaries[summary.id] = summary } }
        // A create response can arrive before its catalog order is persisted.
        // Show those new residents at the top from their very first frame.
        let knownIDs = Set(sidebarOrder + savedSummaries.map(\.id))
        var result = openConversations.reversed().compactMap { item -> SessionSummary? in
            guard let id = item.currentSessionID, !knownIDs.contains(id) else { return nil }
            return summaries.removeValue(forKey: id)
        }
        result += sidebarOrder.compactMap { summaries.removeValue(forKey: $0) }
        result += savedSummaries.compactMap { summaries.removeValue(forKey: $0.id) }
        result += summaries.values.sorted { $0.id.uuidString < $1.id.uuidString }
        if let pendingSidebarOrder {
            // Keep the dropped order through intervening checkpoint/catalog updates.
            // New sessions still appear at the top; removed sessions stay removed.
            var remaining = Dictionary(uniqueKeysWithValues: result.map { ($0.id, $0) })
            let ordered = pendingSidebarOrder.compactMap { remaining.removeValue(forKey: $0) }
            return result.filter { remaining[$0.id] != nil } + ordered
        }
        return result
    }
    var sidebarTree: OutlineTree { organizer.outline(SidebarSessionGroup.snapshot(self)) }
    var sessionShortcuts: [(number: Int, session: SessionSummary)] { sidebarTree.shortcuts }
    var connections: [ProviderConnection] { provider.connections }
    var connectedProviders: [ProviderConnection] { connections.filter { $0.account != nil } }
    var hasConnectedProvider: Bool { !connectedProviders.isEmpty }
    private static let onboardingKey = "hasCompletedOnboarding"
    var isOnboarded: Bool { hasConnectedProvider && preferences.bool(forKey: Self.onboardingKey) }

    func completeOnboarding() -> Bool {
        guard hasConnectedProvider else { return false }
        if current.currentSessionID == nil && !current.hasWorkspaceSelection && !current.hasUnsentDraft {
            current.setPermissions(defaultPermissions)
        }
        preferences.set(true, forKey: Self.onboardingKey)
        return true
    }

    var account: String? { provider.account }
    var modelGroups: [ProviderModelGroup] {
        let byProvider = Dictionary(grouping: models) { provider.providerID(for: $0.id) }
        return connections.compactMap { connection in
            guard let available = byProvider[connection.id] else { return nil }
            return ProviderModelGroup(id: connection.id, name: providerPickerName(connection), models: available)
        }
    }
    private func providerPickerName(_ connection: ProviderConnection) -> String {
        let matching = connectedProviders.filter { $0.name.caseInsensitiveCompare(connection.name) == .orderedSame }
        guard matching.count > 1, let index = matching.firstIndex(where: { $0.id == connection.id }) else { return connection.name }
        return "\(connection.name) (\(index + 1))"
    }
    var currentSessionID: UUID? { current.currentSessionID }
    var sidebarSelectionID: UUID? { openingSessionID ?? currentSessionID }
    var canNavigate: Bool { !removingProvider }
    var canReorderSessions: Bool { canNavigate }
    var accountBusy: Bool { providerChange != nil || defaultsTask != nil }
    var canManageProviders: Bool { !navigating && !accountBusy && pendingProviderRemoval == nil }
    private var canStartConnection: Bool {
        !navigating && defaultsTask == nil && pendingProviderRemoval == nil &&
            (providerChange == nil || (providerChange == .browserSignIn && (provider.hasBrowserAttempt || queuedAddition != nil)))
    }
    private var addCandidates: [ProviderConnection] {
        connections.filter { $0.kind?.rawValue == $0.id && ($0.manageable || $0.account != nil) }
    }
    private var connectCandidates: [ProviderConnection] {
        connections.filter { $0.kind != nil && $0.manageable && $0.account == nil }
    }
    var addableProviders: [ProviderConnection] { canStartConnection ? addCandidates : [] }
    var connectableProviders: [ProviderConnection] { canStartConnection ? connectCandidates : [] }
    func suggestedProviderName(for connection: ProviderConnection) -> String? {
        guard let kind = connection.kind, connectedProviders.contains(where: { $0.kind == kind }) else { return nil }
        let names = Set(connections.map { $0.name.lowercased() })
        var number = 2
        while names.contains("\(kind.name) \(number)".lowercased()) { number += 1 }
        return "\(kind.name) \(number)"
    }
    var hasUnsavedChanges: Bool { conversations.contains { $0.hasUnsavedChanges } }
    var hasUnsentDrafts: Bool { conversations.contains { $0.hasUnsentDraft } }
    var hasRunningOperations: Bool {
        navigating || accountBusy || conversations.contains { $0.busy || $0.isSaving } ||
            savedSummaries.contains { conversation($0.id) == nil && $0.isRunning }
    }
    var error: String? {
        get { navigationError ?? pendingNewConversation?.error ?? current.error ?? modelRefreshError }
        set {
            navigationError = nil
            modelRefreshError = nil
            if let pendingNewConversation, pendingNewConversation.error != nil {
                pendingNewConversation.error = nil
                cancelNewConversation(pendingNewConversation)
            }
            current.error = newValue
        }
    }
    private var conversations: [ChatStore] {
        var result = openConversations + quickSessions
        if let loading, !result.contains(where: { $0 === loading }) { result.append(loading) }
        return result
    }
    private func conversation(_ id: UUID) -> ChatStore? { openConversations.first { $0.currentSessionID == id } }
    func isSessionRunning(_ id: UUID) -> Bool { conversation(id)?.busy ?? (savedSummaries.first { $0.id == id }?.isRunning == true) }
    func isSessionWaiting(_ id: UUID) -> Bool { conversation(id)?.isWaiting ?? (savedSummaries.first { $0.id == id }?.isWaiting == true) }
    func isSessionResponding(_ id: UUID) -> Bool { conversation(id).map { $0.isSending || $0.isCompacting } == true }
    func needsApproval(_ id: UUID) -> Bool {
        if let resident = conversation(id) { return resident.tools.pendingApproval != nil }
        return savedSummaries.first { $0.id == id }?.awaitingApproval == true
    }
    func needsAttention(_ id: UUID) -> Bool { conversation(id).map { $0.error != nil || $0.hasUnsavedChanges } == true }
    func showsUnreadCompletion(_ id: UUID) -> Bool {
        unreadCompletionIDs.contains(id) && !isSessionRunning(id)
    }

    private func recordCompletion(_ operationID: UUID, in id: UUID, hadBaseline: Bool) {
        guard observedCompletionIDs[id, default: []].insert(operationID).inserted,
              hadBaseline, id != currentSessionID, !detachedSessionIDs.contains(id),
              !unreadCompletionIDs.contains(id) else { return }
        unreadCompletionIDs.insert(id)
    }

    private func readCompletion(in conversation: ChatStore) {
        guard let id = conversation.currentSessionID else { return }
        if unreadCompletionIDs.contains(id) { unreadCompletionIDs.remove(id) }
        if let operationID = conversation.completedTurnID {
            recordCompletion(operationID, in: id, hadBaseline: false)
        }
    }

    private func forgetCompletions(in id: UUID) {
        if unreadCompletionIDs.contains(id) { unreadCompletionIDs.remove(id) }
        observedCompletionIDs.removeValue(forKey: id)
    }

    func send(in destination: ChatStore? = nil) {
        let target = destination ?? current
        guard canNavigate, !isDeleting(target) else { return }
        target.send()
    }
    func stop() {
        if removingProvider || (authenticating && !current.busy) { cancelConnection() }
        else { current.stop() }
    }
    private func cancelConnection() {
        queuedAddition = nil
        provider.requestConnectionCancellation()
    }
    func stopAll() {
        cancelOpening()
        for mutation in mutations { mutation.task.cancel() }
        cancelConnection()
        modelTask?.cancel()
        for item in conversations { item.cancelPendingCommands(); if item.busy { item.stop() } }
    }
    func closePresentations() { synchronization?.cancel(); synchronization = nil; for item in conversations { item.closePresentation() } }
    func startSynchronization() {
        guard synchronization == nil else { return }
        let changes = provider.api.changes
        let sleep = synchronizationSleep
        synchronization = Task { [weak self] in
            let subscription = await changes.subscribe(.catalog)
            defer { subscription.close() }
            for await signal in subscription.stream {
                var delay = 250
                repeat {
                    do {
                        try Task.checkCancellation()
                        guard let self else { return }
                        // A guarded/skipped read must not consume the invalidation.
                        // Retry only this pending catchup, never poll an idle catalog.
                        if try await !self.catchUpSharedState() {
                            try await sleep(.milliseconds(100))
                            continue
                        }
                        delay = 250
                        if case .unsupported = signal { try await sleep(.seconds(2)) }
                        else { break }
                    } catch is CancellationError { return }
                    catch {
                        guard !Task.isCancelled else { return }
                        self?.synchronizationError = error.localizedDescription
                        do { try await sleep(.milliseconds(delay)) } catch { return }
                        delay = min(delay * 2, 8_000)
                    }
                } while !Task.isCancelled
            }
        }
    }
    func refreshSharedState() async throws { _ = try await catchUpSharedState() }
    private func catchUpSharedState() async throws -> Bool {
        guard !navigating, defaultsTask == nil, !savingSystemPrompt else { return false }
        let revision = defaultsRevision
        do {
            guard try await sessions.restore() else { return false }
        } catch let error as AgentHTTPError where error.status == 409 {
            return false // The backend write has not settled; keep this catchup pending.
        }
        try Task.checkCancellation()
        guard defaultsTask == nil, revision == defaultsRevision, !savingSystemPrompt else { return false }
        let config = sessions.configuration
        restoringDefaults = true
        defaultModel = config.defaultModel ?? ""
        defaultEffort = config.settings.effort
        automaticTitles = config.automaticTitles
        systemPrompt = config.settings.systemPrompt
        defaultAutoApproveTools = config.settings.autoApprove
        defaultDisabledTools = Set(config.defaultDisabledTools)
        defaultAskTools = config.defaultAskTools.map(Set.init)
        restoringDefaults = false
        guard try await refreshCatalog() else { return false }
        guard !navigating else { return false }
        for conversation in openConversations + quickSessions { conversation.reconnectIfNeeded() }
        synchronizationError = nil
        return true
    }
    func connect(providerID: String, credential: String? = nil, displayName: String? = nil) {
        // A menu or credential sheet can outlive the status it was opened with.
        let name: String?
        if let displayName {
            guard addableProviders.contains(where: { $0.id == providerID }),
                  let validName = ProviderConnection.validDisplayName(displayName) else { return }
            name = validName
        } else {
            guard connectableProviders.contains(where: { $0.id == providerID }) else { return }
            name = nil
        }
        queuedAddition = ProviderAddition(id: providerID, credential: credential, name: name)
        if providerChange == .browserSignIn {
            // Keep one owner of the challenge, polling loop, and catalog refresh. The
            // replacement never races another task's cancellation or completion.
            provider.requestConnectionCancellation()
        } else {
            let browser = connections.first { $0.id == providerID }?.authentication == .browser
            accountOperation(browser ? .browserSignIn : .adding) { try await self.runProviderAdditions() }
        }
    }

    private func runProviderAdditions() async throws {
        defer { queuedAddition = nil }
        while let request = queuedAddition {
            queuedAddition = nil
            let candidates = request.name == nil ? connectCandidates : addCandidates
            guard let connection = candidates.first(where: { $0.id == request.id }) else { return }
            providerChange = connection.authentication == .browser ? .browserSignIn : .adding
            do {
                try await provider.connect(id: request.id, credential: request.credential, displayName: request.name)
                // Persistence can win the race with cancel. Keep that account; do not
                // reconnect its base slot or create a second named account for a retry.
                if queuedAddition?.id == request.id { return }
            } catch is BrowserSignInEnded where queuedAddition != nil {
                // Only a known terminal result permits a second mutation. Recheck the
                // provider list, not the sheet's snapshot, before dispatching it.
                try await provider.refreshConnections()
            }
        }
    }
    func renameProvider(_ id: String, displayName: String) {
        guard let name = ProviderConnection.validDisplayName(displayName),
              connections.contains(where: { $0.id == id && $0.name != name }) else { return }
        accountOperation(.renaming) { try await self.provider.rename(id: id, displayName: name) }
    }
    func disconnect(providerID: String) {
        removeProvider(providerID, stopRunning: false)
    }
    func cancelProviderRemoval() { pendingProviderRemoval = nil }
    func confirmProviderRemoval(providerID: String) {
        pendingProviderRemoval = nil
        removeProvider(providerID, stopRunning: true)
    }
    private func removeProvider(_ id: String, stopRunning: Bool) {
        accountOperation(.removing) {
            let paused = stopRunning ? self.conversations.filter { $0.pauseForProviderRemoval(id) } : []
            defer { for item in paused { item.finishProviderRemoval() } }
            // A send may still be uploading or awaiting its single acceptance receipt.
            // Keep preparation paused until it settles so it cannot dispatch after removal.
            for item in paused { await item.waitUntilIdle() }
            do { try await self.provider.disconnect(id: id, stopRunning: stopRunning) }
            catch let error as AgentHTTPError where !stopRunning && error.status == 409 && error.code == "provider_in_use" {
                // The backend checked all sessions atomically, including nonresident/iOS work.
                // No cancellation or credential write occurred. Consent is a new user action.
                self.pendingProviderRemoval = self.connections.first { $0.id == id }
            }
        }
    }
    private func accountOperation(_ change: ProviderChange, _ operation: @escaping @MainActor () async throws -> Void) {
        guard canManageProviders else { return }
        providerChange = change
        if change != .renaming {
            accountGeneration += 1
            modelTask?.cancel()
        }
        connectionError = nil
        accountTask = Task {
            defer {
                providerChange = nil; accountTask = nil
                if change != .renaming { refreshModels() }
            }
            do { try await operation() }
            catch {
                connectionError = error.localizedDescription
                if change == .renaming { try? await provider.refreshConnections() }
            }
            guard change != .renaming else { return }
            try? await provider.refreshConnections()
            models = models.filter { provider.isModelAvailable($0.id) }
            cacheModels()
            balances = [:]; cachedUsage = [:]; usageAccounts = [:]
            preferences.removeObject(forKey: Self.usageCacheKey)
            for item in conversations { applyModels(to: item) }
        }
    }
    func refreshModels() {
        guard !authenticating, hasConnectedProvider else { return }
        modelTask?.cancel()
        modelTask = Task {
            do {
                let available = try await provider.models()
                guard !Task.isCancelled else { return }
                models = available.filter { provider.isModelAvailable($0.id) }
                cacheModels()
                modelRefreshError = nil
                for item in conversations { applyModels(to: item) }
                if models.isEmpty { modelRefreshError = "Could not load models. Remove and add the provider in Settings → Providers to try again." }
            } catch {
                if !Task.isCancelled { modelRefreshError = "Could not load models. Remove and add the provider in Settings → Providers to try again." }
            }
        }
    }
    // Catalog metadata only: never persist account identities or credentials.
    // Failed refreshes leave the last successful catalog intact.
    private func cacheModels() {
        if let data = try? JSONEncoder().encode(models) {
            preferences.set(data, forKey: Self.modelCacheKey)
        }
    }
    private func applyModels(to conversation: ChatStore) {
        let needsDefault = conversation.selectedModel.isEmpty
        conversation.installModels(models)
        guard !conversation.busy else { return }
        if conversation.currentSessionID == nil { conversation.systemPrompt = systemPrompt }
        if needsDefault { conversation.selectedModel = newConversationModel; conversation.selectedEffort = effectiveDefaultEffort }
        if conversation.currentSessionID == nil, conversation.hasWorkspaceSelection { conversation.scheduleSave() }
    }
    private func matchesUsageAccount(_ providerID: String) -> Bool {
        guard let account = connectedProviders.first(where: { $0.id == providerID })?.account else { return false }
        return usageAccounts[providerID] == account
    }
    private func cacheAccountReports() {
        let cache = UsageCache(accounts: usageAccounts, usageByProvider: cachedUsage, balances: balances)
        if let data = try? JSONEncoder().encode(cache) { preferences.set(data, forKey: Self.usageCacheKey) }
    }
    func accountBalance(for providerID: String) -> [AccountBalance] {
        matchesUsageAccount(providerID) ? balances[providerID] ?? [] : []
    }
    func refreshAccountBalance(for providerID: String) async {
        guard !authenticating, let account = connectedProviders.first(where: { $0.id == providerID })?.account else { return }
        let generation = accountGeneration
        do {
            let values = try await provider.api.get("/v1/providers/\(providerID)/balance")
            guard generation == accountGeneration, !authenticating,
                  connectedProviders.first(where: { $0.id == providerID })?.account == account else { return }
            balances[providerID] = values.array.compactMap { value in
                guard let amount = value["amount"].string.flatMap({ Decimal(string: $0, locale: Locale(identifier: "en_US_POSIX")) }),
                      let currency = value["currency"].string else { return nil }
                return AccountBalance(amount: amount, currency: currency)
            }
            usageAccounts[providerID] = account
            cacheAccountReports()
        } catch { /* Keep the last report; account observations must not fail a chat. */ }
    }
    func refreshAccountUsage(for providerID: String) async {
        guard !authenticating, let account = connectedProviders.first(where: { $0.id == providerID && $0.kind == .openai })?.account else { return }
        let generation = accountGeneration
        guard let value = try? await provider.api.get("/v1/providers/\(providerID)/usage"), !Task.isCancelled,
              generation == accountGeneration, !authenticating,
              connectedProviders.first(where: { $0.id == providerID })?.account == account else { return }
        let windows = value["windows"].array.compactMap { item -> AccountUsage.Window? in
            guard let duration = item["durationSeconds"].number, let used = item["usedPercent"].number,
                  let resets = item["resetsAt"].number else { return nil }
            return .init(durationSeconds: Int(duration), usedPercent: used, resetsAt: Date(timeIntervalSince1970: resets))
        }
        if !windows.isEmpty {
            cachedUsage[providerID] = CachedAccountUsage(usage: AccountUsage(windows: windows), fetchedAt: Date(timeIntervalSince1970: (value["fetchedAt"].number ?? 0) / 1000))
            usageAccounts[providerID] = account
            cacheAccountReports()
        }
    }
    /// Window ownership never creates a second runner or restores a resident provider.
    func detachSession(_ id: UUID, present: @escaping (ChatStore) -> Void) {
        guard canNavigate, !deletingIDs.contains(id), !detachedSessionIDs.contains(id),
              sessionList.contains(where: { $0.id == id && !$0.unreadable }) else { return }
        func finish(_ conversation: ChatStore) throws {
            // Prepare the replacement before changing ownership, so failure is atomic.
            var replacement = current
            if conversation === current {
                // With no remaining resident, use the same blank placeholder as
                // deletion. Inheriting a workspace would create a phantom session.
                replacement = try openConversations.first(where: {
                    $0 !== conversation && $0.currentSessionID.map(detachedSessionIDs.contains) != true
                }) ?? makeConversation()
            }
            remember(conversation)
            detachedSessionIDs.insert(id)
            readCompletion(in: conversation)
            if conversation === current { activate(replacement) }
            present(conversation)
        }
        if openingSessionID == id { cancelOpening() }
        if let resident = conversation(id) {
            do { try finish(resident) }
            catch { navigationError = error.localizedDescription }
        } else {
            enqueue {
                guard !self.detachedSessionIDs.contains(id), self.sessionList.contains(where: { $0.id == id }) else { return }
                if let resident = self.conversation(id) { return try finish(resident) }
                let next = try self.makeConversation()
                self.loading = next
                try await next.loadSession(id)
                try Task.checkCancellation()
                if self.openingSessionID == id { self.cancelOpening() }
                try finish(self.conversation(id) ?? next)
            }
        }
    }

    /// Closing a detached window returns it without deleting or stopping its work.
    func attachSession(_ id: UUID) {
        guard detachedSessionIDs.remove(id) != nil else { return }
        if canNavigate, !deletingIDs.contains(id), let resident = conversation(id) {
            beginSelection()
            activate(resident)
        }
    }

    func openSession(_ id: UUID, onOpened: @escaping @MainActor () -> Void = {}) {
        guard canNavigate, !deletingIDs.contains(id), !detachedSessionIDs.contains(id) else { return }
        beginSelection()
        if let existing = conversation(id) {
            existing.reconnectIfNeeded()
            activate(existing) // No snapshot I/O or provider restoration on the resident path.
            onOpened()
            return
        }
        openingSessionID = id
        openingTask = Task {
            do {
                try Task.checkCancellation()
                let next = try makeConversation()
                try await next.loadSession(id)
                try Task.checkCancellation()
                activate(conversation(id) ?? next)
                openingSessionID = nil
                openingTask = nil
                onOpened()
            } catch {
                guard !Task.isCancelled else { return }
                openingSessionID = nil
                openingTask = nil
                navigationError = error.localizedDescription
            }
        }
    }

    func waitForNavigation() async {
        let pending = mutations.last?.task
        await openingTask?.value
        await pending?.value
    }
    func canRequestFork(_ source: ChatStore) -> Bool {
        canNavigate && !isDeleting(source) && source.canRequestFork && hasConversation(source) && openConversations.contains { $0 === source }
    }
    func canForkConversation(_ source: ChatStore) -> Bool {
        canNavigate && !isDeleting(source) && source.canFork && hasConversation(source) && openConversations.contains { $0 === source }
    }

    func forkConversation(_ source: ChatStore,
                          onOpened: @escaping @MainActor () -> Void = {},
                          onFailure: (@MainActor (String) -> Void)? = nil) {
        guard canForkConversation(source) else { return }
        let commandDraft = source.composerDraft
        let sourceID = source.currentSessionID
        beginSelection()
        let request = selectionRequest
        enqueue(reportingTo: source, onSuccess: onOpened, onFailure: onFailure) {
            guard source.currentSessionID == sourceID, self.openConversations.contains(where: { $0 === source }) else {
                throw CancellationError()
            }
            let next = try self.makeConversation()
            self.loading = next
            try await next.copyConversation(from: source)
            try Task.checkCancellation()
            self.remember(next)
            try await self.checkpoint(next, forkedFrom: sourceID)
            try Task.checkCancellation()
            if source.composerDraft == commandDraft, let command = commandDraft.command,
               command.page == .fork || (command.page == nil && ComposerCommand.Page.fork.matches(command.query)) {
                source.draft = ""
            }
            guard self.selectionRequest == request, let id = next.currentSessionID,
                  !self.detachedSessionIDs.contains(id) else { throw CancellationError() }
            self.activate(next)
        }
    }

    enum SessionStart {
        case chooseWorkspace, withoutWorkspace
    }

    func newConversation(_ start: SessionStart = .chooseWorkspace, onCreated: @escaping @MainActor () -> Void = {}) {
        guard canNavigate else { return }
        // A picker already presented in the main window owns its sheet. Once
        // submitted, its save is independent of subsequent creation requests.
        if case .chooseWorkspace = start, let pendingNewConversation,
           !pendingNewConversation.needsInitialWorkspaceSelection, !isQueued(pendingNewConversation),
           pendingNewConversation.error == nil { return }
        beginSelection()
        do {
            let next = try makeConversation()
            let checkpoint = next.didCheckpoint
            next.didCheckpoint = { [weak self, weak next] in
                guard let self, let next else { return }
                // Only the first confirmed save after workspace selection is creation,
                // not activation or a catalog refresh.
                if next.currentSessionID != nil {
                    next.didCheckpoint = checkpoint
                    // Only a confirmed creation may replace the visible conversation.
                    // Explicit navigation while it was pending takes precedence.
                    if self.pendingNewConversation === next { self.activate(next) }
                    onCreated()
                }
                try await checkpoint?()
            }
            if case .chooseWorkspace = start { next.requestInitialWorkspaceSelection() }
            pendingNewConversation = next
            remember(next)
            if case .withoutWorkspace = start { configureWorkspace(nil, in: next) }
        } catch { navigationError = error.localizedDescription }
    }

    func cancelNewConversation(_ conversation: ChatStore) {
        guard pendingNewConversation === conversation else { return }
        pendingNewConversation = nil
        // Never discard a request in flight or an uncertain save.
        if !isQueued(conversation), !conversation.hasWorkspaceSelection,
           !conversation.isSaving, !conversation.hasUnsentDraft {
            conversation.closePresentation()
            openConversations.removeAll { $0 === conversation }
        }
    }

    /// Evict least recently visited idle sessions; runners and unsaved input never
    /// depend on the cache limit. Saved conversations remain in the sidebar.
    private func trimConversations() {
        for conversation in openConversations {
            guard openConversations.count > residentLimit else { break }
            guard conversation !== current, conversation !== pendingNewConversation, conversation !== loading,
                  !isQueued(conversation), !isDeleting(conversation),
                  conversation.currentSessionID.map(detachedSessionIDs.contains) != true,
                  !conversation.busy, !conversation.isSaving,
                  !conversation.hasUnsentDraft, !conversation.hasUnsavedChanges else { continue }
            conversation.closePresentation()
            openConversations.removeAll { $0 === conversation }
        }
    }

    // The helper requires a nonblank ID to save a session, but cannot route an empty model segment.
    private static let unconfiguredModelID = "exec-unconfigured/"

    func selectWorkspace(_ url: URL, in destination: ChatStore? = nil) {
        let target = destination ?? pendingNewConversation ?? current
        if target.currentSessionID != nil {
            guard canNavigate, !isDeleting(target), (openConversations + quickSessions).contains(where: { $0 === target }) else { return }
            do { target.changeWorkspace(try Workspace.load(url)) }
            catch { target.error = error.localizedDescription }
        } else {
            configureWorkspace(url, in: target)
        }
    }

    private func configureWorkspace(_ url: URL?, in destination: ChatStore) {
        guard canNavigate, destination.canSelectWorkspace, !isQueued(destination),
              openConversations.contains(where: { $0 === destination }) else { return }
        enqueue(reportingTo: destination) {
            var workspace: Workspace?
            if let url {
                let loading = Task.detached(priority: .userInitiated) { try Workspace.load(url) }
                workspace = try await withTaskCancellationHandler {
                    try await loading.value
                } onCancel: { loading.cancel() }
            }
            await destination.waitForPendingSave()
            try Task.checkCancellation()
            try destination.setInitialWorkspace(workspace)
            if destination.selectedModel.isEmpty {
                let model = self.newConversationModel
                destination.selectedModel = model.isEmpty ? Self.unconfiguredModelID : model
                destination.selectedEffort = self.effectiveDefaultEffort
            }
            try await destination.saveIfIdle()
            try await self.refreshCatalog()
            try await self.selectCurrent()
        }
    }

    func moveSession(_ id: UUID, before nextID: UUID?) {
        let ids = sessionList.map(\.id)
        guard let source = ids.firstIndex(of: id), nextID != id else { return }
        let destination = nextID.flatMap { ids.firstIndex(of: $0) } ?? ids.count
        moveSessions(from: IndexSet(integer: source), to: destination)
    }

    /// List offsets refer only to visible rows, not conversations in other windows.
    func moveSidebarSessions(from offsets: IndexSet, to destination: Int) {
        let visible = sidebarSessions.map(\.id)
        guard !offsets.isEmpty, offsets.allSatisfy({ visible.indices.contains($0) }),
              (0...visible.count).contains(destination) else { return }
        let ids = sessionList.map(\.id)
        let moving = Set(offsets.map { visible[$0] })
        let sources = IndexSet(ids.indices.filter { moving.contains(ids[$0]) })
        let target = destination < visible.count ? ids.firstIndex(of: visible[destination])! : ids.count
        moveSessions(from: sources, to: target)
    }

    func moveSessions(from offsets: IndexSet, to destination: Int) {
        let ids = sessionList.map(\.id)
        guard canReorderSessions, !offsets.isEmpty,
              offsets.allSatisfy({ ids.indices.contains($0) }),
              (0...ids.count).contains(destination) else { return }
        let moving = offsets.map { ids[$0] }
        var reordered = ids.enumerated().filter { !offsets.contains($0.offset) }.map(\.element)
        reordered.insert(contentsOf: moving, at: destination - offsets.filter { $0 < destination }.count)
        guard reordered != ids else { return }
        // Publish synchronously in the native drop transaction. Persistence must
        // not determine when the list commits its drag animation.
        persistSidebarOrder(reordered, ids: ids)
    }

    func saveSidebar(_ folders: [Folder], order: [UUID]) {
        guard canReorderSessions else { return }
        let ids = sessionList.map(\.id)
        let visible = Set(sidebarSessions.map(\.id))
        let standalone = order.filter(visible.contains)
        let movable = Set(standalone)
        var sequence = standalone.makeIterator()
        let reordered = ids.map { movable.contains($0) ? sequence.next()! : $0 }
        let previous = organizer.folders
        organizer.install(folders, order: order)
        let records = folders.map(\.record)
        guard records != previous.map(\.record) || reordered != ids else {
            organizer.rememberLayout()
            return
        }
        persistSidebarOrder(reordered, ids: ids, folders: records)
    }

    private func persistSidebarOrder(_ reordered: [UUID], ids: [UUID], folders: [AgentSessionFolder]? = nil) {
        pendingSidebarOrder = reordered
        sidebarRevision += 1
        let revision = sidebarRevision
        enqueue(cleanup: {
            guard revision == self.sidebarRevision else { return }
            self.organizer.restore(self.sessions.configuration.folders, reconcileOrder: true)
            self.pendingSidebarOrder = nil
        }) {
            // A visible draft may not have a snapshot yet. Save it before making
            // its position durable, without interrupting any running conversation.
            for id in ids where !self.savedSummaries.contains(where: { $0.id == id }) {
                if let conversation = self.conversation(id) {
                    await conversation.waitForPendingSave()
                    try Task.checkCancellation()
                    try await conversation.saveIfIdle(force: true)
                }
            }
            try Task.checkCancellation()
            try await self.sessions.update { config in
                // Earlier queued creations and deletions may have changed the
                // catalog since the drop. Only reorder IDs seen by this drag.
                let visible = Set(self.sessionList.map(\.id))
                let original = Set(ids)
                if reordered != ids {
                    config.order = config.order.filter { !original.contains($0) } + reordered.filter(visible.contains)
                }
                if var folders {
                    for i in folders.indices {
                        let members = config.folders.first { $0.id == folders[i].id }?.sessions ?? []
                        folders[i].sessions = members.filter { !original.contains($0) } + folders[i].sessions.filter(visible.contains)
                    }
                    config.folders = folders
                }
            }
            if folders != nil, revision == self.sidebarRevision { self.organizer.rememberLayout() }
            try await self.refreshCatalog()
        }
    }

    func canRenameSession(_ id: UUID) -> Bool {
        canNavigate && !deletingIDs.contains(id) && sessionList.contains { $0.id == id && !$0.unreadable }
    }

    func renameSession(_ id: UUID, title: String) {
        guard canRenameSession(id) else { return }
        enqueue {
            // Persist an unsaved idle draft/workspace session before changing its metadata.
            // Running sessions already exist in Rust; saveIfIdle leaves their runner
            // and queued configuration untouched while the title is checkpointed there.
            if let conversation = self.conversation(id) {
                await conversation.waitForPendingSave()
                try Task.checkCancellation()
                try await conversation.saveIfIdle(force: true)
            }
            try await self.sessions.rename(id: id, title: title)
            try await self.refreshCatalog()
        }
    }

    func isDeleting(_ conversation: ChatStore) -> Bool {
        conversation.deletionPending || conversation.currentSessionID.map(deletingIDs.contains) == true
    }

    func canDeleteSession(_ id: UUID) -> Bool {
        canNavigate && !deletingIDs.contains(id) && sessionList.contains { $0.id == id }
    }

    /// Only the target's own composer text counts, never a subagent's draft.
    func needsDraftDeletionConfirmation(for id: UUID) -> Bool {
        guard let target = conversation(id), !target.isSubagent else { return false }
        return target.draft.count > 15
    }

    func deleteSession(_ id: UUID) {
        guard canDeleteSession(id) else { return }
        let wasDetached = detachedSessionIDs.contains(id)
        // Match the backend cascade, including nonresident grandchildren, even when
        // the successful deletion is followed by a failed catalog refresh.
        let byParent = Dictionary(grouping: sessionList, by: { $0.parent?.sessionId })
        var family = Set<UUID>(), remaining = [id]
        while let next = remaining.popLast() {
            guard family.insert(next).inserted else { continue }
            remaining.append(contentsOf: (byParent[next] ?? []).map(\.id))
        }
        guard family.isDisjoint(with: deletingIDs) else { return }
        deletingIDs.formUnion(family)
        if let openingSessionID, family.contains(openingSessionID) { cancelOpening() }
        enqueue(reportingTo: wasDetached ? conversation(id) : nil, cleanup: {
            self.deletingIDs.subtract(family)
        }) {
            guard let target = self.sessionList.first(where: { $0.id == id }) else { return }
            // Resolve the neighbor after earlier deletions, not at click time.
            let parentID = target.parent?.sessionId
            let nextID = parentID ?? self.sidebarTree.selectionAfterDeleting(id)
            let deleting = self.openConversations.filter { $0.currentSessionID.map(family.contains) == true }
            for conversation in deleting { await conversation.waitForPendingSave() }
            try Task.checkCancellation()
            // Cascading deletion closes every family member's stream. Pause all
            // resident presentations, then reconcile against the confirmed catalog.
            for conversation in deleting { conversation.beginDeletion() }
            defer {
                for conversation in deleting where self.openConversations.contains(where: { $0 === conversation }) {
                    conversation.resumeAfterFailedDeletion()
                }
            }
            var failure: Error?
            do {
                try await self.sessions.delete(id: id)
            } catch { failure = error }
            try await self.refreshCatalog()
            let removed = family.subtracting(self.savedSummaries.map(\.id))
            let currentRemoved = self.currentSessionID.map(removed.contains) == true
            self.detachedSessionIDs.subtract(removed)
            for conversation in deleting where conversation.currentSessionID.map(removed.contains) == true {
                conversation.closePresentation()
            }
            self.openConversations.removeAll { $0.currentSessionID.map(removed.contains) == true }
            self.sidebarOrder.removeAll { removed.contains($0) }
            if currentRemoved {
                // A partial cascade can remove the selected child but retain its
                // parent. Keep that parent selected so the failure stays inspectable.
                let destinationID = removed.contains(id) ? nextID : id
                try await self.replaceDeletedSelection(with: !wasDetached || parentID != nil ? destinationID : nil)
            }
            if let failure { throw failure }
            try await self.refreshCatalog()
            try await self.selectCurrent()
        }
    }

    private func replaceDeletedSelection(with id: UUID?) async throws {
        if let id, !detachedSessionIDs.contains(id), openingSessionID == nil {
            if let resident = conversation(id) { return activate(resident) }
            let removed = current
            do {
                let next = try makeConversation()
                loading = next
                try await next.loadSession(id)
                try Task.checkCancellation()
                guard current === removed else { return }
                if openingSessionID == nil { return activate(next) }
            } catch {
                if current === removed { activate(try makeConversation()) }
                throw error
            }
        }
        activate(try makeConversation())
    }

    // Quick sessions share providers and quit handling, but are never selectable,
    // registered in sidebar order, or evicted by normal catalog reconciliation.
    func newQuickSession(workspace: URL?, draft: String) throws -> ChatStore {
        let session = try makeConversation(temporary: true)
        try session.setInitialWorkspace(workspace.map { try Workspace.load($0) })
        if session.selectedModel.isEmpty { session.selectedModel = Self.unconfiguredModelID }
        session.draft = draft
        quickSessions.append(session)
        session.scheduleSave()
        return session
    }

    func newInvestigation(from source: ChatStore, quote: String, query: String) async throws -> ChatStore {
        let session = try makeConversation(temporary: true)
        try await session.copyConversation(from: source, investigation: (quote, query))
        quickSessions.append(session)
        return session
    }

    func continueQuickSession(_ session: ChatStore, forkedFrom sourceID: UUID? = nil, onOpened: @escaping @MainActor () -> Void,
                              onFailure: @escaping @MainActor (String) -> Void) {
        if removingProvider, let pending = accountTask {
            Task {
                await pending.value
                self.continueQuickSession(session, forkedFrom: sourceID, onOpened: onOpened, onFailure: onFailure)
            }
            return
        }
        guard quickSessions.contains(where: { $0 === session }) else {
            onFailure("The Quick Session is no longer available.")
            return
        }
        beginSelection()
        let request = selectionRequest
        enqueue(reportingTo: session, onSuccess: onOpened, onFailure: onFailure) {
            try await session.promoteQuickSession()
            // Transfer the existing store, including rich drafts, uploads and local attachments.
            self.quickSessions.removeAll { $0 === session }
            self.observe(session)
            if self.selectionRequest == request { self.activate(session) }
            else { self.remember(session) }
            // The promotion is already durable. A catalog failure must not undo the transfer.
            do { try await self.checkpoint(session, forkedFrom: sourceID) }
            catch { session.error = error.localizedDescription }
        }
    }

    func discardInvestigation(_ session: ChatStore) {
        Task {
            do { try await discardQuickSession(session) }
            catch {
                // Unlike a Quick Assist window, a dismissed popup cannot retry deletion.
                session.closePresentation()
                quickSessions.removeAll { $0 === session }
            }
        }
    }

    func discardQuickSession(_ session: ChatStore) async throws {
        guard !session.deletionPending, quickSessions.contains(where: { $0 === session }) else { return }
        session.beginDeletion()
        await session.waitForPendingSave()
        if let id = session.currentSessionID {
            do { try await sessions.discardTemporary(id: id) }
            catch {
                session.resumeAfterFailedDeletion()
                throw error
            }
        }
        session.closePresentation()
        quickSessions.removeAll { $0 === session }
    }

    private func makeConversation(temporary: Bool = false) throws -> ChatStore {
        let conversation = ChatStore(provider: provider, defaultAutoApproveTools: defaultAutoApproveTools,
                                     disabledTools: defaultDisabledTools, askTools: defaultAskTools, isTemporary: temporary)
        conversation.installModels(models)
        conversation.selectedModel = newConversationModel
        conversation.selectedEffort = effectiveDefaultEffort
        conversation.systemPrompt = systemPrompt
        if !temporary { observe(conversation) }
        return conversation
    }
    private func observe(_ conversation: ChatStore) {
        conversation.confirmPresence = { [weak self, weak conversation] in
            guard let self, let conversation else { return .present }
            guard try await self.refreshCatalog() else { return .superseded }
            // A local save/cancel can temporarily prevent resident removal.
            // The confirmed catalog still distinguishes absence from a failed read.
            return self.savedSummaries.contains { $0.id == conversation.currentSessionID } ? .present : .removed
        }
        conversation.didCheckpoint = { [weak self, weak conversation] in
            guard let self, let conversation else { return }
            try await self.checkpoint(conversation)
        }
        conversation.didObserveCompletion = { [weak self, weak conversation] operationID, hadSnapshot in
            guard let self, let conversation, let id = conversation.currentSessionID,
                  self.openConversations.contains(where: { $0 === conversation }) else { return }
            // An in-flight cold open is not a visit; only activation can mark it read.
            self.recordCompletion(operationID, in: id, hadBaseline: hadSnapshot)
        }
        conversation.didFinish = { [weak self, weak conversation] in
            guard let self, let conversation else { return }
            self.applyModels(to: conversation)
            self.trimConversations()
        }
    }
    private func checkpoint(_ conversation: ChatStore, forkedFrom sourceID: UUID? = nil) async throws {
        // A catalog refresh can discover a fork before its creation request returns.
        if let id = conversation.currentSessionID,
           sourceID != nil || !savedSummaries.contains(where: { $0.id == id }),
           registeringIDs.insert(id).inserted {
            defer { registeringIDs.remove(id) }
            sidebarOrder.removeAll { $0 == id }
            sidebarOrder.insert(id, at: 0)
            try await sessions.update { config in
                config.order.removeAll { $0 == id }
                config.order.insert(id, at: 0)
                if let sourceID, let index = config.folders.firstIndex(where: { $0.sessions.contains(sourceID) }) {
                    config.folders[index].sessions.insert(id, at: 0)
                }
            }
        }
        try await refreshCatalog()
        if conversation === current { persistSelection() }
    }

    private func remember(_ conversation: ChatStore) {
        if !openConversations.contains(where: { $0 === conversation }) { openConversations.append(conversation) }
        if let id = conversation.currentSessionID, !sidebarOrder.contains(id),
           !savedSummaries.contains(where: { $0.id == id }) {
            sidebarOrder.insert(id, at: 0)
        }
    }

    private func activate(_ conversation: ChatStore) {
        let previous = current
        if pendingNewConversation === conversation { pendingNewConversation = nil }
        if previous !== conversation, previous.currentSessionID == nil, previous.hasUnsentDraft {
            previous.scheduleSave(force: true)
            Task {
                await previous.waitUntilIdle()
                await previous.waitForPendingSave()
                do {
                    guard previous.currentSessionID != nil else { throw ExecError(previous.error ?? "Choose a workspace and model before leaving this draft.") }
                } catch {
                    previous.error = error.localizedDescription
                    // A failed/uncertain create is not retried or allowed to hide the draft.
                    if self.current === conversation { self.current = previous; self.persistSelection() }
                    self.navigationError = error.localizedDescription
                }
            }
        }
        applyModels(to: conversation)
        remember(conversation)
        current = conversation
        readCompletion(in: conversation)
        openConversations.removeAll { $0 === conversation }
        openConversations.append(conversation) // Oldest visit first, most recent last.
        // An untouched blank isn't an open document.
        openConversations.removeAll { conversation in
            conversation !== current && conversation !== pendingNewConversation && !isQueued(conversation) &&
            conversation.summary == nil && !conversation.busy && !conversation.isSaving &&
            !conversation.hasUnsentDraft && !conversation.hasUnsavedChanges && conversation.error == nil &&
            !savedSummaries.contains(where: { $0.id == conversation.currentSessionID })
        }
        trimConversations()
        persistSelection()
    }

    // A newer selection supersedes presentation, never a durable mutation.
    private func beginSelection() {
        selectionRequest += 1
        cancelOpening()
        if let pendingNewConversation { cancelNewConversation(pendingNewConversation) }
        navigationError = nil
    }

    private func cancelOpening() {
        openingTask?.cancel()
        openingTask = nil
        openingSessionID = nil
    }

    private func persistSelection() { sessions.select(currentSessionID) }

    @discardableResult private func refreshCatalog() async throws -> Bool {
        catalogRequest += 1
        let request = catalogRequest
        // Only presentations that existed when this read began can be removed.
        // A create/load that finishes in flight must survive an older catalog.
        let observedResidents = Dictionary(uniqueKeysWithValues: openConversations.compactMap { conversation -> (UUID, UUID)? in
            guard let id = conversation.currentSessionID, !registeringIDs.contains(id) else { return nil }
            return (conversation.id, id)
        })
        let summaries = try await sessions.list()
        guard request == catalogRequest else { return false }
        applyCatalog(summaries, observedResidentIDs: Set(observedResidents.values))
        try reconcileMissingResidents(observedResidents)
        return true
    }

    private func reconcileMissingResidents(_ observedResidents: [UUID: UUID]) throws {
        let persisted = Set(savedSummaries.map(\.id))
        var removedCurrent = false
        var parentID: UUID?
        for conversation in openConversations {
            guard let id = conversation.currentSessionID, observedResidents[conversation.id] == id,
                  !persisted.contains(id), !registeringIDs.contains(id) else { continue }
            let parent = conversation.summary?.parent?.sessionId
            guard conversation.markDeletedRemotely(), !conversation.hasUnsentDraft else { continue }
            if current === conversation { removedCurrent = true; parentID = parent }
            detachedSessionIDs.remove(id)
            openConversations.removeAll { $0 === conversation }
            sidebarOrder.removeAll { $0 == id }
        }
        guard removedCurrent else { return }
        if let parentID, !detachedSessionIDs.contains(parentID), let parent = conversation(parentID) {
            activate(parent)
        } else {
            // Never retain a removed selection or borrow a detached parent's
            // presentation. The child's observer may be cancelled by reconciliation.
            let fallback = try makeConversation()
            activate(fallback)
            guard let parentID, !detachedSessionIDs.contains(parentID),
                  savedSummaries.contains(where: { $0.id == parentID && !$0.unreadable }) else { return }
            if openingSessionID == nil && pendingNewConversation == nil { openSession(parentID) }
        }
    }

    private func applyCatalog(_ summaries: [SessionSummary], observedResidentIDs: Set<UUID>) {
        let persisted = Set(summaries.map(\.id))
        let resident = Set(conversations.compactMap(\.currentSessionID))
        let missing = observedResidentIDs.union(savedSummaries.map(\.id)).subtracting(persisted)
        // Includes nonresident sessions removed remotely or by a partial cascade.
        for id in missing where !registeringIDs.contains(id) {
            forgetCompletions(in: id)
        }
        let known = observedResidentIDs.union(savedSummaries.lazy.filter { !$0.unreadable }.map(\.id))
        for summary in summaries {
            if let operationID = summary.completedTurnID {
                recordCompletion(operationID, in: summary.id, hadBaseline: known.contains(summary.id))
            }
        }
        // New unsaved sessions retain their creation position until their
        // first checkpoint. Resident LRU ordering is unrelated to the sidebar.
        let pending = sidebarOrder.filter {
            resident.contains($0) && (!persisted.contains($0) || registeringIDs.contains($0))
        }
        sidebarOrder = pending + summaries.map(\.id).filter { !pending.contains($0) }
        let previous = savedSummaries
        savedSummaries = summaries
        if pendingSidebarOrder == nil { organizer.restore(sessions.configuration.folders) }
        didApplyCatalog?(previous, summaries)
    }

    private func selectCurrent() async throws {
        // Only foreground actions select a session; background saves never steal it on restart.
        let selected = savedSummaries.contains(where: { $0.id == currentSessionID }) ? currentSessionID : nil
        sessions.select(selected)
    }

    private func isQueued(_ conversation: ChatStore) -> Bool {
        mutations.contains { $0.target === conversation }
    }

    // Serialize catalog changes, not reads or chat commands. Keep each target
    // resident until its operation finishes, even if the user switches chats.
    private func enqueue(reportingTo destination: ChatStore? = nil,
                         onSuccess: @escaping @MainActor () -> Void = {},
                         onFailure: (@MainActor (String) -> Void)? = nil,
                         cleanup: @escaping @MainActor () -> Void = {},
                         _ operation: @escaping @MainActor () async throws -> Void) {
        navigationError = nil
        let previous = mutations.last?.task
        let task = Task {
            await previous?.value
            var succeeded = false
            do {
                try Task.checkCancellation()
                try await operation()
                succeeded = true
            } catch is CancellationError {} catch {
                if let onFailure { onFailure(error.localizedDescription) }
                else if let destination { destination.error = error.localizedDescription }
                else { navigationError = error.localizedDescription }
            }
            cleanup()
            loading = nil
            mutations.removeFirst()
            trimConversations()
            if succeeded && !Task.isCancelled { onSuccess() }
        }
        mutations.append((task, destination))
    }
}
