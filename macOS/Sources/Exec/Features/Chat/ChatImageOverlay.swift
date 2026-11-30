import AppKit
import ImageIO
import Observation
import SwiftUI
import UniformTypeIdentifiers

enum ChatImageAppearance {
    static let cornerRadius: CGFloat = 12
}

struct ChatImagePreview {
    let image: NSImage
    let label: String
    let data: Data
    let filename: String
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
    @State private var download = ChatImageDownload()

    var body: some View {
        GeometryReader { geometry in
            let inset: CGFloat = 16
            let margin: CGFloat = 24
            let spacing = MediaPopupAppearance.actionGap
            let actionsHeight = PreviewActionStyle.height
            let width = max(1, geometry.size.width - 2 * (inset + margin))
            let height = max(1, geometry.size.height - 2 * (inset + margin) - spacing - actionsHeight)
            let area = CGRect(x: 0, y: 0, width: min(width, preview.image.size.width), height: height)
            let size = NSImage.imageRect(fitting: preview.image.size, in: area).size

            ZStack {
                Color.black.opacity(0.3)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: dismiss)
                    .accessibilityHidden(true)
                VStack(spacing: spacing) {
                    Image(nsImage: preview.image).resizable().scaledToFit()
                        .frame(width: size.width, height: size.height)
                        .clipShape(.rect(cornerRadius: ChatImageAppearance.cornerRadius))
                        .accessibilityLabel(Text(verbatim: preview.label))
                    actions
                        .frame(height: actionsHeight)
                }
                .frame(width: max(size.width, min(width, 200)))
                .padding(inset)
                .background {
                    MediaPopupAppearance.background
                        .contentShape(MediaPopupAppearance.shape)
                        .onTapGesture {} // Clicking the card is not an outside click.
                }
            }
        }
        .background(WindowReference { download.setWindow($0) })
        .onAppear { cancelFocused = true }
        .onDisappear { download.cancel() }
        .onExitCommand(perform: dismiss)
        .onChange(of: download.isPresenting) { _, isPresenting in
            if !isPresenting { cancelFocused = true }
        }
        .alert("Couldn't Download Image", isPresented: Binding(
            get: { download.error != nil },
            set: { if !$0 { download.error = nil } }
        ), presenting: download.error) { _ in
            Button("OK", role: .cancel) { cancelFocused = true }
        } message: { error in
            Text(verbatim: error)
        }
    }

    private var actions: some View {
        HStack(spacing: 8) {
            Spacer(minLength: 0)
            Button("Cancel", role: .cancel, action: dismiss)
                .buttonStyle(PreviewActionStyle(prominent: false))
                .keyboardShortcut(.cancelAction)
                .focused($cancelFocused)
            Button("Download") { download.begin(preview) }
                .buttonStyle(PreviewActionStyle(prominent: true))
                .keyboardShortcut(.defaultAction)
                .disabled(download.isPresenting)
        }
    }
}

private struct PreviewActionStyle: ButtonStyle {
    static let height: CGFloat = 26
    let prominent: Bool
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: NSFont.systemFontSize))
            .foregroundStyle(prominent ? .white : .primary)
            .padding(.horizontal, 12)
            .frame(height: Self.height)
            .background(prominent ? AppColors.blue : Color.primary.opacity(0.08), in: .rect(cornerRadius: 6))
            .opacity(!isEnabled ? 0.45 : (configuration.isPressed ? 0.75 : 1))
    }
}

@MainActor @Observable
private final class ChatImageDownload {
    @ObservationIgnored private weak var window: NSWindow?
    private var panel: NSSavePanel?
    var error: String?
    var isPresenting: Bool { panel != nil }

    func setWindow(_ window: NSWindow?) {
        if self.window !== window { cancel() }
        self.window = window
    }

    func begin(_ preview: ChatImagePreview) {
        guard panel == nil else { return }
        guard let file = ChatImageDownloadFile(data: preview.data, filename: preview.filename) else {
            error = "The original image is not a PNG or JPEG."
            return
        }
        guard let window, window.attachedSheet == nil else {
            error = "The save dialog couldn't open in this window."
            return
        }

        let panel = NSSavePanel()
        panel.allowedContentTypes = [file.type]
        panel.allowsOtherFileTypes = false
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = file.filename
        self.panel = panel
        panel.beginSheetModal(for: window) { [weak self, weak panel] response in
            guard let self, let panel, self.panel === panel else { return }
            self.panel = nil
            guard response == .OK else { return }
            guard let url = panel.url else {
                self.error = "The save dialog did not return a destination."
                return
            }
            do {
                try file.write(to: url)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    func cancel() {
        guard let panel else { return }
        self.panel = nil // Ignore the completion from a disappearing preview.
        panel.cancel(nil)
    }
}

private struct ChatImageDownloadFile {
    private let data: Data
    let type: UTType
    let filename: String

    init?(data: Data, filename: String) {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let identifier = CGImageSourceGetType(source) as String?,
              let type = UTType(identifier), type == .png || type == .jpeg,
              let preferredExtension = type.preferredFilenameExtension else { return nil }

        let leaf = filename.components(separatedBy: CharacterSet(charactersIn: "/\\")).last ?? ""
        let trim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "."))
        let invalid = CharacterSet.controlCharacters.union(.newlines).union(.init(charactersIn: ":"))
        let name = leaf.components(separatedBy: invalid)
            .joined(separator: "_").trimmingCharacters(in: trim) as NSString
        let proposedExtension = name.pathExtension.lowercased()
        let ext = type == .jpeg && proposedExtension == "jpg" ? "jpg" : preferredExtension
        let stem = name.deletingPathExtension.trimmingCharacters(in: trim)
        // Bound the suggestion in bytes, leaving room for the real extension.
        let boundedStem = String(decoding: stem.utf8.prefix(240), as: UTF8.self)
        self.data = data
        self.type = type
        self.filename = "\(boundedStem.isEmpty ? "Image" : boundedStem).\(ext)"
    }

    func write(to url: URL) throws {
        try data.write(to: url, options: .atomic)
    }
}
