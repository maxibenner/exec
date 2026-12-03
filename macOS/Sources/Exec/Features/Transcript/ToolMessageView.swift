import SwiftUI

struct ToolMessageView: View {
    let output: Message.ToolOutput
    let state: TranscriptState
    let message: Message

    var body: some View {
        switch output {
        case .compaction:
            CompactionMessageView(status: message.status)
        case .visual(let widget):
            visualPreview(state.visual(for: message.id, widget: widget))
        case .shown(let shown):
            if let attachment = shown.attachment, let preview = ChatImagePreview(published: attachment, label: shown.title) {
                ToolImageView(preview: preview, maxHeight: CGFloat(shown.preferredHeight), cornerRadius: 0)
                    .accessibilityHint(Text(verbatim: shown.summary))
            } else {
                Text(verbatim: shown.summary)
            }
        case .generated(let attachment):
            GeneratedImageView(attachment: attachment)
        case .screenshot(let attachment):
            if let image = NSImage(data: attachment.data) {
                ToolImageView(preview: ChatImagePreview(attachment: attachment, image: image, label: "Captured screenshot"))
            }
        }
    }

    @ViewBuilder private func visualPreview(_ visual: TranscriptVisual) -> some View {
        let mount = TranscriptVisualMount(visual: visual).frame(maxWidth: .infinity)
        if let live = visual.live, state.readIllustrationSource != nil {
            VStack(alignment: .leading, spacing: 4) {
                LiveIllustrationView(live: live) { [weak state] publicationID, name in
                    guard let read = state?.readIllustrationSource else { throw CancellationError() }
                    return try await read(publicationID, name)
                }
                mount
            }
        } else {
            mount
        }
    }

}

struct ToolSection<Content: View>: View {
    let title: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let title {
                Text(verbatim: title).font(.caption).foregroundStyle(.secondary)
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
