import AppKit
import ExecTranscript
import SwiftUI

/// Shared by the main detail pane and detached windows; no restoration or model
/// requests are triggered by mounting or moving this view.
struct ConversationView: View {
    @Environment(SessionWindows.self) private var windows: SessionWindows?
    @State private var panel: ChatPanel
    @State private var investigationMount = UUID()
    @State private var investigationTranscript: TranscriptState?
    let presentation: TranscriptState
    let showsNavigationError: Bool
    let composerFocusRequest: Int?
    @Binding var composerFocused: Bool
    @State private var errorHeight: CGFloat = 20
    @State private var composerHeight: CGFloat = 140
    @State private var composerAccessoryHeight: CGFloat = 0
    @State private var quickOverlayHeight: CGFloat?

    init(library: ChatLibrary, conversation: ChatStore, presentation: TranscriptState,
         focused: Binding<Bool>, showsNavigationError: Bool = false,
         composerFocusRequest: Int? = nil) {
        self.init(panel: ChatPanel(library: library, conversation: conversation), presentation: presentation,
                  focused: focused, showsNavigationError: showsNavigationError, composerFocusRequest: composerFocusRequest)
    }

    init(panel: ChatPanel, presentation: TranscriptState, focused: Binding<Bool>,
         showsNavigationError: Bool = false, composerFocusRequest: Int? = nil) {
        _panel = State(initialValue: panel)
        _composerFocused = focused
        self.presentation = presentation
        self.showsNavigationError = showsNavigationError
        self.composerFocusRequest = composerFocusRequest
    }

    private var error: String? { showsNavigationError ? panel.library.error : panel.current.error }

    var body: some View {
        let investigations = presentation.investigations
        let popupPresented = investigations.isPresented || presentation.preview != nil
        Group {
            if panel.hasConversation {
                conversation
            } else if panel.current.isRestoringSession {
                Color.clear
            } else {
                VStack(spacing: 0) {
                    NoSessionsView()
                    if let error { errorView(error) }
                }
            }
        }
        .frame(minWidth: 0, minHeight: panel.current.isTemporary ? 100 : 480)
        // Both presenters use the detail's safe area, not the scrolled content,
        // window, or sidebar. Images sit above (and never replace) an open answer.
        .mediaPopup(item: { investigations.presentation }, dismiss: dismissPopup) { item, size in
            InvestigationPopup(controller: investigations, item: item, images: panel.current.conversationImages,
                               workspaceRoot: panel.workspace?.root, windowSize: size,
                               mountedTranscript: $investigationTranscript,
                               onContinue: continuationAction(for: item), continuationError: investigations.continuationError)
        }
        .transcriptMediaOverlay(state: presentation, investigation: investigations.isPresented ? investigationTranscript : nil)
        .onChange(of: panel.current.investigationSessionID, initial: true) {
            panel.current.bindInvestigations(investigations, mount: investigationMount)
        }
        .onExitCommand {
            if popupPresented { dismissPopup() }
            else if panel.isWorking { panel.stop() }
        }
        .onChange(of: popupPresented) { _, presented in
            if presented { composerFocused = false }
        }
        .onDisappear {
            panel.current.unbindInvestigations(investigations, mount: investigationMount)
            presentation.closePreview(restoringFocus: false)
            panel.current.conversationImages.direct.cancelPending()
        }
        .background(WindowReference { panel.window = $0 })
        .background {
            if !panel.current.isTemporary { ChatWindowTitle(title: panel.title) }
        }
        .navigationTitle(panel.current.isTemporary ? "" : panel.title)
        .toolbar {
            if panel.hasConversation && !panel.current.isSubagent && !panel.current.isTemporary {
                ToolbarItem(placement: .primaryAction) {
                    SessionToolMenu(conversation: panel.current)
                        .disabled(!panel.canNavigate)
                }
            }
        }
        .task(id: panel.shouldChooseInitialWorkspace) {
            // Wait for the owning window and leave the SwiftUI update before
            // presenting a native sheet. A remount must not reopen a cancelled picker.
            guard panel.shouldChooseInitialWorkspace else { return }
            await Task.yield()
            guard !Task.isCancelled else { return }
            panel.chooseInitialWorkspaceIfNeeded()
        }
    }

    private func continuationAction(for item: InvestigationController.Presentation) -> (() -> Void)? {
        let source = panel.current, library = panel.library, controller = presentation.investigations
        guard case let .answer(record) = item.phase, source.investigationSessionID != nil,
              library.canForkConversation(source) else { return nil }
        return {
            guard controller.presentation?.id == item.id, library.canForkConversation(source) else { return }
            controller.continuationError = nil
            let onFailure: @MainActor (String) -> Void = { message in
                if controller.presentation?.id == item.id { controller.continuationError = message }
            }
            let onOpened: @MainActor () -> Void = {
                if controller.presentation?.id == item.id { controller.dismiss() }
            }
            if let windows { windows.forkConversation(source, investigation: record, onOpened: onOpened, onFailure: onFailure) }
            else { library.forkConversation(source, investigation: record, onOpened: onOpened, onFailure: onFailure) }
        }
    }

    private func dismissPopup() {
        if let preview = investigationTranscript?.preview ?? presentation.preview { preview.dismiss() }
        else { presentation.investigations.dismiss() }
    }

    private var conversation: some View {
        // Keep the transcript behind the glass composer, but not behind Quick Assist's clear title bar.
        let quick = panel.current.isTemporary
        return TranscriptView(messages: panel.current.messages, state: presentation, images: panel.current.conversationImages,
                       bottomInset: composerHeight + composerAccessoryHeight,
                       showsThinkingIndicator: panel.current.showsThinkingIndicator, activityLabel: panel.current.toolActivityLabel,
                       immediateSendID: panel.current.latestImmediateSendID, extendsUnderTitlebar: !quick)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: panel.workspace?.root, initial: true) { _, root in
                presentation.workspaceRoot = root
            }
            .overlay(alignment: .bottom) {
                ZStack(alignment: .bottom) {
                    composerAccessories
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { composerAccessoryHeight = $0 }
                        .padding(.bottom, composerHeight)
                    ChatComposer(store: panel, focused: $composerFocused, focusRequest: composerFocusRequest,
                                 editingState: presentation.composerEditingState,
                                 onInputHeightChange: { composerHeight = $0 })
                }
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    if panel.current.isTemporary { quickOverlayHeight = height }
                }
                // The first measurement can arrive before AppKit attaches the host.
                .task(id: panel.window == nil ? nil : quickOverlayHeight) {
                    guard let height = quickOverlayHeight, let controller = panel.window?.windowController as? QuickSessionController else { return }
                    controller.fitComposer(height: height)
                }
                .environment(\.compactTranscript, presentation.compact)
                .padding(.trailing, presentation.trailingInset)
                .environment(\.showVideo, presentation.showVideo)
                .environment(\.showChatImage, { presentation.showImage($0, origin: $1) })
            }
            .ignoresSafeArea(.container, edges: quick ? [] : .top)
            .investigationLoupe(transcript: presentation)
    }

    private var composerAccessories: some View {
        VStack(spacing: 0) {
            let destination = panel.current
            if !destination.queuedMessages.isEmpty {
                QueuedMessagesView(messages: destination.queuedMessages, investigations: presentation.investigations,
                                   canCancel: panel.canNavigate && destination.canCancelQueuedInput) { messageID in
                    guard panel.canNavigate, panel.current === destination, destination.canCancelQueuedInput,
                          destination.queuedMessages.contains(where: { $0.id == messageID }) else { return }
                    destination.cancelQueuedInput(messageID)
                }
            }
            if let approval = destination.tools.pendingApproval {
                let executor = destination.tools
                ToolApprovalView(approval: approval, executor: executor,
                                 canResolve: { panel.canNavigate && panel.current.tools === executor })
                    .id(approval.id)
                    .disabled(!panel.canNavigate)
            }
            if let error { errorView(error).background(.background) }
        }
    }

    private func errorView(_ error: String) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "exclamationmark.circle").foregroundStyle(.red)
            ScrollView {
                LinkedText(source: AttributedString(error), fontSize: NSFont.preferredFont(forTextStyle: .callout).pointSize)
                    .frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { errorHeight = $0 }
            }
            .defaultScrollAnchor(.topLeading)
            .frame(height: min(100, max(20, errorHeight)))
            Button {
                if showsNavigationError { panel.library.error = nil }
                else { panel.current.error = nil }
            } label: { Image(systemName: "xmark") }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .help("Dismiss error").accessibilityLabel("Dismiss error")
        }
        .padding(12).background(.red.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        .frame(maxWidth: 820).padding(.horizontal, 20).padding(.top, 8)
        .frame(maxWidth: .infinity)
    }
}
