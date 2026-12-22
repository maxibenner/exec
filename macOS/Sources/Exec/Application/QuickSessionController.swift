import AppKit
import SwiftUI

private final class QuickSessionWindow: NSWindow {
    weak var sessions: SessionWindows?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isKeyWindow, event.type == .keyDown,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "q",
           let main = sessions?.mainWindow, main.isVisible || main.isMiniaturized {
            if !event.isARepeat { performClose(nil) }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor final class QuickSessionController: NSWindowController, NSWindowDelegate {
    private let minimumWidth = SidebarLayoutMetrics.minimumSessionWidth
    private let library: ChatLibrary
    private let session: ChatStore
    private let initialDraft: String
    private let continueButton = NSButton(title: "Continue in Exec", target: nil, action: nil)
    private enum CloseReason { case handoff, discard }
    private var closing: CloseReason?
    var isHandingOff: Bool { closing == .handoff }
    private var fitsDraft = true
    var didClose: (() -> Void)?
    var didContinue: ((Set<UUID>) -> Void)?
    var confirmDiscard: @MainActor (NSAlert, NSWindow) async -> Bool = { alert, window in
        await SessionDeletionConfirmation.present(alert, in: window) == .alertSecondButtonReturn
    }

    private let assistScreen: NSScreen?

    func annotationScreen(for id: UUID) -> NSScreen? {
        session.currentSessionID == id ? assistScreen : nil
    }

    init(windows: SessionWindows, session: ChatStore, presentation: TranscriptState, screen: NSScreen? = nil) {
        self.library = windows.library
        self.session = session
        initialDraft = session.draft
        assistScreen = screen
        let openingSize = NSSize(width: minimumWidth, height: 180)
        let window = QuickSessionWindow(contentRect: NSRect(origin: .zero, size: openingSize),
                                        styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                        backing: .buffered, defer: false)
        super.init(window: window)
        window.sessions = windows
        window.delegate = self
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isOpaque = false
        window.backgroundColor = .clear
        window.tabbingMode = .disallowed
        window.isRestorable = false
        let accessory = NSTitlebarAccessoryViewController()
        accessory.layoutAttribute = .right
        continueButton.target = self
        continueButton.action = #selector(continueInExec)
        continueButton.controlSize = .small
        continueButton.bezelStyle = .rounded
        continueButton.sizeToFit()
        let bar = NSView(frame: NSRect(origin: .zero, size: NSSize(width: continueButton.frame.width + 10,
                                                                  height: continueButton.frame.height)))
        continueButton.autoresizingMask = [.minYMargin, .maxYMargin]
        bar.addSubview(continueButton)
        accessory.view = bar
        window.addTitlebarAccessoryViewController(accessory)
        let host = NSHostingView(rootView: QuickTranscript(library: library, session: session,
            presentation: presentation, expand: { [weak self] in self?.expand() }))
        host.sizingOptions = [] // The controller sizes the window, not the draft’s ideal width.
        window.contentView = host
        window.contentMinSize = NSSize(width: minimumWidth, height: 100)
        // Apply the opening size after installing the host and titlebar accessory.
        window.setContentSize(openingSize)
        if let screen {
            window.level = .floating
            window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            let visible = screen.visibleFrame
            window.setFrameOrigin(NSPoint(x: visible.midX - window.frame.width / 2,
                                          y: visible.midY - window.frame.height / 2))
        } else {
            window.center()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // Hosting view layout can reset contentMinSize after the first draft loads.
    func windowWillResize(_ sender: NSWindow, to size: NSSize) -> NSSize {
        NSSize(width: max(minimumWidth, size.width), height: size.height)
    }

    func windowWillStartLiveResize(_ notification: Notification) { fitsDraft = false }

    func fitComposer(height: CGFloat) {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        guard fitsDraft, let control = window.standardWindowButton(.closeButton) else {
            if height > window.contentLayoutRect.height { expand() }
            return
        }
        // Both coordinates start at the bottom of the window. Keep the top
        // edge fixed while the draft wraps or the model picker opens.
        let controlBottom = control.convert(control.bounds, to: nil).minY
        let composerTop = height - ChatComposer.topInset
        let delta = (composerTop + ChatComposer.bottomInset - controlBottom).rounded()
        guard delta != 0 else { return }
        var frame = window.frame
        frame.origin.y -= delta
        frame.size.height += delta
        window.setFrame(frame, display: true)
    }

    func expand() {
        fitsDraft = false
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        var frame = window.frame
        let target: CGFloat = 380 // Total conversation height, including the title bar.
        guard frame.height < target else { return }
        frame.origin.y -= target - frame.height
        frame.size.height = target
        if let screen = window.screen { frame.origin.y = max(frame.minY, screen.visibleFrame.minY) }
        window.setFrame(frame, display: true, animate: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    @objc private func continueInExec() {
        guard closing == nil, let window else { return }
        closing = .handoff
        dismissAnnotations()
        // Unmount before changing session ownership. Otherwise SwiftUI can install
        // the main title, toolbar and minimum size in this window for one frame.
        let content = window.contentView
        window.animationBehavior = .none
        window.orderOut(nil)
        window.contentView = nil
        let previousIDs = Set(library.sessionList.filter { $0.parent == nil }.map(\.id))
        library.continueQuickSession(session, onOpened: { [weak self] in
            guard let self else { return }
            // Request the destination before retiring the handoff guard.
            self.didContinue?(previousIDs)
            self.close()
        }, onFailure: { [weak self] message in
            guard let self, let window = self.window else { return }
            self.closing = nil
            window.contentView = content
            window.animationBehavior = .default
            self.session.error = message
            window.makeKeyAndOrderFront(nil)
        })
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard closing == nil, sender.attachedSheet == nil else { return false }
        closing = .discard
        Task {
            defer { closing = nil }
            let edited = session.hasUnsentDraft && (session.draft != initialDraft || session.isImportingAttachments ||
                !session.draftFiles.isEmpty || !session.draftImages.isEmpty)
            if session.busy || edited {
                let alert = NSAlert()
                alert.messageText = session.busy ? "Stop work and discard this Quick Session?" : "Discard the unsent draft?"
                alert.informativeText = "Closing removes the conversation. Changes to workspace files are kept."
                alert.addButton(withTitle: "Keep Open")
                alert.addButton(withTitle: "Discard").hasDestructiveAction = true
                guard await confirmDiscard(alert, sender) else { return }
            }
            do {
                try await library.discardQuickSession(session)
                close()
            } catch {
                session.error = "Could not discard the Quick Session: \(error.localizedDescription)"
            }
        }
        return false
    }

    private func dismissAnnotations() {
        if let id = session.currentSessionID { session.provider.api.desktop.annotations.dismiss(id) }
    }

    func windowWillClose(_ notification: Notification) {
        dismissAnnotations()
        didClose?()
    }
}

private struct QuickAssistFrost: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

private struct QuickTranscript: View {
    let library: ChatLibrary
    let session: ChatStore
    let presentation: TranscriptState
    let expand: () -> Void
    @State private var focused = true
    @State private var expanded = false

    var body: some View {
        ConversationView(library: library, conversation: session, presentation: presentation, focused: $focused)
            .background {
                QuickAssistFrost()
                    .overlay(Color(nsColor: .windowBackgroundColor).opacity(0.38))
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }
            .onChange(of: !session.messages.isEmpty || session.isSending || session.error != nil, initial: true) { _, needsRoom in
                guard needsRoom, !expanded else { return }
                expanded = true
                expand()
            }
    }
}
