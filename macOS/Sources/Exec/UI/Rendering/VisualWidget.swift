import Foundation

/// Legacy visuals take fragments from the call. Documents take all their markup
/// from one immutable, digest-checked result (never a live draft lookup).
struct VisualWidget: Codable, Equatable, Sendable {
    struct LiveSource: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable {
            case text, image, script, stream
            var supportsRefresh: Bool { self == .text || self == .image }
        }
        static let maxSources = 12
        static let maxTextBytes = 4 * 1024 * 1024
        static let maxScriptBytes = 4 * 1024 * 1024
        static let maxImageBytes = 64 * 1024 * 1024
        private static let maxImageBase64Bytes = (maxImageBytes + 2) / 3 * 4
        private static let pngHeader = "data:image/png;base64,", jpegHeader = "data:image/jpeg;base64,"

        var responseByteLimit: Int {
            // The broker writes compact JSON; standard base64 needs no JSON escaping.
            let envelope = #"{"value":""}"#.utf8.count
            switch kind {
            case .image: return envelope + Self.maxImageBase64Bytes + Self.jpegHeader.utf8.count
            case .text: return envelope + Self.maxTextBytes * 2 // Quotes, backslashes, tabs, CR and LF.
            case .script: return envelope + Self.maxScriptBytes * 6 // Control bytes may become \u00xx.
            case .stream: return 3 * 1024 * 1024
            }
        }

        // The producer validates raster bytes. Check the URL type and decoded size
        // without allocating another copy of a potentially 64 MiB image.
        static func acceptsImageURL(_ value: String) -> Bool {
            guard let header = [pngHeader, jpegHeader].first(where: value.hasPrefix) else { return false }
            let count = value.utf8.count - header.utf8.count
            guard (4...maxImageBase64Bytes).contains(count), count.isMultiple(of: 4) else { return false }
            let padding = value.hasSuffix("==") ? 2 : (value.hasSuffix("=") ? 1 : 0)
            return count / 4 * 3 - padding <= maxImageBytes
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
