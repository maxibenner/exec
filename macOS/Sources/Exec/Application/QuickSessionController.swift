import AppKit
import SwiftUI

@MainActor final class QuickSessionController: NSWindowController, NSWindowDelegate {
    private let library: ChatLibrary
    private let session: ChatStore
    private let initialDraft: String
    private let continueButton = NSButton(title: "Continue in Exec", target: nil, action: nil)
    private var closing = false
    private var fitsDraft = true
    var didClose: (() -> Void)?
    var didContinue: ((Set<UUID>) -> Void)?
    var confirmDiscard: @MainActor (NSAlert, NSWindow) async -> Bool = { alert, window in
        await SessionDeletionConfirmation.present(alert, in: window) == .alertSecondButtonReturn
    }

    init(library: ChatLibrary, session: ChatStore, presentation: TranscriptState) {
        self.library = library
        self.session = session
        initialDraft = session.draft
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 180),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.delegate = self
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.tabbingMode = .disallowed
        window.isRestorable = false
        window.contentMinSize = NSSize(width: 440, height: 100)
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
        window.contentView = NSHostingView(rootView: QuickTranscript(library: library, session: session,
            presentation: presentation, expand: { [weak self] in self?.expand() }))
        window.center()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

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
        let target = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: 520, height: 500)).height
        guard frame.height < target else { return }
        frame.origin.y -= target - frame.height
        frame.size.height = target
        if let screen = window.screen { frame.origin.y = max(frame.minY, screen.visibleFrame.minY) }
        window.setFrame(frame, display: true, animate: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    @objc private func continueInExec() {
        guard !closing, let window else { return }
        closing = true
        // Unmount before changing session ownership. Otherwise SwiftUI can install
        // the main title, toolbar and minimum size in this window for one frame.
        let content = window.contentView
        window.animationBehavior = .none
        window.orderOut(nil)
        window.contentView = nil
        let previousIDs = Set(library.sessionList.filter { $0.parent == nil }.map(\.id))
        library.continueQuickSession(session, onOpened: { [weak self] in
            guard let self else { return }
            // Bypass the discard path: the main library now owns this same session.
            self.close()
            self.didContinue?(previousIDs)
        }, onFailure: { [weak self] message in
            guard let self, let window = self.window else { return }
            self.closing = false
            window.contentView = content
            window.animationBehavior = .default
            self.session.error = message
            window.makeKeyAndOrderFront(nil)
        })
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !closing, sender.attachedSheet == nil else { return false }
        closing = true
        Task {
            defer { closing = false }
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

    func windowWillClose(_ notification: Notification) { didClose?() }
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
            .onChange(of: !session.messages.isEmpty || session.isSending || session.error != nil, initial: true) { _, needsRoom in
                guard needsRoom, !expanded else { return }
                expanded = true
                expand()
            }
    }
}
