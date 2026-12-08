import AppKit

/// Keep a fresh, selected native field each time the rename form opens.
@MainActor final class SessionRenamePrompt: NSObject, NSTextFieldDelegate {
    weak var window: NSWindow?
    private var panel: DialogPanel?
    private weak var field: NSTextField?

    func present(title: String, rename: @escaping (String) -> Void) {
        guard panel == nil, let window, window.isVisible, window.attachedSheet == nil else { return }
        let field = NSTextField(string: title)
        field.bezelStyle = .roundedBezel
        field.placeholderString = "Name"
        field.setAccessibilityLabel("Name")
        field.delegate = self

        let panel = DialogPanel(title: "Rename Conversation", content: field, confirmTitle: "Rename")
        panel.confirmButton.isEnabled = !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        panel.initialFirstResponder = field
        self.panel = panel
        self.field = field
        window.beginSheet(panel) { [weak self] response in
            guard let self, self.panel === panel else { return }
            self.panel = nil
            self.field = nil
            guard response == .OK,
                  !field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            rename(field.stringValue)
        }
        panel.makeFirstResponder(field)
        field.selectText(nil)
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, field === self.field else { return }
        panel?.confirmButton.isEnabled = !field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
