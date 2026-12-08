import AppKit
import ExecTranscript

/// A snapshot for one open preview. Indexing never mounts rows, decodes images,
/// or asks the direct loader to fetch anything.
@MainActor enum TranscriptImageGallery {
    static func attachmentStrip(_ attachments: [ImageAttachment], index: Int) -> ChatImageGallery? {
        guard attachments.indices.contains(index), !attachments[index].data.isEmpty else { return nil }
        var selected = 0
        var items: [ChatImageGalleryItem] = []
        for (offset, attachment) in attachments.enumerated() where !attachment.data.isEmpty {
            if offset == index { selected = items.count }
            items.append(.attachment(attachment, label: AttachmentStrip.previewLabel(for: attachment)))
        }
        return ChatImageGallery(items: items, index: selected)
    }

    static func build(from projection: TranscriptProjection, state: TranscriptState, images: ConversationImages?,
                      rowID: UUID, origin: ChatImageOrigin) -> ChatImageGallery? {
        switch origin {
        case .tool, .markdown: break
        case .standalone, .attachments: return nil
        }
        let allowsReads = state.surface == .conversation
        var items: [ChatImageGalleryItem] = []
        var selection: Int?

        func append(_ item: ChatImageGalleryItem, row id: UUID, markdownIndex: Int? = nil) {
            if id == rowID {
                switch origin {
                case .tool where markdownIndex == nil: selection = items.count
                case .markdown(let index) where markdownIndex == index: selection = items.count
                default: break
                }
            }
            items.append(item)
        }

        func appendMarkdown(_ source: String, row id: UUID, isStreaming: Bool = false) {
            guard let images else { return }
            let references = state.markdown.imageReferences(for: source, isStreaming: isStreaming)
            // Count rendered occurrences before filtering. The clicked cell uses
            // these same offsets even if earlier tiles are placeholders.
            for (index, reference) in references.enumerated() {
                guard let item = markdownItem(reference, images: images, allowsReads: allowsReads) else { continue }
                append(item, row: id, markdownIndex: index)
            }
        }

        for row in projection {
            switch row {
            case .message(let message):
                guard message.compaction == nil else { continue }
                if let output = message.transcriptToolOutput, let item = toolItem(output) {
                    append(item, row: row.id)
                } else if message.role == .assistant {
                    appendMarkdown(message.text, row: row.id, isStreaming: message.status == .streaming)
                }
            case .card(let id, let call, let message, _, _):
                guard let result = message.toolResult,
                      ToolHistoryCard.isExpanded(cardID: id, result: result, state: state) else { continue }
                if call.name == "delegate" {
                    appendMarkdown(result.text, row: id)
                } else if call.name == "web_search", let search = result.webSearch {
                    appendMarkdown(search.answer, row: id)
                }
            case .run: break
            }
        }
        guard let selection else { return nil }
        return ChatImageGallery(items: items, index: selection)
    }

    private static func markdownItem(_ reference: MarkdownImageReference, images: ConversationImages,
                                     allowsReads: Bool) -> ChatImageGalleryItem? {
        let source = reference.source
        if case .asset(let id) = source {
            guard let attachment = images.attachment(id), !attachment.data.isEmpty else { return nil }
            return .attachment(attachment, label: reference.alt.isEmpty ? attachment.name : reference.alt,
                               aspectRatio: images.references[id]?.aspectRatio)
        }
        let aspectRatio: CGFloat?
        switch images.direct.state(for: source) {
        case let .loaded(image, _):
            let size = image.size
            aspectRatio = size.width > 0 && size.height > 0 ? size.width / size.height : nil
        case .available, .loading:
            guard allowsReads else { return nil }
            aspectRatio = nil
        case .unavailable: return nil
        }
        return .direct(source, label: reference.alt.isEmpty ? "Image" : reference.alt,
                       loader: images.direct, allowsRead: allowsReads, aspectRatio: aspectRatio)
    }

    private static func toolItem(_ output: Message.ToolOutput) -> ChatImageGalleryItem? {
        // Use the same typed payload as the row. Byte validation happens on
        // selection, not while collecting potentially large offscreen images.
        switch output {
        case .generated(let attachment) where !attachment.data.isEmpty:
            return .attachment(attachment, label: GeneratedImageView.previewLabel)
        case .shown(let shown):
            guard let attachment = shown.attachment, !attachment.data.isEmpty,
                  attachment.mediaType == "image/png" || attachment.mediaType == "image/jpeg" else { return nil }
            return .attachment(attachment, label: shown.title, published: true)
        default: return nil
        }
    }
}
