import Foundation

/// Legacy visuals take fragments from the call. Documents take all their markup
/// from one immutable, digest-checked result (never a live draft lookup).
struct VisualWidget: Codable, Equatable, Sendable {
    struct LiveSource: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable {
            case text, image, script, stream
            var supportsRefresh: Bool { self == .text || self == .image }
        }
        static let maxStreamValueBytes = 128 * 1024
        let name: String
        let kind: Kind
        let source: String
        var sha256: String? = nil
        var refresh: Bool? = nil
        var refreshes: Bool { kind.supportsRefresh && (refresh ?? true) }
    }

    struct AuthoredDocument: Codable, Equatable, Sendable {
        enum Format: String, Codable { case svg }
        let name, source: String
        var format: Format? = nil // Historical authored documents are HTML.
        var publicationID: UUID? = nil
        var liveSources: [LiveSource] = []

        // Only the verified AgentMessage projection supplies live access. A
        // decoded widget (including one in legacy tool arguments) is offline.
        private enum CodingKeys: String, CodingKey { case name, source, format }

        static func == (lhs: Self, rhs: Self) -> Bool {
            // String equality normalizes Unicode; publication identity is byte-exact.
            lhs.format == rhs.format && lhs.name == rhs.name && lhs.source.utf8.elementsEqual(rhs.source.utf8)
                && lhs.publicationID == rhs.publicationID && lhs.liveSources == rhs.liveSources
        }
    }

    let title, summary, html, css, javascript: String
    let preferredHeight: Int
    private(set) var authoredDocument: AuthoredDocument? = nil
    var publicationID: UUID? { authoredDocument?.publicationID }
    var liveSources: [LiveSource] { authoredDocument?.liveSources ?? [] }

    enum CodingKeys: String, CodingKey {
        case title, summary, html, css, javascript, authoredDocument
        case preferredHeight = "preferred_height"
    }

    /// For callers that have already validated the publication/inspection input.
    static func svg(name: String, source: String, title: String, summary: String, preferredHeight: Int) -> Self {
        Self(title: title, summary: summary, html: "", css: "", javascript: "", preferredHeight: preferredHeight,
             authoredDocument: .init(name: name, source: source, format: .svg))
    }

    static func document(name: String, source: String, title: String, summary: String, preferredHeight: Int,
                         publicationID: UUID? = nil, liveSources: [LiveSource] = []) -> Self {
        Self(title: title, summary: summary, html: "", css: "", javascript: "", preferredHeight: preferredHeight,
             authoredDocument: .init(name: name, source: source, publicationID: publicationID, liveSources: liveSources))
    }
}
