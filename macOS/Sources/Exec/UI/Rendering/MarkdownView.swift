import AppKit
import ExecTranscript
import SwiftUI

extension EnvironmentValues {
    @Entry var allowsDirectMarkdownImageReads = true
}

struct MarkdownView: View {
    private let document: MarkdownText.Document
    private let isStreaming: Bool
    @Environment(\.conversationImages) private var images
    @Environment(\.allowsDirectMarkdownImageReads) private var allowsDirectReads

    init(source: String, cache: MarkdownCache? = nil, isStreaming: Bool = false) {
        self.isStreaming = isStreaming
        // Only mounted rows render. Measure actual Markdown on the first layout,
        // not literal source whose soft breaks may subsequently collapse away.
        document = cache?.document(for: source, isStreaming: isStreaming)
            ?? MarkdownText.document(isStreaming ? StreamingMarkdown.parse(source) : MarkdownDocument.parse(source))
    }

    var body: some View {
        linkedText
            .frame(maxWidth: .infinity, alignment: .leading)
            .environment(\.openURL, OpenURLAction { url in
                MarkdownDocument.allowsLink(url) ? .systemAction : .discarded
            })
    }

    private var linkedText: LinkedText {
        guard !document.imageSources.isEmpty else { return LinkedText(text: document.text, reuseDisplayFit: isStreaming) }
        guard let images else { return LinkedText(text: document.text) }
        var ratios: [MarkdownImageSource: CGFloat] = [:]
        var attachments: [UUID: ImageAttachment] = [:]
        var direct: [MarkdownImageSource: DirectMarkdownImages.State] = [:]
        for source in document.imageSources {
            if case let .asset(id) = source {
                ratios[source] = images.references[id]?.aspectRatio
                attachments[id] = images.attachment(id)
            } else {
                let state = images.direct.state(for: source)
                // A connected loader accepts new paths/URLs, not only references from the session's
                // history. A side transcript may display its cached previews, but cannot initiate I/O.
                if !allowsDirectReads, case .available = state { direct[source] = .unavailable }
                else { direct[source] = state }
                if case let .loaded(image, _) = state, image.size.height > 0 {
                    ratios[source] = image.size.width / image.size.height
                }
            }
        }
        return LinkedText(text: document.text, imageRatios: ratios, imageAttachments: attachments,
                          directImages: direct, directLoader: allowsDirectReads ? images.direct : nil)
    }
}

/// Bounded, width-independent cache. Reflow and remounting reuse rendered text;
/// offscreen messages still have only estimates and do not populate this cache.
@MainActor final class MarkdownCache {
    private let entries = NSCache<NSString, MarkdownText.Document>()
    private let streamingEntries = NSCache<NSString, MarkdownText.Document>()
    init() {
        entries.countLimit = 64; entries.totalCostLimit = 2 * 1024 * 1024
        streamingEntries.countLimit = 8; streamingEntries.totalCostLimit = 2 * 1024 * 1024
    }

    func initialText(for source: String, isStreaming: Bool = false) -> NSAttributedString {
        document(for: source, isStreaming: isStreaming).text
    }

    func document(for source: String, isStreaming: Bool) -> MarkdownText.Document {
        // Separate provisional and canonical entries, even for identical source.
        let cache = isStreaming ? streamingEntries : entries
        let key = source as NSString
        if let cached = cache.object(forKey: key) { return cached }
        let blocks = isStreaming ? StreamingMarkdown.parse(source) : MarkdownDocument.parse(source)
        return store(blocks, for: key, in: cache)
    }

    // Opening a gallery can inspect offscreen candidates, but must not render
    // their attributed documents or populate the width-independent cache.
    func imageReferences(for source: String, isStreaming: Bool = false) -> [MarkdownImageReference] {
        guard source.range(of: "![", options: .literal) != nil else { return [] }
        let cache = isStreaming ? streamingEntries : entries
        if let cached = cache.object(forKey: source as NSString) { return cached.imageReferences }
        let blocks = isStreaming ? StreamingMarkdown.parse(source) : MarkdownDocument.parse(source)
        return MarkdownText.imageReferences(in: blocks)
    }

    func renderedText(for source: String) -> NSAttributedString? {
        entries.object(forKey: source as NSString)?.text
    }

    @discardableResult
    func insert(_ blocks: [MarkdownBlock], for source: String) -> NSAttributedString {
        renderedText(for: source) ?? store(blocks, for: source as NSString, in: entries).text
    }

    private func store(_ blocks: [MarkdownBlock], for key: NSString, in cache: NSCache<NSString, MarkdownText.Document>) -> MarkdownText.Document {
        let document = MarkdownText.document(blocks)
        cache.setObject(document, forKey: key, cost: key.length * 2 + document.text.length * 2)
        return document
    }
}
