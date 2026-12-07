import ImageIO
import SwiftUI

struct AttachmentStrip: View {
    let images: [ImageAttachment]
    var scrollsWithTranscript = false
    var remove: ((UUID) -> Void)?

    var body: some View {
        AttachmentStripScrollView(scrollsWithTranscript: scrollsWithTranscript) {
            HStack(spacing: 10) {
                ForEach(images.indices, id: \.self) { index in
                    let image = images[index]
                    AttachmentThumbnail(attachment: image, origin: .attachments(images, index: index),
                                        hasRemoveButton: remove != nil)
                        .id(image.id)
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

    static func previewLabel(for attachment: ImageAttachment) -> String { "Attached image: \(attachment.name)" }
}

private struct AttachmentThumbnail: View {
    private static let height: CGFloat = 80
    let attachment: ImageAttachment
    let origin: ChatImageOrigin
    let hasRemoveButton: Bool
    @State private var image: NSImage?

    var body: some View {
        let title = AttachmentStrip.previewLabel(for: attachment)
        let preview = image.map { ChatImagePreview(attachment: attachment, image: $0, label: title) }
        ChatImagePreviewButton(preview: preview, origin: origin,
                               removeButtonSize: hasRemoveButton ? ChatRemoveButton.hitSize : 0) {
            Group {
                if let image {
                    Image(nsImage: image).resizable().scaledToFit()
                } else {
                    Image(systemName: "photo")
                }
            }
            .frame(width: width, height: Self.height)
            .background(Color.primary.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: ChatImageAppearance.cornerRadius))
            .accessibilityLabel(Text(verbatim: title))
        }
        .help(attachment.name)
        .task(id: attachment.id) { image = NSImage(data: attachment.data) }
    }

    private var width: CGFloat {
        // The native sent-message strip measures its content before the image task runs.
        guard let source = CGImageSourceCreateWithData(attachment.data as CFData,
                                                       [kCGImageSourceShouldCache: false] as CFDictionary),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = info[kCGImagePropertyPixelHeight] as? Int, height > 0 else { return 100 }
        let orientation = info[kCGImagePropertyOrientation] as? Int ?? 1
        let ratio = (5...8).contains(orientation) ? CGFloat(height) / CGFloat(width) : CGFloat(width) / CGFloat(height)
        // Keep extreme proportions usable without cropping the image.
        return min(640, max(ChatRemoveButton.hitSize, Self.height * ratio))
    }
}
