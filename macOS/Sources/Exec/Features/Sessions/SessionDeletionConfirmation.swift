import AppKit

/// Only explicit UI deletion uses this policy; backend cleanup never prompts.
@MainActor struct SessionDeletionConfirmation {
    private let stopsRunningWork: Bool
    private let discardsUnsentDraft: Bool

    init(for id: UUID, in library: ChatLibrary) {
        stopsRunningWork = Self.isFamilyRunning(id, in: library)
        discardsUnsentDraft = library.needsDraftDeletionConfirmation(for: id)
    }

    var isRequired: Bool { stopsRunningWork || discardsUnsentDraft }

    private static func isFamilyRunning(_ id: UUID, in library: ChatLibrary) -> Bool {
        var remaining = [id]
        var visited: Set<UUID> = []
        while let next = remaining.popLast() {
            guard visited.insert(next).inserted else { continue }
            if library.isSessionRunning(next) { return true }
            remaining.append(contentsOf: library.childSessions(of: next).map(\.id))
        }
        return false
    }

    var title: String { stopsRunningWork ? "Delete running session?" : "Delete session?" }

    var message: String {
        var reasons: [String] = []
        if stopsRunningWork { reasons.append("This will stop its work.") }
        if discardsUnsentDraft { reasons.append("Its unsent message will be discarded.") }
        return reasons.joined(separator: " ")
    }

    func makePanel() -> DialogPanel {
        DialogPanel(title: title, content: NSTextField(wrappingLabelWithString: message),
                    confirmTitle: "Delete", icon: NSApplication.shared.applicationIconImage, destructive: true)
    }
}
