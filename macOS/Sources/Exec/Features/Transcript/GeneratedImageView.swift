import SwiftUI
import ImageIO
import UniformTypeIdentifiers

struct GeneratedImageView: View {
    static let previewLabel = "Generated image"
    let attachment: ImageAttachment

    var body: some View {
        if let image = NSImage(data: attachment.data) {
            ToolImageView(preview: ChatImagePreview(attachment: attachment, image: image, label: Self.previewLabel))
        }
    }
}

struct ToolImageView: View {
    let preview: ChatImagePreview
    var maxHeight: CGFloat = 480
    var cornerRadius = ChatImageAppearance.cornerRadius

    var body: some View {
        ChatImagePreviewButton(preview: preview, origin: .tool) {
            Image(nsImage: preview.image).resizable().scaledToFit()
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
                .frame(maxHeight: maxHeight)
                .accessibilityLabel(Text(verbatim: preview.label))
        }
    }
}

// Never hand arbitrary file formats to NSImage for a PNG/JPEG publication.
extension ChatImagePreview {
    init?(published attachment: ImageAttachment, label: String) {
        guard let source = CGImageSourceCreateWithData(attachment.data as CFData, nil),
              let type = CGImageSourceGetType(source) as String?,
              (attachment.mediaType == "image/png" && type == UTType.png.identifier) ||
                  (attachment.mediaType == "image/jpeg" && type == UTType.jpeg.identifier),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        self.init(attachment: attachment, image: NSImage(cgImage: cgImage, size: .zero), label: label)
    }
}
