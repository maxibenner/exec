import SwiftUI
import UIKit
import ExecRemote
import ExecTranscript

/// UIKit is confined to this adapter; store tests inject grants and expiration.
@MainActor private struct ApplicationSendBackgroundTime: SendBackgroundTime {
    func begin(expiration: @escaping @MainActor @Sendable () -> Void) -> (() -> Void)? {
        let application = UIApplication.shared
        let identifier = application.beginBackgroundTask(withName: "Send message") {
            MainActor.assumeIsolated { expiration() }
        }
        guard identifier != .invalid else { return nil }
        return { application.endBackgroundTask(identifier) }
    }
}

@main struct ExecRemoteApp: App {
    private let preferences: UserDefaults = {
        #if DEBUG && targetEnvironment(simulator)
        if RemoteUIFixture.enabled { return RemoteUIFixture.preferences }
        #endif
        return .standard
    }()
    @State private var workspace: HostWorkspace = {
        #if DEBUG && targetEnvironment(simulator)
        if RemoteUIFixture.enabled { return RemoteUIFixture.makeWorkspace() }
        #endif
        return HostWorkspace(makeStore: { record, saveHost in
            RemoteStore(backgroundTime: ApplicationSendBackgroundTime(),
                        clientLabel: { UserDefaults.standard.string(forKey: ClientLabel.key) },
                        loadHost: { record.credential }, saveHost: saveHost, hostIsActive: false)
        })
    }()
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        WindowGroup {
            let store = workspace.activeStore
            // Navigation, drafts in sheets, and their dismissals belong to this store.
            RootView(store: store, workspace: workspace)
                .id(ObjectIdentifier(store))
                .background { HostConnectionOverlay(isVisible: store.showsConnectionFailure) }
                .defaultAppStorage(preferences)
                .onChange(of: phase, initial: true) { _, phase in
                    switch phase {
                    case .active: workspace.sceneChanged(.active)
                    case .inactive: workspace.sceneChanged(.inactive)
                    case .background: workspace.sceneChanged(.background)
                    @unknown default: break
                    }
                }
        }
    }
}

struct RootView: View {
    @Bindable var store: RemoteStore
    let workspace: HostWorkspace
    @State private var pairingMethod: PairingMethod?
    @State private var creating = false
    @State private var createdSession: String?
    @State private var pendingHostAction: SettingsHostAction?
    @State private var sessionToDelete: String?

    private var isConfirmingDeletion: Binding<Bool> {
        Binding(get: { sessionToDelete != nil }, set: { if !$0 { sessionToDelete = nil } })
    }

    private var canChangeHost: Bool { workspace.activeStore === store && workspace.canChangeHost }
    private var selectedHost: SavedHost? {
        guard let id = workspace.selectedHostID else { return nil }
        return workspace.savedHosts.first { $0.id == id }
    }

    var body: some View {
        NavigationStack {
            Group {
                if store.host == nil { pairing }
                else {
                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        List {
                            ForEach(RemoteSessionListDay.group(store.conversations)) { group in
                                Section {
                                    ForEach(group.families) { family in
                                        sessionRow(family)
                                    }
                                } header: {
                                    Text(group.day.title(now: context.date))
                                        .font(.title3.bold())
                                        .foregroundStyle(Color(uiColor: .label))
                                        .textCase(nil)
                                        .padding(.vertical, 8)
                                }
                            }
                        }
                        .listStyle(.insetGrouped)
                        .accessibilityIdentifier("session-list")
                        .scrollContentBackground(.hidden)
                        .background(Color(uiColor: .systemGroupedBackground))
                        .refreshable { await store.poll() }
                        .alert("Delete Session?", isPresented: isConfirmingDeletion, presenting: sessionToDelete) { id in
                            Button("Cancel", role: .cancel) {}
                            Button("Delete", role: .destructive) {
                                Task { await store.deleteConversation(id) }
                            }
                        } message: { _ in
                            Text("This stops any running work and permanently deletes the session.")
                        }
                        .overlay {
                            if store.conversations.isEmpty {
                                if store.isLoadingConversations {
                                    ProgressView()
                                } else if store.hasLoadedConversations {
                                    VStack(spacing: 12) {
                                        Image(systemName: "bubble.left.and.bubble.right")
                                            .font(.system(size: 32))
                                            .accessibilityHidden(true)
                                        Text("No Sessions")
                                            .font(.subheadline)
                                    }
                                    .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle(selectedHost?.name ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let selectedHost {
                    ToolbarItem(placement: .principal) {
                        hostPicker(for: selectedHost)
                    }
                    HostConnectionTitleSpace()
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if store.host != nil {
                    SessionControls(settings: store.showSettings, create: { creating = true })
                        .padding(.horizontal, 20)
                        .padding(.vertical, 8)
                }
            }
            .background(Color(uiColor: store.host == nil ? .systemBackground : .systemGroupedBackground))
            .overlay(alignment: .bottom) {
                if !store.settings.isPresented && !creating && pairingMethod == nil {
                    SessionNotice(message: Binding(get: { store.visibleError }, set: { store.error = $0 })).padding(.bottom, 72)
                }
            }
            .navigationDestination(item: $store.selected) { id in
                ConversationScreen(store: store, conversationID: id)
                    .id(id)
            }
            .sheet(isPresented: $store.settings.isPresented, onDismiss: settingsDidDismiss) {
                SharedSettingsScreen(store: store, workspace: workspace) { action in
                    guard canChangeHost else { return }
                    if case .forget(let id) = action, id != workspace.selectedHostID {
                        Task { await workspace.forgetHost(id) }
                    } else {
                        pendingHostAction = action
                        store.settings.dismiss()
                    }
                }
            }
            .sheet(isPresented: $creating, onDismiss: {
                guard let id = createdSession else { return }
                createdSession = nil
                if workspace.activeStore === store { store.selected = id }
            }) {
                NewChatScreen(store: store) { createdSession = $0 }
            }
        }
    }

    private func hostPicker(for selectedHost: SavedHost) -> some View {
        Menu {
            Picker("Host", selection: Binding(
                get: { workspace.selectedHostID ?? selectedHost.id },
                set: { id in
                    Task {
                        guard canChangeHost, id != workspace.selectedHostID else { return }
                        await workspace.selectHost(id)
                    }
                }
            )) {
                ForEach(workspace.savedHosts, id: \.id) { host in
                    Text(host.name).tag(host.id)
                }
            }
            .pickerStyle(.inline)
        } label: {
            // A single text label keeps the name and chevron in the same menu animation.
            let chevron = Text(Image(systemName: "chevron.down"))
                .font(.caption2.weight(.semibold))
                .baselineOffset(2.5)
            Text("\(Text(verbatim: selectedHost.name)) \(chevron)")
                .font(.headline)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .tint(.primary)
        .disabled(!canChangeHost)
        .accessibilityLabel("Switch Host")
        .accessibilityValue(selectedHost.name)
        .accessibilityIdentifier("host-picker")
    }

    private func settingsDidDismiss() {
        store.settings.didDismiss()
        guard let action = pendingHostAction else { return }
        pendingHostAction = nil
        guard canChangeHost else { return }
        switch action {
        case .pair(let invitation): Task { if canChangeHost { await workspace.pair(invitation) } }
        case .select(let id): Task { if canChangeHost { await workspace.selectHost(id) } }
        case .forget(let id): Task { if canChangeHost { await workspace.forgetHost(id) } }
        }
    }

    private func sessionRow(_ family: RemoteSessionListDay.Family) -> some View {
        let row = family.parent
        let conversation = row.conversation
        let title = conversation["metadata"]["title"].string ?? conversation["title"].string ?? "New Session"
        let workspace = conversation["workspace"].string.map { URL(fileURLWithPath: $0).lastPathComponent } ?? ""
        let date = RemoteSessionDay.activityDate(conversation)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .center, spacing: 12) {
                Text(title)
                    .font(row.isSubagent ? .subheadline : .headline)
                    .foregroundStyle(row.isSubagent ? .secondary : .primary)
                    .lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityHidden(true)
                if !row.isSubagent {
                    Group {
                        if RemoteMessageSubmission.isActive(conversation) {
                            ProgressView().controlSize(.small)
                                .tint(Color(uiColor: .secondaryLabel))
                                .accessibilityLabel("Active")
                                .accessibilityIdentifier("session-active-\(conversation.id)")
                        } else {
                            Color.clear.accessibilityHidden(true)
                        }
                    }
                    .frame(width: 16, height: 20)
                }
            }
            .allowsHitTesting(false)
            ForEach(family.children) { child in
                Button { store.selected = child.id } label: {
                    Text(child.conversation["metadata"]["title"].string ?? "Sub-agent")
                        .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 3).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(child.conversation["unreadable"].bool)
                .accessibilityIdentifier("session-\(child.id)")
            }
            if !row.isSubagent {
                HStack(spacing: 8) {
                    Text(workspace).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 8)
                    Text(date, format: .dateTime.hour().minute()).fixedSize()
                }
                .font(.subheadline).foregroundStyle(.secondary)
                .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .padding(.vertical, row.isSubagent ? 2 : 6)
        .background {
            // Child buttons sit above this full-card target; all other content opens the parent.
            Button { store.selected = conversation.id } label: {
                Color.clear.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityValue(row.isSubagent ? "" : "\(workspace), \(date.formatted(date: .omitted, time: .shortened))")
            .accessibilityIdentifier("session-\(conversation.id)")
            .disabled(conversation["unreadable"].bool)
        }
        .accessibilityElement(children: .contain)
        .listRowSeparator(.hidden)
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            if !row.isSubagent {
                // A destructive swipe role would animate the row away before confirmation.
                Button("Delete", systemImage: "trash") {
                    guard store.canDeleteConversation(conversation) else { return }
                    sessionToDelete = conversation.id
                }
                .disabled(!store.canDeleteConversation(conversation))
                .tint(.red)
            }
        }
    }

    private var pairing: some View {
        ViewThatFits(in: .vertical) {
            pairingContent
            ScrollView { pairingContent }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .modifier(PairingPresentation(method: $pairingMethod, canPair: canChangeHost) { invitation in
            Task { if canChangeHost { await workspace.pair(invitation) } }
        })
    }

    private var pairingContent: some View {
        VStack(spacing: 16) {
            Image(systemName: "qrcode.viewfinder")
                .font(.system(size: 48, weight: .light))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("Pair Device")
                .font(.headline)
            Text("Create a pairing invitation on your host in Exec → Settings → Remote Access.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            VStack(spacing: 12) {
                Button("Scan Pairing QR Code") { pairingMethod = .qr }
                    .modifier(PrimaryActionButtonStyle())
                    .controlSize(.large)
                Button("Set Up Manually") { pairingMethod = .manual }
            }
            .disabled(store.isConnecting || !canChangeHost)
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 32)
        .padding(.vertical, 16)
    }
}

/// Action errors remain separate from persistent connection state.
struct SessionNotice: View {
    @Binding var message: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack {
            if let message {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "exclamationmark.circle")
                        .foregroundStyle(.red)
                        .accessibilityHidden(true)
                    Text(message)
                        .font(.callout)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding([.vertical, .leading], 16)
                .padding(.trailing, ComposerRemoveLabel.hitSize)
                .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 16))
                .background(Color(uiColor: .systemBackground), in: RoundedRectangle(cornerRadius: 16))
                .foregroundStyle(.red)
                // Include padding and the empty column below the icon in a
                // multiline notice's drag target, not just its rendered text.
                .contentShape(Rectangle())
                // Begin alongside a sheet's pan without taking text selection
                // away. Only a clear downward drag dismisses the action error.
                .simultaneousGesture(DragGesture(minimumDistance: 10).onEnded { value in
                    if value.translation.height >= 40, value.translation.height > abs(value.translation.width) {
                        self.message = nil
                    }
                })
                .overlay(alignment: .topTrailing) {
                    Button { self.message = nil } label: { ComposerRemoveLabel() }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Dismiss error")
                        .accessibilityIdentifier("dismiss-session-notice")
                }
                .accessibilityElement(children: .contain)
                .accessibilityAction(.escape) { self.message = nil }
                .accessibilityIdentifier("session-notice")
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .frame(maxWidth: 560)
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .animation(.easeInOut(duration: 0.2), value: message)
    }
}

struct PrimaryActionButtonStyle: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.buttonStyle(.glassProminent).foregroundStyle(.white)
        } else {
            content.buttonStyle(.borderedProminent).foregroundStyle(.white)
        }
    }
}

private let sessionButtonSize: CGFloat = 48

private struct SessionControls: View {
    let settings: () -> Void
    let create: () -> Void

    var body: some View {
        HStack {
            if #available(iOS 26.0, *) {
                controls.buttonStyle(.glass)
            } else {
                controls.buttonStyle(.bordered)
            }
        }
        .labelStyle(.iconOnly)
        .foregroundStyle(.primary)
        .font(.body.weight(.semibold))
        .buttonBorderShape(.circle)
    }

    @ViewBuilder private var controls: some View {
        Button(action: settings) {
            Label { Text("Settings") } icon: { SettingsGlyph(symbol: "gearshape") }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: sessionButtonSize, height: sessionButtonSize)
        .accessibilityIdentifier("home-settings")
        Spacer()
        Button(action: create) {
            Label("New Session", systemImage: "plus")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .modifier(PrimaryActionButtonStyle())
        .frame(width: sessionButtonSize, height: sessionButtonSize)
    }
}

struct ConversationScreen: View {
    @Bindable var store: RemoteStore
    let conversationID: String
    @State private var showsLoadingSpinner = false
    @State private var bottomOverlayHeight: CGFloat = 68
    @State private var presentation: ConversationPresentation
    private struct TranscriptIdentity: Hashable {
        let empty: Bool
        let imageGeneration: UUID
    }
    private let bottomOverlayInset: CGFloat = 12

    init(store: RemoteStore, conversationID: String) {
        self.store = store
        self.conversationID = conversationID
        _presentation = State(initialValue: ConversationPresentation(
            conversationID: conversationID, catalog: store.conversations, snapshot: store.displaySnapshot))
    }

    private var currentPresentation: ConversationPresentation {
        var current = presentation
        current.update(store.displaySnapshot)
        return current
    }

    var body: some View {
        let current = currentPresentation
        let imageGeneration = store.illustrationGeneration
        let queued = store.queuedMessages(for: conversationID)
        let isLoading = current.snapshot == .null && store.selected == conversationID
            && store.loadingConversations.contains(conversationID)
        ZStack {
            NativeTranscript(conversationID: conversationID, snapshot: current.snapshot,
                             showsThinkingIndicator: store.thinking.visible.contains(conversationID),
                             viewState: store.transcriptViewState(for: conversationID),
                             sendPin: store.transcriptSendPin(for: conversationID),
                             saveViewState: { id, value in store.saveTranscriptViewState(value, for: id) },
                             bottomPadding: bottomOverlayHeight, hasEarlier: store.connected && store.selected == conversationID && store.hasEarlierMessages,
                             loadEarlier: { if store.selected == conversationID { await store.loadEarlier() } },
                             imageData: store.imageData, imageRatio: store.imageRatio,
                             illustrationImage: { cid, publication, name, cacheOnly in
                                 guard store.illustrationGeneration == imageGeneration else { throw CancellationError() }
                                 return try await store.illustrationImage(cid, publication, name, cacheOnly)
                             })
                // A cold history or revoked image owner needs a fresh transcript,
                // but must not replace the composer's focus-owning overlay.
                .id(TranscriptIdentity(empty: current.snapshot == .null, imageGeneration: imageGeneration))
            if isLoading && showsLoadingSpinner {
                ProgressView()
                    .tint(.secondary)
                    .accessibilityLabel("Loading conversation")
                    .accessibilityIdentifier("conversation-loading-spinner")
                    .allowsHitTesting(false)
            }
        }
        .ignoresSafeArea(.container, edges: [.top, .bottom])
        .task(id: isLoading) {
            showsLoadingSpinner = false
            guard isLoading else { return }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard !Task.isCancelled else { return }
            showsLoadingSpinner = true
        }
        .navigationTitle(current.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { HostConnectionTitleSpace() }
        .toolbarBackground(.automatic, for: .navigationBar)
        .toolbar(.hidden, for: .bottomBar)
        .onChange(of: conversationID, initial: true) { _, id in
            if store.selected == id { store.open(id) }
        }
        .onChange(of: store.displaySnapshot, initial: true) { _, snapshot in
            presentation.update(snapshot)
        }
        .overlay(alignment: .bottom) {
            VStack(spacing: 10) {
                if !queued.isEmpty {
                    QueuedMessageBubbles(messages: queued,
                        canCancel: { store.canCancelQueuedMessage(rowID: $0, conversationID: conversationID) },
                        cancel: { rowID in
                            Task { await store.cancelQueuedMessage(rowID: rowID, conversationID: conversationID) }
                        })
                        .padding(.horizontal, TranscriptMessageStyle.rowInset)
                }
                if let failure = current.snapshot["operation"]["error"].string ?? current.snapshot["storageError"].string {
                    Text(failure).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                        .padding(10)
                        .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                        .background(Color(uiColor: .systemBackground), in: RoundedRectangle(cornerRadius: 12))
                        .padding(.horizontal, bottomOverlayInset)
                }
                if current.snapshot["approval"] != .null {
                    let target = RemoteStore.ApprovalTarget(snapshot: current.snapshot)
                    VStack(spacing: 10) {
                        Text(current.snapshot["approval"]["description"].string ?? "Approve tool execution?").font(.callout).textSelection(.enabled)
                        DisclosureGroup {
                            Text(String(decoding: (try? JSONEncoder().encode(current.snapshot["approval"]["call"])) ?? Data(), as: UTF8.self))
                                .font(.caption.monospaced()).textSelection(.enabled).frame(maxHeight: 140)
                        } label: {
                            let tool = ToolDisplayMetadata(name: current.snapshot["approval"]["call"]["name"].string ?? "Tool")
                            Label(tool.label, systemImage: tool.icon)
                        }
                        .accessibilityIdentifier("approval-tool-details")
                        HStack {
                            Button("Deny", role: .destructive) {
                                if let target { Task { await store.approve(target, approved: false) } }
                            }
                            Spacer()
                            Button("Approve") {
                                if let target { Task { await store.approve(target, approved: true) } }
                            }.buttonStyle(.borderedProminent)
                        }
                    }
                    .padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                    .disabled(target.map { store.canApprove($0) } != true)
                    .padding(.horizontal, bottomOverlayInset)
                }
                RemoteChatComposer(store: store, horizontalInset: bottomOverlayInset)
            }
            .fixedSize(horizontal: false, vertical: true)
            .disabled(store.selected != conversationID)
            .padding(.vertical, 8)
            // The queue and restored multiline drafts both affect scroll clearance.
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bottomOverlayHeight = $0 }
        }
        .overlay(alignment: .bottom) {
            SessionNotice(message: Binding(get: { store.visibleError }, set: { store.error = $0 })).padding(.bottom, 72)
        }
    }
}

private struct RemoteChatComposer: View {
    let store: RemoteStore
    let horizontalInset: CGFloat
    @FocusState private var focused: Bool
    @State private var fieldHeight: CGFloat = sessionButtonSize
    @State private var importingAttachments = false
    private var draft: Binding<String> {
        Binding(get: { store.selected.flatMap { store.drafts[$0] } ?? "" },
                set: { if let id = store.selected { store.drafts[id] = $0 } })
    }
    private var stopping: Bool {
        !store.isSendingAttachments && store.draftAttachments.isEmpty
            && RemoteMessageSubmission.showsStop(snapshot: store.displaySnapshot, draft: draft.wrappedValue)
    }
    private var field: some View {
        TextField("Message", text: draft, axis: .vertical)
            .focused($focused)
            .tint(AppColors.blue)
            .accessibilityIdentifier("message-composer")
            .lineLimit(1...6)
            .textFieldStyle(.plain)
            .padding(.horizontal, 18)
            .padding(.vertical, 13)
            .frame(minHeight: sessionButtonSize)
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(key: ComposerFieldHeightKey.self, value: geometry.size.height)
                }
            }
    }
    private var outline: some View {
        RoundedRectangle(cornerRadius: 26)
            .strokeBorder(focused ? AppColors.blue : .clear, lineWidth: 1)
            .allowsHitTesting(false)
    }
    private var action: some View {
        // A buffered transcript bubble has no queue-row cancel button. The
        // otherwise disabled send slot cancels only this still-unsent intent.
        let unsent = store.pendingMessage.flatMap { $0.placement == .transcript ? $0.rowID : nil }
        return Button {
            if let unsent { store.cancelPendingMessage(rowID: unsent) }
            else if stopping { Task { await store.stop() } }
            else { store.beginSend() }
        } label: {
            Group {
                if unsent != nil || stopping {
                    Image(systemName: unsent != nil ? "xmark" : "stop.fill")
                        .font(.body.weight(.semibold))
                } else {
                    SendArrowGlyph()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Capsule())
        }
        .accessibilityLabel(unsent != nil ? "Cancel Unsent Message" : stopping ? "Stop" : (store.active ? "Queue Message" : "Send"))
        .buttonBorderShape(.capsule)
        .disabled(unsent == nil && !(stopping ? store.canStop : (store.canSend && !importingAttachments)))
    }
    private var addAttachments: some View { ComposerAttachments(store: store, dismissKeyboard: { focused = false }, working: $importingAttachments) }

    @ViewBuilder private var controls: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: 8) {
                HStack(alignment: .bottom, spacing: 8) {
                    addAttachments.buttonStyle(.glass).buttonBorderShape(.capsule)
                        .frame(width: sessionButtonSize, height: fieldHeight)
                    field.glassEffect(.regular, in: RoundedRectangle(cornerRadius: 26)).overlay { outline }
                    action.buttonStyle(.glassProminent).frame(width: sessionButtonSize, height: fieldHeight)
                }
            }
        } else {
            HStack(alignment: .bottom, spacing: 8) {
                addAttachments.buttonStyle(.plain)
                    .frame(width: sessionButtonSize, height: fieldHeight)
                    .background(.regularMaterial, in: Capsule())
                field.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 26)).overlay { outline }
                action.buttonStyle(.plain).foregroundStyle(.white)
                    .frame(width: sessionButtonSize, height: fieldHeight)
                    .background(.tint, in: Capsule())
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !store.draftAttachments.isEmpty {
                ComposerAttachmentStrip(store: store)
                    .contentMargins(.horizontal, horizontalInset, for: .scrollContent)
            }
            controls.padding(.horizontal, horizontalInset)
        }
        .onPreferenceChange(ComposerFieldHeightKey.self) { fieldHeight = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-composer-controls")
    }
}

private struct ComposerFieldHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = sessionButtonSize
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

private enum SessionSetupPage: Hashable {
    case tools
    case folder(path: String?, previous: HostFolderListing?)
}

// Keep the committing action visible when a compact toolbar overflows.
private extension ToolbarContent {
    @ToolbarContentBuilder var prioritizeConfirmation: some ToolbarContent {
        if #available(iOS 27.0, *) { visibilityPriority(.high) } else { self }
    }
}

private func folderName(_ path: String) -> String {
    path.split(separator: "/").last.map(String.init) ?? "/"
}

struct NewChatScreen: View {
    let store: RemoteStore
    let created: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var workspace = ""
    @State private var model = ""
    @State private var effort = ""
    @State private var tools = RemoteSessionCreation.ToolSelection(library: .null)
    @State private var initialized = false
    @State private var path: [SessionSetupPage] = []
    private var selectedModel: RemoteJSON { store.models.first { $0.id == model } ?? .null }

    var body: some View {
        let availabilityRequest = store.toolAvailabilityRequest(model: selectedModel, settings: store.library["settings"])
        NavigationStack(path: $path) {
            Form {
                Section("Workspace") {
                    NavigationLink(value: SessionSetupPage.folder(path: workspace.isEmpty ? nil : workspace, previous: nil)) {
                        Label {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(workspace.isEmpty ? "Choose Folder" : folderName(workspace)).font(.headline)
                                if !workspace.isEmpty, workspace != "/" {
                                    Text(workspace).font(.subheadline).foregroundStyle(.secondary)
                                        .lineLimit(2).truncationMode(.middle)
                                }
                            }
                            .padding(.vertical, 4)
                        } icon: { Image(systemName: "folder.fill").foregroundStyle(.tint) }
                    }
                    .disabled(!store.connected)
                    .accessibilityIdentifier("new-session-workspace")
                }
                Section {
                    Picker("Model", selection: $model) {
                        ForEach(store.models, id: \.id) { model in Text(model["name"].string ?? model.id).tag(model.id) }
                    }
                    .accessibilityIdentifier("new-session-model")
                    Picker("Reasoning", selection: $effort) {
                        Text("Default").tag("")
                        ForEach(selectedModel["efforts"].array, id: \.id) { option in
                            Text(option["name"].string ?? option.id).tag(option.id)
                        }
                    }
                    .disabled(selectedModel["efforts"].array.isEmpty)
                    NavigationLink(value: SessionSetupPage.tools) {
                        LabeledContent("Tools") {
                            if initialized {
                                let total = RemoteSessionCreation.tools.count
                                let selected = total - tools.disabledTools.count
                                Text("\(selected)/\(total) selected")
                                    .accessibilityLabel("\(selected) of \(total) selected")
                            }
                        }
                    }
                    .accessibilityIdentifier("new-session-tools")
                }
                .disabled(!initialized)
            }
            .accessibilityIdentifier("new-session-form")
            .navigationTitle("New Session")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() }
                        .labelStyle(.iconOnly).disabled(store.isCreatingSession)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create", action: createSession)
                        .modifier(PrimaryActionButtonStyle())
                        .tint(AppColors.blue)
                        .disabled(!workspace.hasPrefix("/") || !initialized || selectedModel.id.isEmpty
                                  || store.isCreatingSession || !store.canModifyHost)
                }.prioritizeConfirmation
            }
            .disabled(store.isCreatingSession)
            .navigationDestination(for: SessionSetupPage.self) { page in
                switch page {
                case .tools:
                    toolList(availability: store.toolAvailability(for: availabilityRequest))
                case .folder(let initial, let previous):
                    HostFolderPicker(store: store, initialPath: initial, previous: previous) { selection in
                        workspace = selection
                        path.removeAll()
                    }
                }
            }
            .overlay(alignment: .bottom) {
                SessionNotice(message: Binding(get: { store.visibleError }, set: { store.error = $0 }))
            }
        }
        .onAppear(perform: initializeDefaults)
        .onChange(of: store.hasLoadedLibrary) { _, _ in initializeDefaults() }
        .onChange(of: model) { _, _ in resetEffort() }
        .task(id: availabilityRequest) { await store.refreshToolAvailability(availabilityRequest) }
        .interactiveDismissDisabled(store.isCreatingSession)
    }

    private func toolList(availability: [String: Bool]) -> some View {
        Form {
            ForEach(RemoteSessionCreation.tools) { tool in
                Toggle(isOn: Binding(get: { tools.isEnabled(tool.id) }, set: { tools.setEnabled(tool.id, $0) })) {
                    Label(tool.label, systemImage: tool.icon)
                }
                .disabled(availability[tool.id] != true)
                .accessibilityIdentifier("new-session-tool-\(tool.id)")
            }
        }
        .accessibilityIdentifier("new-session-tools-list")
        .navigationTitle("Tools")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func createSession() {
        let body = RemoteSessionCreation.body(workspace: workspace, model: selectedModel,
                                              effort: effort, settings: store.library["settings"], tools: tools)
        Task {
            await store.mutate("POST", "/v1/conversations", body) { value in
                created(value.id); dismiss()
            }
        }
    }
    private func initializeDefaults() {
        guard !initialized, store.hasLoadedLibrary || store.library != .null else { return }
        initialized = true
        if workspace.isEmpty { workspace = store.conversations.first?["workspace"].string ?? "" }
        if model.isEmpty { model = store.library["defaultModel"].string ?? store.models.first?.id ?? "" }
        tools = RemoteSessionCreation.ToolSelection(library: store.library)
        resetEffort()
    }
    private func resetEffort() {
        effort = RemoteSessionCreation.initialEffort(model: selectedModel, settings: store.library["settings"])
    }
}

/// Paths come from the host, never from a phone URL or an inferred ancestor.
private struct HostFolderListing: Decodable, Hashable {
    struct Directory: Decodable, Hashable { let name: String; let path: String }
    let path: String
    let parent: String?
    let directories: [Directory]
    let truncated: Bool
}

private struct HostFolderPicker: View {
    private struct LoadRequest: Equatable {
        var path: String?
        var attempt: Int
        var connected: Bool
    }

    let store: RemoteStore
    let previous: HostFolderListing?
    let choose: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var requestedPath: String?
    @State private var resolved: HostFolderListing?
    @State private var attempt = 0
    @State private var failure: String?
    @State private var showingPath = false

    init(store: RemoteStore, initialPath: String?, previous: HostFolderListing?, choose: @escaping (String) -> Void) {
        self.store = store; self.previous = previous; self.choose = choose
        _requestedPath = State(initialValue: initialPath)
    }

    // Until the target is read successfully, both the rows and Choose refer
    // to the last displayed listing, not the speculative request path.
    private var displayed: HostFolderListing? { resolved ?? previous }
    private var request: LoadRequest { LoadRequest(path: requestedPath, attempt: attempt, connected: store.connected) }

    var body: some View {
        let key = request
        Group {
            if !store.connected {
                Text(RemoteStore.hostConnectionRequiredMessage)
                    .font(.footnote).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("host-folder-offline")
            } else {
                List {
                    if let displayed {
                        Section {
                            if let parent = displayed.parent, parent.hasPrefix("/"), parent != displayed.path {
                                Button("Up One Level", systemImage: "arrow.turn.up.left") {
                                    if parent == previous?.path {
                                        dismiss() // Reuse the enclosing page already in the Back stack.
                                    } else {
                                        requestedPath = parent
                                        attempt += 1
                                    }
                                }
                            }
                            ForEach(displayed.directories, id: \.path) { directory in
                                folderRow(directory, in: displayed)
                                    .accessibilityIdentifier("host-folder-\(directory.path)")
                            }
                            if displayed.directories.isEmpty {
                                Text("No subfolders").foregroundStyle(.secondary)
                            }
                        } footer: {
                            if displayed.truncated { Text("This folder is too large to list completely. Some folders are not shown.") }
                        }
                    }
                    if let failure {
                        Section {
                            Text(failure).foregroundStyle(.secondary)
                            Button("Try Again") { attempt += 1 }
                        }
                    }
                }
                .overlay { if displayed == nil && failure == nil { ProgressView().accessibilityLabel("Loading folders") } }
                .accessibilityIdentifier("host-folder-list")
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let path = displayed?.path {
                Button { showingPath = true } label: {
                    Text(verbatim: path)
                        .font(.footnote).foregroundStyle(.secondary)
                        .lineLimit(2).truncationMode(.middle)
                        .padding(.horizontal, 20)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .background(.bar)
                .accessibilityLabel("Folder path")
                .accessibilityValue(path)
                .accessibilityHint("Shows the full path.")
                .accessibilityIdentifier("host-folder-path")
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle(resolved.map { previous == nil ? "Choose Folder" : folderName($0.path) } ?? "Choose Folder")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Folder Path", isPresented: $showingPath) {
            if let path = displayed?.path {
                Button("Copy Path") { UIPasteboard.general.string = path }
            }
            Button("Done", role: .cancel) {}
        } message: { Text(verbatim: displayed?.path ?? "") }
        .toolbar {
            ToolbarItem(id: "host-folder-choose", placement: .confirmationAction) {
                Button("Choose") { if let displayed { choose(displayed.path) } }
                    .accessibilityValue(displayed?.path ?? "")
                    .disabled(displayed == nil)
            }.prioritizeConfirmation
        }
        .task(id: key) { await load(key) }
    }

    @ViewBuilder private func folderRow(_ directory: HostFolderListing.Directory, in listing: HostFolderListing) -> some View {
        let label = Label(directory.name, systemImage: "folder")
        if resolved == nil {
            // Selecting a sibling during a read replaces the pending target;
            // it must not add another copy of the same parent to Back history.
            Button { requestedPath = directory.path; attempt += 1 } label: { label }
        } else {
            NavigationLink(value: SessionSetupPage.folder(path: directory.path, previous: listing)) { label }
        }
    }

    private func load(_ key: LoadRequest) async {
        guard !Task.isCancelled, key == request else { return }
        failure = nil
        guard key.connected else { return }
        do {
            // Drain the issued read: cancelling a secure-channel receive would
            // close the shared socket. Only the still-visible request may apply it.
            let read = Task { try await store.browseFolders(key.path, showHidden: false) }
            let listing = try await read.value.decoded(HostFolderListing.self)
            guard !Task.isCancelled, key == request else { return }
            guard listing.path.hasPrefix("/") else { throw RemoteFailure("Invalid host folder path.") }
            resolved = listing
        } catch {
            guard !Task.isCancelled, key == request else { return }
            failure = error.localizedDescription
        }
    }
}
