import SwiftUI

struct AttachmentStrip: View {
    let images: [ImageAttachment]
    var scrollsWithTranscript = false
    var remove: ((UUID) -> Void)?

    var body: some View {
        AttachmentStripScrollView(scrollsWithTranscript: scrollsWithTranscript) {
            HStack(spacing: 10) {
                ForEach(images) { image in
                    AttachmentThumbnail(attachment: image, hasRemoveButton: remove != nil)
                        .overlay(alignment: .topTrailing) {
                            if let remove {
                                AttachmentRemoveButton(name: image.name, overlaysImage: true) { remove(image.id) }
                            }
                        }
                }
            }
            .padding(2)
        }
    }
}

private struct AttachmentThumbnail: View {
    let attachment: ImageAttachment
    let hasRemoveButton: Bool
    @State private var image: NSImage?

    var body: some View {
        let title = "Attached image: \(attachment.name)"
        let preview = image.map { ChatImagePreview(attachment: attachment, image: $0, label: title) }
        ChatImagePreviewButton(preview: preview, removeButtonSize: hasRemoveButton ? ChatRemoveButton.hitSize : 0) {
            Group {
                if let image {
                    Image(nsImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: "photo")
                }
            }
            .frame(width: 100, height: 80)
            .background(Color.primary.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: ChatImageAppearance.cornerRadius))
            .accessibilityLabel(Text(verbatim: title))
        }
        .help(attachment.name)
        .task(id: attachment.id) { image = NSImage(data: attachment.data) }
    }
}
