import SwiftUI

struct GeneratedImageView: View {
    let attachment: ImageAttachment

    var body: some View {
        if let image = NSImage(data: attachment.data) {
            ToolImageView(preview: ChatImagePreview(attachment: attachment, image: image, label: "Generated image"))
        }
    }
}

struct ToolImageView: View {
    let preview: ChatImagePreview

    var body: some View {
        ChatImagePreviewButton(preview: preview) {
            Image(nsImage: preview.image).resizable().scaledToFit()
                .clipShape(RoundedRectangle(cornerRadius: ChatImageAppearance.cornerRadius))
                .frame(maxHeight: 480)
                .accessibilityLabel(Text(verbatim: preview.label))
        }
    }
}
