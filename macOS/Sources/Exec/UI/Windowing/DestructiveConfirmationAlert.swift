import AppKit

/// AppKit owns the icon, chrome and action row. Only the text block is custom.
@MainActor enum DestructiveConfirmationAlert {
    static func deleteSession(stopsRunningWork: Bool, discardsUnsentDraft: Bool) -> NSAlert {
        var reasons: [String] = []
        if stopsRunningWork { reasons.append("This will stop its work.") }
        if discardsUnsentDraft { reasons.append("Its unsent message will be discarded.") }
        return make(title: stopsRunningWork ? "Delete running session?" : "Delete session?",
                    body: reasons.joined(separator: "\n\n"), action: "Delete")
    }

    static func revokeDevice() -> NSAlert {
        // Use a standard response button so AppKit doesn't phase in its destructive styling.
        make(title: "Revoke this device?", body: "This device will no longer be able to connect to the host.",
             action: "Revoke", usesDestructiveStyle: false)
    }

    private static func make(title: String, body: String, action: String, usesDestructiveStyle: Bool = true) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = ""
        alert.informativeText = ""

        // A compact text column, independent of AppKit’s private alert layout.
        let width: CGFloat = 228
        func label(_ text: String, font: NSFont) -> NSTextField {
            let field = NSTextField(wrappingLabelWithString: text)
            field.font = font
            field.alignment = .left
            field.preferredMaxLayoutWidth = width
            return field
        }
        let text = NSStackView(views: [label(title, font: .boldSystemFont(ofSize: NSFont.systemFontSize)),
                                       label(body, font: .systemFont(ofSize: NSFont.smallSystemFontSize))])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 4
        text.widthAnchor.constraint(equalToConstant: width).isActive = true
        text.setFrameSize(text.fittingSize)
        alert.accessoryView = text

        let confirm = alert.addButton(withTitle: action)
        confirm.hasDestructiveAction = usesDestructiveStyle
        confirm.keyEquivalent = ""
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\r"
        alert.window.title = title
        alert.window.setAccessibilityTitle(title)
        return alert
    }
}
