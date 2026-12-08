import AppKit

/// A fresh native dialog per presentation, with leading content and a trailing row of actions.
@MainActor final class DialogPanel: NSPanel {
    let confirmButton: NSButton
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    private var isDismissing = false

    init(title: String, content: NSView, confirmTitle: String, icon: NSImage? = nil, destructive: Bool = false) {
        let width: CGFloat = 360
        let inset: CGFloat = 24
        confirmButton = NSButton(title: confirmTitle, target: nil, action: nil)
        super.init(contentRect: NSRect(x: 0, y: 0, width: width, height: 160),
                   styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        self.title = title
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        tabbingMode = .disallowed
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        autorecalculatesKeyViewLoop = true

        cancelButton.bezelStyle = .push
        cancelButton.target = self
        cancelButton.action = #selector(cancel(_:))
        confirmButton.bezelStyle = .push
        confirmButton.target = self
        confirmButton.action = #selector(confirm(_:))
        confirmButton.hasDestructiveAction = destructive

        let defaultButton = destructive ? cancelButton : confirmButton
        if !destructive { cancelButton.keyEquivalent = "\u{1b}" }
        defaultButton.keyEquivalent = "\r"

        let heading = NSTextField(wrappingLabelWithString: title)
        heading.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        heading.preferredMaxLayoutWidth = width - 2 * inset
        if let label = content as? NSTextField, !label.isEditable {
            label.preferredMaxLayoutWidth = heading.preferredMaxLayoutWidth
        }
        let actions = NSStackView(views: [cancelButton, confirmButton])
        actions.distribution = .fill
        actions.spacing = 8

        let root = NSView()
        for view in [heading, content, actions] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        var constraints = [
            root.widthAnchor.constraint(equalToConstant: width),
            heading.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: inset),
            heading.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -inset),
            content.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: heading.trailingAnchor),
            content.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 20),
            actions.topAnchor.constraint(equalTo: content.bottomAnchor, constant: 20),
            actions.trailingAnchor.constraint(equalTo: heading.trailingAnchor),
            root.bottomAnchor.constraint(equalTo: actions.bottomAnchor, constant: inset)
        ]
        if let icon {
            let image = NSImageView(image: icon)
            image.imageScaling = .scaleProportionallyUpOrDown
            image.setAccessibilityElement(false)
            image.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(image)
            constraints += [
                image.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
                image.topAnchor.constraint(equalTo: root.topAnchor, constant: inset),
                image.widthAnchor.constraint(equalToConstant: 32),
                image.heightAnchor.constraint(equalTo: image.widthAnchor),
                heading.topAnchor.constraint(equalTo: image.bottomAnchor, constant: 8)
            ]
        } else {
            constraints.append(heading.topAnchor.constraint(equalTo: root.topAnchor, constant: inset))
        }
        NSLayoutConstraint.activate(constraints)
        setContentSize(root.fittingSize)
        contentView = root
        defaultButtonCell = defaultButton.cell as? NSButtonCell
        if destructive { initialFirstResponder = cancelButton }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Use a sheet when the parent can take one; otherwise keep the dialog app-modal.
    func present(in window: NSWindow?) async -> NSApplication.ModalResponse {
        if let window, window.isVisible, window.attachedSheet == nil {
            return await withCheckedContinuation { continuation in
                window.beginSheet(self) { continuation.resume(returning: $0) }
            }
        }
        center()
        let response = NSApplication.shared.runModal(for: self)
        orderOut(nil)
        return response
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        handleDestructiveDialogKey(event) || super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if !handleDestructiveDialogKey(event) { super.sendEvent(event) }
    }

    private func handleDestructiveDialogKey(_ event: NSEvent) -> Bool {
        // Catch Return and keypad Enter before they can activate a focused destructive button.
        guard confirmButton.hasDestructiveAction, event.type == .keyDown else { return false }
        switch event.charactersIgnoringModifiers {
        case "\r", "\u{3}", "\u{1b}":
            dismiss()
            return true
        default:
            return false
        }
    }

    func dismiss() { finish(.cancel) }

    @objc private func cancel(_ sender: Any?) { dismiss() }

    @objc private func confirm(_ sender: NSButton) {
        guard sender.isEnabled else { return }
        finish(.OK)
    }

    private func finish(_ response: NSApplication.ModalResponse) {
        guard !isDismissing else { return }
        if let sheetParent {
            isDismissing = true
            sheetParent.endSheet(self, returnCode: response)
        } else if NSApplication.shared.modalWindow === self {
            isDismissing = true
            NSApplication.shared.stopModal(withCode: response)
        }
    }
}
