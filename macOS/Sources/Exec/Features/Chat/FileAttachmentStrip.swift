import SwiftUI

struct FileAttachmentStrip: View {
    let files: [FileAttachment]
    var scrollsWithTranscript = false
    var remove: ((UUID) -> Void)?

    @Environment(\.showVideo) private var showVideo

    var body: some View {
        AttachmentStripScrollView(scrollsWithTranscript: scrollsWithTranscript) {
            HStack(spacing: 10) {
                ForEach(files) { file in
                    let video = FileAttachment.isVideo(file.name) && (file.staged != nil || file.previewSessionID != nil)
                    let tile = HStack(spacing: 8) {
                        Image(systemName: video ? "film" : "doc").font(.title2).foregroundStyle(.secondary)
                        Text(file.name).font(.callout).lineLimit(2).frame(maxWidth: 160, alignment: .leading)
                    }
                    .padding(.trailing, remove == nil ? 0 : 12)
                    .padding(10)
                    .frame(height: 60)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                    Group {
                        if video, let showVideo {
                            Button { showVideo(file) } label: { tile.contentShape(Rectangle()) }
                                .buttonStyle(.plain)
                        } else { tile }
                    }
                    .overlay(alignment: .topTrailing) {
                        if let remove {
                            AttachmentRemoveButton(name: file.name) { remove(file.id) }
                        }
                    }
                    .help(file.name)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Attached file: \(file.name)")
                }
            }
            .padding(2)
        }
    }
}
