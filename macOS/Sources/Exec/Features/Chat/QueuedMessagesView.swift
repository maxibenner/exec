import ExecTranscript
import SwiftUI

struct QueuedMessagesView: View {
    @Environment(\.compactTranscript) private var compact
    let messages: [Message]
    var investigations: InvestigationController? = nil
    let canCancel: Bool
    let cancel: (UUID) -> Void

    var body: some View {
        VStack(spacing: 6) {
            ForEach(messages) { message in
                UserMessageBubble(message: message, queuedAction: .init(isEnabled: canCancel) {
                    cancel(message.id)
                })
                // Keep the quote address when this queued message becomes a transcript row.
                .environment(\.investigationScope, investigations.map {
                    InvestigationScope(controller: $0, messageID: message.id, surface: "body")
                })
            }
        }
        .padding(.top, 8)
        .frame(maxWidth: TranscriptColumn.maxWidth)
        .padding(.horizontal, compact ? TranscriptColumn.compactInset : TranscriptColumn.horizontalInset)
        .frame(maxWidth: .infinity)
        .fixedSize(horizontal: false, vertical: true)
    }
}
