/// Legacy visuals take fragments from the call. Documents take all their markup
/// from one immutable, digest-checked result (never a live draft lookup).
struct VisualWidget: Codable, Equatable, Sendable {
    struct AuthoredDocument: Codable, Equatable, Sendable {
        enum Format: String, Codable { case svg }
        let name, source: String
        var format: Format? = nil // Historical authored documents are HTML.

        static func == (lhs: Self, rhs: Self) -> Bool {
            // String equality normalizes Unicode; publication identity is byte-exact.
            lhs.format == rhs.format && lhs.name == rhs.name && lhs.source.utf8.elementsEqual(rhs.source.utf8)
        }
    }

    let title, summary, html, css, javascript: String
    let preferredHeight: Int
    private(set) var authoredDocument: AuthoredDocument? = nil

    enum CodingKeys: String, CodingKey {
        case title, summary, html, css, javascript, authoredDocument
        case preferredHeight = "preferred_height"
    }

    /// For callers that have already validated the publication/inspection input.
    static func svg(name: String, source: String, title: String, summary: String, preferredHeight: Int) -> Self {
        Self(title: title, summary: summary, html: "", css: "", javascript: "", preferredHeight: preferredHeight,
             authoredDocument: .init(name: name, source: source, format: .svg))
    }

    static func document(name: String, source: String, title: String, summary: String, preferredHeight: Int) -> Self {
        Self(title: title, summary: summary, html: "", css: "", javascript: "", preferredHeight: preferredHeight,
             authoredDocument: .init(name: name, source: source))
    }
}
