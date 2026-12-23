import SwiftUI

struct ToolMessageView: View {
    let output: Message.ToolOutput
    let state: TranscriptState

    var body: some View {
        switch output {
        case .site(let site):
            TranscriptSiteView(site: site, state: state)
                .id(site.messageID)
        case .generated(let attachment):
            GeneratedImageView(attachment: attachment)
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
