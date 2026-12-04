import SwiftUI

/// Sheet content only. The transcript owns `.sheet(isPresented:)` and the session binding.
struct InvestigationPopup: View {
    let controller: InvestigationController

    var body: some View {
        if let item = controller.presentation {
            InvestigationContent(controller: controller, item: item)
                .environment(\.investigationScope, nil) // The popup is never itself a transcript surface.
                .id(item.id) // Don't carry a draft or scroll position to a different selection.
        }
    }
}

private struct InvestigationContent: View {
    let controller: InvestigationController
    let item: InvestigationController.Presentation
    @State private var draft = ""
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Investigation").font(.headline)
            Text(verbatim: item.anchor.quote)
                .foregroundStyle(.secondary)
                .lineLimit(4)
                .padding(.leading, 10)
                .overlay(alignment: .leading) { Rectangle().fill(.separator).frame(width: 2) }
                .accessibilityLabel("Selected text: \(item.anchor.quote)")

            if case .question = item.phase {
                TextField("Question", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .focused($fieldFocused)
                    .onSubmit { controller.submit(draft) }
                    .onAppear { fieldFocused = true }
            } else {
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) { result }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.trailing, 6)
                }
                .frame(height: 270)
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
        }
        .padding(22)
        .frame(width: 480, alignment: .leading)
        .onExitCommand(perform: controller.dismiss)
    }

    @ViewBuilder private var result: some View {
        switch item.phase {
        case .question:
            EmptyView()
        case let .loading(query):
            queryBubble(query)
            ProgressView().controlSize(.small).accessibilityLabel("Investigating")
        case let .failed(query, message):
            queryBubble(query)
            LinkedText(source: AttributedString(message))
        case let .answer(record, saved):
            queryBubble(record.query)
            MarkdownView(source: record.answer)
                .environment(\.conversationImages, nil)
            if !saved { Text("Couldn’t save this investigation.").foregroundStyle(.secondary) }
        }
    }

    private func queryBubble(_ query: String) -> some View {
        UserMessageBubble(message: Message(id: item.id, role: .user, text: query))
    }

    private var cancelButton: some View {
        Button("Cancel", role: .cancel, action: controller.dismiss).keyboardShortcut(.cancelAction)
    }

    private var closeButton: some View {
        Button("Close", action: controller.dismiss).keyboardShortcut(.cancelAction)
    }
}
