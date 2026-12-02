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
            let visual = state.visual(for: message.id, widget: widget)
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: visual.widget.title).font(.headline)
                visualPreview(visual)
            }
        case .shown(let shown):
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: shown.title).font(.headline)
                if let attachment = shown.attachment, let preview = ChatImagePreview(published: attachment, label: shown.title) {
                    ToolImageView(preview: preview, maxHeight: CGFloat(shown.preferredHeight)).accessibilityHint(Text(verbatim: shown.summary))
                } else {
                    Text(verbatim: shown.summary)
                }
            }
        case .generated(let attachment):
            GeneratedImageView(attachment: attachment)
        case .screenshot(let attachment):
            if let image = NSImage(data: attachment.data) {
                ToolImageView(preview: ChatImagePreview(attachment: attachment, image: image, label: "Captured screenshot"))
            }
        }
    }

    private func visualPreview(_ visual: TranscriptVisual) -> some View {
        TranscriptVisualMount(visual: visual)
            .frame(maxWidth: .infinity)
            .frame(height: visual.inlineHeight)
            .clipShape(.rect(cornerRadius: ChatImageAppearance.cornerRadius))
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
