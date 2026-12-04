import ExecTranscript
import SwiftUI

/// The conversation owns the sheet and session binding, but not the sheet's transcript state.
struct InvestigationPopup: View {
    let controller: InvestigationController
    var images: ConversationImages?
    var workspaceRoot: URL?
    var windowSize: CGSize?

    var body: some View {
        if let item = controller.presentation {
            InvestigationContent(controller: controller, item: item, images: images,
                                 workspaceRoot: workspaceRoot, windowSize: windowSize)
                .environment(\.investigationScope, nil)
                .id(item.id) // A fresh draft, scroll position and preview for each selection.
        }
    }
}

private struct InvestigationContent: View {
    let controller: InvestigationController
    let item: InvestigationController.Presentation
    let images: ConversationImages?
    let workspaceRoot: URL?
    let windowSize: CGSize?
    @State private var transcript = TranscriptState(surface: .investigation)
    @State private var failureID = UUID()
    @State private var draft = ""
    @FocusState private var fieldFocused: Bool

    private let inset = TranscriptColumn.horizontalInset

    // Bound the entire sheet, not just its answer: a wrapped quote and the actions
    // must fit even in a small detached window. Only the transcript scrolls.
    private var width: CGFloat {
        let available = max(1, windowSize?.width ?? 592)
        // A media preview uses the session window's space, not the reading column's cap.
        return transcript.preview == nil ? min(560, max(1, available - 32)) : available
    }
    private var height: CGFloat? {
        if case .question = item.phase { return nil }
        let available = max(1, windowSize?.height ?? 532)
        return transcript.preview == nil ? min(500, max(1, available - 32)) : available
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Investigation").font(.headline).padding(.horizontal, inset)
            Text(verbatim: item.anchor.quote)
                .foregroundStyle(.secondary)
                .lineLimit(4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(ToolCardAppearance.fill, in: .rect(cornerRadius: ToolCardAppearance.cornerRadius))
                .accessibilityLabel("Selected text: \(item.anchor.quote)")
                .padding(.horizontal, inset)

            switch item.phase {
            case .question:
                TextField("Question", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .focused($fieldFocused)
                    .onSubmit { controller.submit(draft) }
                    .onAppear { fieldFocused = true }
                    .padding(.horizontal, inset)
            case let .loading(query):
                TranscriptView(messages: [queryMessage(query)], state: transcript, images: images, showsThinkingIndicator: true)
            case let .failed(query, message):
                TranscriptView(messages: [queryMessage(query), Message(id: failureID, role: .assistant, text: message, status: .failed)],
                               state: transcript, images: images)
            case let .answer(record, saved):
                TranscriptView(messages: controller.transcriptMessages(for: record), state: transcript, images: images)
                if !saved { Text("Couldn’t save this investigation.").foregroundStyle(.secondary).padding(.horizontal, inset) }
            }
            HStack {
                Spacer()
                switch item.phase {
                case .question:
                    cancelButton
                    Button("Investigate") { controller.submit(draft) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(draft.allSatisfy(\.isWhitespace))
                case .loading:
                    cancelButton
                case .failed:
                    closeButton
                    Button("Retry", action: controller.retry).keyboardShortcut(.defaultAction)
                case .answer:
                    closeButton
                }
            }
            .padding(.horizontal, inset)
        }
        .padding(.vertical, inset)
        .frame(width: width, height: height, alignment: .topLeading)
        .transcriptMediaOverlay(state: transcript)
        .onChange(of: workspaceRoot, initial: true) { transcript.workspaceRoot = workspaceRoot }
        .onExitCommand {
            if let preview = transcript.preview { preview.dismiss() }
            else { controller.dismiss() }
        }
    }

    private func queryMessage(_ query: String) -> Message {
        Message(id: item.id, role: .user, text: query)
    }

    private var cancelButton: some View {
        Button("Cancel", role: .cancel, action: controller.dismiss).keyboardShortcut(.cancelAction)
    }

    private var closeButton: some View {
        Button("Close", action: controller.dismiss).keyboardShortcut(.cancelAction)
    }
}
