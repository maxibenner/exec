/// Conversation-local draft. Only compact pastes carry provenance on submission;
/// both paste forms remain distinct from typed slash commands.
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
    var pasteRanges: [MessagePasteRange] {
        var ranges: [MessagePasteRange] = []
        var offset = 0
        for part in parts {
            let length = part.text.utf8.count
            if case .paste = part, length > 0 { ranges.append(.init(start: offset, length: length)) }
            offset += length
        }
        return ranges
    }
    var hasPastes: Bool { parts.contains { if case .text = $0 { false } else { true } } }
    var command: ComposerCommand? {
        guard parts.count == 1, case .text(let typed) = parts[0] else { return nil }
        return ComposerCommand(typed)
    }
}
