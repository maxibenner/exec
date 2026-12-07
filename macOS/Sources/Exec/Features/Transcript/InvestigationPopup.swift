import ExecTranscript
import SwiftUI

/// One selection's card. The presenter supplies the item so its content survives
/// the exit transition, even after the controller has discarded its presentation.
struct InvestigationPopup: View {
    private let content: InvestigationContent?

    init(controller: InvestigationController, item: InvestigationController.Presentation? = nil,
         images: ConversationImages? = nil, workspaceRoot: URL? = nil, windowSize: CGSize,
         mountedTranscript: Binding<TranscriptState?> = .constant(nil),
         onContinue: (() -> Void)? = nil, continuationError: String? = nil) {
        content = (item ?? controller.presentation).map { snapshot in
            let messages: [Message]
            if case let .answer(record) = snapshot.phase { messages = controller.transcriptMessages(for: record) }
            else { messages = [] }
            return InvestigationContent(controller: controller, item: snapshot, answerMessages: messages, images: images,
                                        workspaceRoot: workspaceRoot, windowSize: windowSize, onContinue: onContinue,
                                        continuationError: continuationError, mountedTranscript: mountedTranscript)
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
    let onContinue: (() -> Void)?
    let continuationError: String?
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

    // Only the transcript scrolls. Leave room around the entire reading card.
    private var width: CGFloat { min(560, max(1, windowSize.width - 32)) }
    private var height: CGFloat? {
        if case .question = item.phase { return nil }
        return min(500, max(1, windowSize.height - 32))
    }

    private let transcriptMargin: CGFloat = 12
    private var contentInset: CGFloat {
        if case .question = item.phase { return TranscriptColumn.horizontalInset }
        return transcriptMargin + TranscriptColumn.horizontalInset
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            selection.padding(.horizontal, contentInset)
            if case .question = item.phase {
                questionField.padding(.horizontal, contentInset)
            } else {
                transcriptView.padding(.horizontal, transcriptMargin)
                if case .answer = item.phase, let continuationError {
                    Label {
                        Text(verbatim: continuationError).lineLimit(3)
                    } icon: {
                        Image(systemName: "exclamationmark.circle")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, contentInset)
                }
            }
            actions.padding(.horizontal, contentInset)
        }
        .padding(.vertical, TranscriptColumn.horizontalInset)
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

    private var selection: some View {
        var quote = AttributedString(item.anchor.quote)
        // Highlight the glyph runs, including wrapped lines, instead of filling the text frame.
        quote.backgroundColor = AppColors.systemAccent.opacity(0.24)
        return Text(quote)
            .lineLimit(4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel("Selected text: \(item.anchor.quote)")
    }

    @ViewBuilder private var questionField: some View {
        let field = TextField("Question", text: $draft)
            .focused($focus, equals: .question)
            .onSubmit { controller.submit(draft) }
        if #available(macOS 26.0, *) {
            let shape = RoundedRectangle(cornerRadius: 12)
            field.textFieldStyle(.plain)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .glassEffect(.regular.interactive(), in: shape)
                .overlay {
                    if focus == .question {
                        shape.strokeBorder(AppColors.systemAccent, lineWidth: 1)
                            .allowsHitTesting(false)
                    }
                }
        } else {
            field.textFieldStyle(.roundedBorder)
        }
    }

    private var transcriptView: some View {
        let shape = RoundedRectangle(cornerRadius: 12)
        return TranscriptView(messages: messages, state: transcript, images: images, showsThinkingIndicator: isLoading)
            .background(.background, in: shape)
            .clipShape(shape)
    }

    private var messages: [Message] {
        switch item.phase {
        case .question: []
        case let .loading(query): [queryMessage(query)]
        case let .failed(query, message):
            [queryMessage(query), Message(id: failureID, role: .assistant, text: message, status: .failed)]
        case .answer: answerMessages
        }
    }

    private var isLoading: Bool {
        if case .loading = item.phase { return true }
        return false
    }

    private var canContinue: Bool {
        if case .answer = item.phase { return onContinue != nil }
        return false
    }

    private var actions: some View {
        HStack(spacing: 8) {
            switch item.phase {
            case .question:
                cancelButton
                Spacer(minLength: 0)
                Button("Investigate") { controller.submit(draft) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.allSatisfy(\.isWhitespace))
            case .loading:
                cancelButton
                Spacer(minLength: 0)
                continueButton
            case .failed, .answer:
                Spacer(minLength: 0)
                if case .failed = item.phase {
                    Button("Retry", action: controller.retry).keyboardShortcut(.defaultAction)
                }
                Button("Close", action: controller.dismiss).focused($focus, equals: .close)
                continueButton
            }
        }
    }

    private var cancelButton: some View {
        Button("Cancel", action: controller.dismiss).focused($focus, equals: .cancel)
    }

    private var continueButton: some View {
        Button("Continue in new session") { onContinue?() }
            .buttonStyle(.borderedProminent)
            .tint(AppColors.blue)
            .disabled(!canContinue)
    }

    private func queryMessage(_ query: String) -> Message {
        Message(id: InvestigationRecord.queryMessageID(for: item.id), role: .user, text: query)
    }
}
