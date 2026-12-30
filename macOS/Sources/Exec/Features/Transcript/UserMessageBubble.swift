import ExecTranscript
import SwiftUI

struct UserMessageBubble: View {
    struct QueuedAction {
        let isEnabled: Bool
        let cancel: () -> Void
    }

    @Environment(\.compactTranscript) private var compact
    let message: Message
    var queuedAction: QueuedAction?

    private var isQueued: Bool { queuedAction != nil }
    private var hasAttachments: Bool { !message.images.isEmpty || !message.files.isEmpty }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 14, style: .continuous) }

    var body: some View {
        HStack {
            Spacer(minLength: compact ? 0 : 40)
            bubbleContents
                .foregroundStyle(isQueued ? Color.primary : .white)
                .background {
                    if isQueued {
                        // The queue floats over transcript rows; give the header tint its usual chat backdrop.
                        shape.fill(ToolCardAppearance.fill)
                            .background(.background, in: shape)
                            .overlay { shape.strokeBorder(ToolCardAppearance.outline) }
                    } else {
                        shape.fill(AppColors.systemAccent)
                    }
                }
                .anchorPreference(key: TranscriptCursorOverlayBounds.self, value: .bounds) { isQueued ? [$0] : [] }
                .frame(maxWidth: 600, alignment: .trailing)
                .accessibilityElement(children: .contain)
                .accessibilityLabel(accessibilityTitle)
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    @ViewBuilder private var bubbleContents: some View {
        if let queuedAction {
            HStack(alignment: .top, spacing: 4) {
                messageContents
                ChatRemoveButton(label: "Cancel queued message", role: .destructive, delaysDimming: true,
                                 action: queuedAction.cancel)
                    .disabled(!queuedAction.isEnabled)
            }
        } else {
            messageContents
        }
    }

    private var messageContents: some View {
        VStack(alignment: isQueued && hasAttachments ? .leading : .trailing, spacing: 8) {
            if !message.images.isEmpty {
                AttachmentStrip(images: message.images, scrollsWithTranscript: !isQueued)
            }
            if !message.files.isEmpty {
                FileAttachmentStrip(files: message.files, scrollsWithTranscript: !isQueued)
            }
            if !message.text.isEmpty {
                UserBubbleText(text: message.text, pasteRanges: message.pasteRanges, isQueued: isQueued)
                    .equatable()
                    .padding(.leading, isQueued && hasAttachments ? 2 : 0) // Match the strip’s content inset.
            }
        }
        .padding(isQueued ? .leading : .horizontal, 12)
        .padding(.vertical, 8)
    }

    private var accessibilityTitle: Text {
        if !isQueued { return Text("You: \(message.text)") }
        if message.text.isEmpty { return Text("Queued message") }
        return Text("Queued: \(message.text)")
    }
}

struct UserBubbleText: View, Equatable {
    let text: String
    let pasteRanges: [MessagePasteRange]
    let isQueued: Bool

    var body: some View {
        LinkedText(text: rendered, fitsContentWidth: isQueued)
    }

    var rendered: NSAttributedString {
        let color: NSColor = isQueued ? .labelColor : .white
        guard !pasteRanges.isEmpty, let draft = compactDraft() else {
            return LinkedText.attributed(AttributedString(text), foregroundColor: color)
        }
        return draft.attributedString(font: .systemFont(ofSize: NSFont.systemFontSize), foregroundColor: color,
                                      paragraphStyle: LinkedText.bodyParagraphStyle)
    }

    // Metadata is optional decoration. A bad range must never hide or change the message.
    private func compactDraft() -> ComposerDraft? {
        let bytes = text.utf8
        let count = bytes.count
        var previousEnd = 0
        var parts: [ComposerDraft.Part] = []
        func slice(_ from: Int, _ to: Int) -> String? {
            let start = bytes.index(bytes.startIndex, offsetBy: from)
            let end = bytes.index(bytes.startIndex, offsetBy: to)
            guard let lower = start.samePosition(in: text.unicodeScalars),
                  let upper = end.samePosition(in: text.unicodeScalars) else { return nil }
            return String(text.unicodeScalars[lower..<upper])
        }
        for range in pasteRanges {
            guard range.start >= previousEnd, range.start <= count, range.length > 0,
                  range.length <= count - range.start else { return nil }
            let end = range.start + range.length
            guard let prefix = slice(previousEnd, range.start), let paste = slice(range.start, end) else { return nil }
            if !prefix.isEmpty { parts.append(.text(prefix)) }
            parts.append(.paste(paste))
            previousEnd = end
        }
        guard let suffix = slice(previousEnd, count) else { return nil }
        if !suffix.isEmpty { parts.append(.text(suffix)) }
        return ComposerDraft(parts: parts)
    }
}
