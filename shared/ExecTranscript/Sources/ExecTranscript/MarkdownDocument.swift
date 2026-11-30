import Foundation

public enum MarkdownImageSource: Hashable, Sendable {
    case asset(UUID)
    case workspace(String)
    case https(String)
}

public struct MarkdownImageReference: Sendable, Equatable {
    public let source: MarkdownImageSource
    public let alt: String
}

/// Foundation supplies Markdown syntax; this tree retains block layout that Text alone ignores.
public struct MarkdownBlock: Identifiable, Sendable {
    public let id: Int
    public let kind: PresentationIntent.Kind
    public var text = AttributedString()
    public var children: [MarkdownBlock] = []
    /// References for an image-only paragraph. `text` retains the plain alt text for fallback.
    public var imageReferences: [MarkdownImageReference] = []

    fileprivate static func append(_ text: AttributedString, path: ArraySlice<PresentationIntent.IntentType>, to blocks: inout [MarkdownBlock]) {
        guard let component = path.first else { return }
        if blocks.last?.id != component.identity {
            blocks.append(MarkdownBlock(id: component.identity, kind: component.kind))
        }
        let index = blocks.count - 1
        if path.count == 1 { blocks[index].text.append(text) }
        else { append(text, path: path.dropFirst(), to: &blocks[index].children) }
    }
}

public enum MarkdownDocument {
    public static func allowsLink(_ url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case "https", "http": return url.host?.isEmpty == false
        case "mailto": return !url.path.isEmpty
        default: return false
        }
    }

    public static func parse(_ source: String) -> [MarkdownBlock] {
        let hasImageSyntax = source.range(of: "![", options: .literal) != nil
        // Source positions keep adjacent image nodes with the same destination distinct.
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .full,
            failurePolicy: .returnPartiallyParsedIfPossible, appliesSourcePositionAttributes: hasImageSyntax)
        // Bound parsing work for unusually large model output; never hide the original text.
        guard source.utf8.count <= 1_048_576,
              let parsed = try? AttributedString(markdown: source, options: options),
              !parsed.characters.isEmpty else {
            return [MarkdownBlock(id: 0, kind: .paragraph, text: AttributedString(source))]
        }
        var blocks: [MarkdownBlock] = []
        var fallbackID = -1
        var identities = Set<Int>()
        for run in parsed.runs {
            if Task.isCancelled { return [] }
            // Keep only supported attributes. Raw HTML and image URLs never load anything.
            let plain = String(parsed[run.range].characters)
            var text = AttributedString(run.imageURL == nil ? plain : imageAlt(plain))
            if let inline = run.inlinePresentationIntent {
                text.inlinePresentationIntent = inline.intersection([.stronglyEmphasized, .emphasized, .code, .strikethrough])
            }
            if let link = run.link, allowsLink(link) { text.link = link }
            if let intent = run.presentationIntent {
                let path = Array(intent.components.reversed())
                identities.formUnion(path.map(\.identity))
                guard path.count <= 32, identities.count <= 2_000,
                      !path.contains(where: { if case .table(let columns) = $0.kind { return columns.count > 32 }; return false }) else {
                    return [MarkdownBlock(id: 0, kind: .paragraph, text: AttributedString(source))]
                }
                MarkdownBlock.append(text, path: path[...], to: &blocks)
            } else {
                blocks.append(MarkdownBlock(id: fallbackID, kind: .paragraph, text: text))
                fallbackID -= 1
            }
        }
        guard hasImageSyntax else { return blocks }
        let images = imageParagraphs(in: parsed)
        if Task.isCancelled { return [] }
        guard !images.isEmpty else { return blocks }
        func attachReferences(to blocks: inout [MarkdownBlock]) {
            for index in blocks.indices {
                if let references = images[blocks[index].id] {
                    blocks[index].imageReferences = references
                }
                attachReferences(to: &blocks[index].children)
            }
        }
        attachReferences(to: &blocks)
        return blocks
    }

    private static func imageAlt(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{fffc}", with: "")
    }

    private static let unsafeWorkspaceCharacters = CharacterSet.controlCharacters
        .union(CharacterSet(charactersIn: "\\:?#%"))
    private static let unsafeHostCharacters = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        .union(CharacterSet(charactersIn: "/\\?#@%"))

    private static func imageSource(_ url: URL) -> MarkdownImageSource? {
        let value = url.absoluteString
        if value.hasPrefix("asset:") {
            // Historical references must be opaque UUIDs, without URL syntax or escaping.
            guard value.utf8.count == 42, let id = UUID(uuidString: String(value.dropFirst(6))) else { return nil }
            return .asset(id)
        }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        if components.scheme?.lowercased() == "https" {
            // Validate syntax only. The backend decides whether a URL is public and safe to fetch.
            guard let host = components.host, !host.isEmpty,
                  host.rangeOfCharacter(from: unsafeHostCharacters) == nil,
                  components.percentEncodedUser == nil, components.percentEncodedPassword == nil else { return nil }
            if components.rangeOfPort != nil {
                guard let port = components.port, (0...65535).contains(port) else { return nil }
            }
            return .https(value)
        }
        guard components.scheme == nil, components.host == nil,
              components.percentEncodedQuery == nil, components.percentEncodedFragment == nil,
              let decoded = components.percentEncodedPath.removingPercentEncoding else { return nil }
        // Decode once before validating, so escapes cannot hide traversal, an absolute path, or a scheme.
        let scalars = decoded.unicodeScalars
        let path = scalars.starts(with: "./".unicodeScalars) ? String(scalars.dropFirst(2)) : decoded
        guard !path.isEmpty, path.unicodeScalars.first != "~",
              path.rangeOfCharacter(from: unsafeWorkspaceCharacters) == nil else { return nil }
        // Split on literal filesystem separators, even when a combining mark follows one.
        for part in path.unicodeScalars.split(separator: "/", omittingEmptySubsequences: false) {
            if part.isEmpty || part.elementsEqual(".".unicodeScalars) || part.elementsEqual("..".unicodeScalars) { return nil }
        }
        return .workspace(path)
    }

    private static func imageParagraphs(in parsed: AttributedString) -> [Int: [MarkdownImageReference]] {
        // Bound native preview work even for replies with thousands of repeated references.
        var remaining = 64
        var result: [Int: [MarkdownImageReference]] = [:]
        paragraphs: for (intent, range) in parsed.runs[\.presentationIntent] {
            guard remaining > 0 else { break }
            guard let paragraph = intent?.components.first, paragraph.kind == .paragraph else { continue }
            var references: [MarkdownImageReference] = []
            var separated = true
            for run in parsed[range].runs {
                if Task.isCancelled { return [:] }
                guard run.link == nil else { continue paragraphs }
                let inline = run.inlinePresentationIntent ?? []
                let characters = parsed[run.range].characters
                if let url = run.imageURL {
                    guard separated, inline.isEmpty, references.count < remaining,
                          let source = imageSource(url) else { continue paragraphs }
                    let plain = String(characters)
                    // Adjacent empty labels can coalesce into a single native run.
                    let alt = imageAlt(plain)
                    guard !alt.isEmpty || plain == "\u{fffc}" else { continue paragraphs }
                    references.append(MarkdownImageReference(source: source, alt: alt))
                    separated = false
                } else {
                    guard inline.subtracting(.softBreak).isEmpty,
                          characters.allSatisfy(\.isWhitespace) else { continue paragraphs }
                    separated = true
                }
            }
            if !references.isEmpty {
                result[paragraph.identity] = references
                remaining -= references.count
            }
        }
        return result
    }
}
