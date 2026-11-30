import Foundation

public struct MarkdownImageReference: Sendable, Equatable {
    public let id: UUID
    public let alt: String
}

/// Foundation supplies Markdown syntax; this tree retains block layout that Text alone ignores.
public struct MarkdownBlock: Identifiable, Sendable {
    public let id: Int
    public let kind: PresentationIntent.Kind
    public var text = AttributedString()
    public var children: [MarkdownBlock] = []
    /// Managed images for an image-only paragraph. `text` retains the plain alt text for fallback.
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
        let hasManagedImages = source.contains("asset:")
        // Source positions keep adjacent image nodes with the same destination distinct.
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .full,
            failurePolicy: .returnPartiallyParsedIfPossible, appliesSourcePositionAttributes: hasManagedImages)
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
        guard hasManagedImages else { return blocks }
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

    private static func managedID(_ url: URL) -> UUID? {
        let value = url.absoluteString
        // Don't use URL.path, which can hide percent escapes or URL structure.
        guard value.utf8.count == 42, value.hasPrefix("asset:") else { return nil }
        return UUID(uuidString: String(value.dropFirst(6)))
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
                          let id = managedID(url) else { continue paragraphs }
                    let plain = String(characters)
                    // Adjacent empty labels can coalesce into a single native run.
                    let alt = imageAlt(plain)
                    guard !alt.isEmpty || plain == "\u{fffc}" else { continue paragraphs }
                    references.append(MarkdownImageReference(id: id, alt: alt))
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
