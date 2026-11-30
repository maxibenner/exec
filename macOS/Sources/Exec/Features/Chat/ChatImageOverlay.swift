import SwiftUI

struct ChatImagePreview {
    let image: NSImage
    let label: String
}

private struct ConversationImagesKey: EnvironmentKey {
    static let defaultValue: ConversationImages? = nil
}

private struct ShowChatImageKey: EnvironmentKey {
    static let defaultValue: (@MainActor (ChatImagePreview) -> Void)? = nil
}

extension EnvironmentValues {
    var conversationImages: ConversationImages? {
        get { self[ConversationImagesKey.self] }
        set { self[ConversationImagesKey.self] = newValue }
    }

    var showChatImage: (@MainActor (ChatImagePreview) -> Void)? {
        get { self[ShowChatImageKey.self] }
        set { self[ShowChatImageKey.self] = newValue }
    }
}

struct ChatImageOverlay: View {
    let preview: ChatImagePreview
    let dismiss: () -> Void
    @FocusState private var cancelFocused: Bool

    var body: some View {
        GeometryReader { geometry in
            let area = CGRect(x: 0, y: 0, width: max(1, geometry.size.width - 48),
                              height: max(1, geometry.size.height - 88))
            let size = NSImage.imageRect(fitting: preview.image.size, in: area).size
            ZStack {
                Color.black.opacity(0.3)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: dismiss)
                    .accessibilityHidden(true)
                VStack(spacing: 12) {
                    Image(nsImage: preview.image).resizable().scaledToFit()
                        .frame(width: size.width, height: size.height)
                        .contentShape(Rectangle())
                        .onTapGesture {} // Only the backdrop dismisses on click.
                        .accessibilityLabel(Text(verbatim: preview.label))
                    Button("Cancel", role: .cancel, action: dismiss)
                        .buttonStyle(.bordered)
                        .tint(nil).accentColor(nil)
                        .keyboardShortcut(.cancelAction)
                        .focused($cancelFocused)
                }
            }
        }
        .onAppear { cancelFocused = true }
        .onExitCommand(perform: dismiss)
    }
}
