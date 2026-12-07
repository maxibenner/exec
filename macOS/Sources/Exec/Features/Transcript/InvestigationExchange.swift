import Foundation

/// The range is relative to the rendered text of this particular message surface (UTF-16).
struct InvestigationAnchor: Hashable {
    let messageID: UUID
    let surface: String
    let range: NSRange
    let quote: String

    var isValid: Bool {
        !surface.isEmpty && range.location >= 0 && range.length > 0 &&
            range.length <= Int.max - range.location && !quote.allSatisfy(\.isWhitespace)
    }
}

struct InvestigationReply {
    let answer: String
    let referencedResults: [UUID]?

    init(answer: String, references: AgentJSON = .null) {
        self.answer = answer
        var ids: [UUID] = []
        for entry in references.array {
            // Darwin UUID parsing can ignore trailing bytes after a NUL.
            guard let raw = entry.string, raw.utf8.count == 36,
                  let id = UUID(uuidString: raw), !ids.contains(id) else { continue }
            ids.append(id)
            if ids.count == 4 { break }
        }
        referencedResults = ids.isEmpty ? nil : ids
    }
}

/// A completed exchange, held only while its popup is open.
struct InvestigationRecord: Identifiable, Equatable {
    let id: UUID
    let anchor: InvestigationAnchor
    let query: String
    let answer: String
    let referencedResults: [UUID]?

    init(id: UUID, anchor: InvestigationAnchor, query: String, reply: InvestigationReply) {
        self.id = id
        self.anchor = anchor
        self.query = query
        answer = reply.answer
        referencedResults = reply.referencedResults
    }

    static func queryMessageID(for id: UUID) -> UUID {
        var queryID = id.uuid
        queryID.0 ^= 0x80
        return UUID(uuid: queryID)
    }

    var transcriptMessages: [Message] {
        [Message(id: Self.queryMessageID(for: id), role: .user, text: query),
         Message(id: id, role: .assistant, text: answer)]
    }

    var forkPayload: AgentJSON {
        .object(["quote": .string(anchor.quote), "query": .string(query), "answer": .string(answer)])
    }
}
