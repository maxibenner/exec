#if SELECTION_LOUPE
import AppKit
import SwiftUI

struct SelectionLoupeDemo: View {
    @State private var transcript = TranscriptState()
    @State private var sessionID = UUID()
    @State private var messages = [
        Message(id: UUID(), role: .user, text: "I’m planning a quiet weekend in Kyoto. Can you suggest somewhere to start?"),
        Message(id: UUID(), role: .assistant, text: """
        Start at the Philosopher’s Path early in the morning. The canal-side walk runs through a residential neighborhood, and the small bridges make it easy to pause or take a detour.

        From there, head toward Nanzen-ji. The brick aqueduct behind the temple is a surprising contrast to the wooden gates. Leave a little time to explore the side streets on your way back.
        """),
        Message(id: UUID(), role: .user, text: "What if it rains? I’d still like to spend some time outdoors without rushing."),
        Message(id: UUID(), role: .assistant, text: """
        Keep the canal walk if it’s only drizzling, then stop for tea. If the rain gets heavier, swap the longer walk for a covered market and save the temple grounds for a break in the weather.
        """)
    ]

    var body: some View {
        let controller = transcript.investigations
        VStack(spacing: 0) {
            Text("Drag across wrapped text in either direction, or release in the blank space after a line.")
                .foregroundStyle(.secondary)
                .font(.subheadline)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            Divider()
            TranscriptView(messages: messages, state: transcript)
        }
        .frame(minWidth: 480, minHeight: 420)
        .investigationLoupe(transcript: transcript)
        .mediaPopup(item: { controller.presentation }, dismiss: controller.dismiss) { item, size in
            InvestigationPopup(controller: controller, item: item, windowSize: size)
        }
        .transcriptMediaOverlay(state: transcript)
        .onExitCommand(perform: controller.dismiss)
        .task { await LoupeProbe.run(controller, transcript: transcript) }
        .onAppear {
            controller.bind(sessionID: sessionID) { quote, _ in
                "This is a local demo response. The Investigate popup received the selected text: \(quote)"
            }
        }
    }
}
#endif
