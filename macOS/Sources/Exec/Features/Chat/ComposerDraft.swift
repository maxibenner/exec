/// Conversation-local draft. Only `text` crosses the backend boundary; a paste is
/// distinct from typed text even if its contents look exactly like a slash command.
struct ComposerDraft: Equatable {
    enum Part: Equatable {
        case text(String), inlinePaste(String), paste(String)

        var text: String {
            switch self { case .text(let value), .inlinePaste(let value), .paste(let value): value }
        }
    }

    let parts: [Part]

    init(_ text: String = "") { parts = text.isEmpty ? [] : [.text(text)] }
    init(parts: [Part]) { self.parts = parts }

    var text: String { parts.count == 1 ? parts[0].text : parts.map(\.text).joined() }
    var hasPastes: Bool { parts.contains { if case .text = $0 { false } else { true } } }
    var command: ComposerCommand? {
        guard parts.count == 1, case .text(let typed) = parts[0] else { return nil }
        return ComposerCommand(typed)
    }
}
