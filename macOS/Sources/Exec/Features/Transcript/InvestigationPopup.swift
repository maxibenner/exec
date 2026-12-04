import ExecTranscript
import SwiftUI

/// One selection's card. The presenter supplies the item so its content survives
/// the exit transition, even after the controller has discarded its presentation.
struct InvestigationPopup: View {
    private let content: InvestigationContent?

    init(controller: InvestigationController, item: InvestigationController.Presentation? = nil,
         images: ConversationImages? = nil, workspaceRoot: URL? = nil, windowSize: CGSize,
         mountedTranscript: Binding<TranscriptState?> = .constant(nil)) {
        content = (item ?? controller.presentation).map { snapshot in
            let messages: [Message]
            if case let .answer(record, _) = snapshot.phase { messages = controller.transcriptMessages(for: record) }
            else { messages = [] }
            return InvestigationContent(controller: controller, item: snapshot, answerMessages: messages, images: images,
                                        workspaceRoot: workspaceRoot, windowSize: windowSize, mountedTranscript: mountedTranscript)
        }
    }

    var body: some View {
        content.id(content?.item.id).environment(\.investigationScope, nil)
    }
}

private struct InvestigationContent: View {
    let controller: InvestigationController
    let item: InvestigationController.Presentation
    let answerMessages: [Message]
    let images: ConversationImages?
    let workspaceRoot: URL?
    let windowSize: CGSize
    @Binding var mountedTranscript: TranscriptState?
    @State private var transcript = TranscriptState(surface: .investigation)
    @State private var failureID = UUID()
    @State private var draft = ""
    @FocusState private var focus: Focus?

    private enum Focus { case question, cancel, close }
    private var preferredFocus: Focus {
        switch item.phase {
        case .question: .question
        case .loading: .cancel
        case .failed, .answer: .close
        }
    }

    private let inset = TranscriptColumn.horizontalInset

    // Only the transcript scrolls. Leave room around the entire reading card.
    private var width: CGFloat { min(560, max(1, windowSize.width - 32)) }
    private var height: CGFloat? {
        if case .question = item.phase { return nil }
        return min(500, max(1, windowSize.height - 32))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Investigation")
                .font(.title2.weight(.semibold))
                .accessibilityHeading(.h1)
                .padding(.horizontal, inset)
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
                    .focused($focus, equals: .question)
                    .onSubmit { controller.submit(draft) }
                    .padding(.horizontal, inset)
            case let .loading(query):
                TranscriptView(messages: [queryMessage(query)], state: transcript, images: images, showsThinkingIndicator: true)
            case let .failed(query, message):
                TranscriptView(messages: [queryMessage(query), Message(id: failureID, role: .assistant, text: message, status: .failed)],
                               state: transcript, images: images)
            case let .answer(_, saved):
                TranscriptView(messages: answerMessages, state: transcript, images: images)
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
        .background { MediaPopupAppearance.background }
        .contentShape(MediaPopupAppearance.shape)
        .onAppear { mountedTranscript = transcript }
        .onDisappear {
            transcript.closePreview(restoringFocus: false)
            if mountedTranscript === transcript { mountedTranscript = nil }
        }
        .onChange(of: workspaceRoot, initial: true) { transcript.workspaceRoot = workspaceRoot }
        .onChange(of: preferredFocus, initial: true) { focus = preferredFocus }
    }

    private func queryMessage(_ query: String) -> Message {
        Message(id: item.id, role: .user, text: query)
    }

    private var cancelButton: some View {
        Button("Cancel", action: controller.dismiss).focused($focus, equals: .cancel)
    }

    private var closeButton: some View {
        Button("Close", action: controller.dismiss).focused($focus, equals: .close)
    }
}
