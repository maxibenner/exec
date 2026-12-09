import SwiftUI

struct SystemPromptSettingsView: View {
    let store: ChatLibrary
    @State private var draft: String?
    @State private var saveError: String?

    private var promptText: Binding<String> {
        Binding(get: { draft ?? store.systemPrompt }, set: { text in
            // While a save is pending, typing the previous prompt is a new edit.
            draft = text == store.systemPrompt && !store.savingSystemPrompt ? nil : text
        })
    }

    var body: some View {
        // A grouped Form lets the TextEditor size to its document, then competes
        // with it for scrolling as lines wrap. Give the editor one viewport.
        VStack(alignment: .trailing, spacing: 8) {
            TextEditor(text: promptText)
                .font(.body)
                .scrollContentBackground(.hidden)
                .frame(minHeight: 260, maxHeight: .infinity)
                .padding(10)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .accessibilityLabel("System prompt")
            Button("Save", action: save)
                .disabled(store.savingSystemPrompt || (draft ?? store.systemPrompt) == store.systemPrompt)
        }
        .padding(20)
        .onChange(of: store.systemPrompt) { _, saved in
            if draft == saved { draft = nil }
        }
        .alert("Couldn’t Save System Prompt", isPresented: Binding(
            get: { saveError != nil }, set: { if !$0 { saveError = nil } }
        )) {
            Button("OK", role: .cancel) { saveError = nil }
        } message: {
            Text(saveError ?? "")
        }
    }

    private func save() {
        guard let draft, draft != store.systemPrompt, !store.savingSystemPrompt else { return }
        Task {
            do { try await store.saveSystemPrompt(draft) }
            catch { saveError = error.localizedDescription }
            if self.draft == store.systemPrompt { self.draft = nil }
        }
    }
}
