import ExecTranscript
import SwiftUI

struct UserMessageBubble: View {
    struct QueuedAction {
        let isEnabled: Bool
        let cancel: () -> Void
    }

    let message: Message
    var queuedAction: QueuedAction?

    private var isQueued: Bool { queuedAction != nil }
    private var hasAttachments: Bool { !message.images.isEmpty || !message.files.isEmpty }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 14, style: .continuous) }

    var body: some View {
        HStack {
            Spacer(minLength: 40)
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
                if isQueued {
                    QueuedBubbleText(text: message.text).equatable()
                        .padding(.leading, hasAttachments ? 2 : 0) // Match the strip’s content inset.
                } else {
                    LinkedText(source: AttributedString(message.text), foregroundColor: .white)
                }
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

private struct QueuedBubbleText: View, Equatable {
    let text: String

    var body: some View {
        LinkedText(source: AttributedString(text), fitsContentWidth: true)
    }
}
