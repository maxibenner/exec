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

@MainActor final class ChatMediaPreview: Identifiable {
    enum Content {
        case image(ChatImagePreview)
        case visual(TranscriptVisual, CGSize)
    }

    let content: Content
    fileprivate weak var owner: TranscriptState?
    private weak var transcript: TranscriptScrollView?
    private weak var window: NSWindow?
    private weak var previousFocus: NSView?
    private let focusedRow: UUID?

    init(_ content: Content, owner: TranscriptState) {
        self.content = content
        self.owner = owner
        let transcript = owner.scrollView
        self.transcript = transcript
        window = transcript?.window
        let focus = window?.firstResponder as? NSView
        previousFocus = focus
        focusedRow = focus.flatMap { transcript?.rowID(containing: $0) }
    }

    var isPresented: Bool { owner?.preview === self }
    var isImage: Bool {
        if case .image = content { return true }
        return false
    }

    func dismiss() {
        if isPresented { owner?.closePreview(restoringFocus: true) }
    }

    func restoreFocus() {
        guard let transcript, owner?.scrollView === transcript, let window, transcript.window === window,
              let previousFocus, previousFocus.window === window, !previousFocus.isHiddenOrHasHiddenAncestor,
              transcript.rowID(containing: previousFocus) == focusedRow else { return }
        window.makeFirstResponder(previousFocus)
    }

    // A native responder inside the live widget can consume Escape before it
    // reaches SwiftUI's cancel action. Only intercept that case, in this window.
    func handleWidgetEscape(_ event: NSEvent) -> Bool {
        guard event.keyCode == 53, event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
              isPresented, let window, event.window === window, window.attachedSheet == nil,
              case .visual(let visual, _) = content, visual.hasPreviewFocus(in: window) else { return false }
        dismiss()
        return true
    }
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

struct ChatMediaOverlay: View {
    let preview: ChatMediaPreview
    @FocusState private var cancelFocused: Bool
    @State private var download = ChatMediaDownload()
    @State private var widgetEscapeMonitor: Any?

    var body: some View {
        GeometryReader { geometry in
            let inset: CGFloat = 16
            let margin: CGFloat = 24
            let spacing = MediaPopupAppearance.actionGap
            let actionsHeight = PreviewActionStyle.height
            let width = max(1, geometry.size.width - 2 * (inset + margin))
            let height = max(1, geometry.size.height - 2 * (inset + margin) - spacing - actionsHeight)
            let size = previewSize(width: width, height: height)

            ZStack {
                Color.black.opacity(0.3)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: preview.dismiss)
                    .accessibilityHidden(true)
                VStack(spacing: spacing) {
                    asset(size: size)
                        .frame(width: size.width, height: size.height)
                        .clipShape(.rect(cornerRadius: ChatImageAppearance.cornerRadius))
                    actions
                        .frame(height: actionsHeight)
                }
                .frame(width: preview.isImage ? max(size.width, min(width, 200)) : nil)
                .fixedSize(horizontal: !preview.isImage, vertical: false)
                .padding(inset)
                .background {
                    MediaPopupAppearance.background
                        .contentShape(MediaPopupAppearance.shape)
                        .onTapGesture {} // Clicking the card is not an outside click.
                }
            }
        }
        .background(WindowReference { download.setWindow($0) })
        .onAppear {
            cancelFocused = true
            if !preview.isImage, widgetEscapeMonitor == nil {
                widgetEscapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak item = preview] event in
                    item?.handleWidgetEscape(event) == true ? nil : event
                }
            }
        }
        .onDisappear {
            if let widgetEscapeMonitor { NSEvent.removeMonitor(widgetEscapeMonitor) }
            widgetEscapeMonitor = nil
            download.cancel()
            preview.owner?.previewDidDisappear(preview)
        }
        .onExitCommand(perform: preview.dismiss)
        .onChange(of: download.isPresenting) { _, isPresenting in
            if !isPresenting { cancelFocused = true }
        }
        .alert(preview.isImage ? "Couldn't Download Image" : "Couldn't Download Visual", isPresented: Binding(
            get: { download.error != nil },
            set: { if !$0 { download.error = nil } }
        ), presenting: download.error) { _ in
            Button("OK", role: .cancel) { cancelFocused = true }
        } message: { error in
            Text(verbatim: error)
        }
    }

    private func previewSize(width: CGFloat, height: CGFloat) -> CGSize {
        switch preview.content {
        case .image(let image):
            let area = CGRect(x: 0, y: 0, width: min(width, image.image.size.width), height: height)
            return NSImage.imageRect(fitting: image.image.size, in: area).size
        case .visual(let visual, let preferred):
            // Keep the click's width; refine height only after the live surface
            // measures at popup width. Reserve room for the actions on resize.
            return CGSize(width: min(width, preferred.width), height: min(height, visual.previewHeight ?? preferred.height))
        }
    }

    @ViewBuilder private func asset(size: CGSize) -> some View {
        switch preview.content {
        case .image(let image):
            Image(nsImage: image.image).resizable().scaledToFit()
                .accessibilityLabel(Text(verbatim: image.label))
        case .visual(let visual, _):
            TranscriptVisualMount(visual: visual, preview: preview, previewSize: size)
        }
    }

    private var actions: some View {
        HStack(spacing: 8) {
            Spacer(minLength: 0)
            Button("Cancel", role: .cancel, action: preview.dismiss)
                .buttonStyle(PreviewActionStyle(prominent: false))
                .keyboardShortcut(.cancelAction)
                .focused($cancelFocused)
            Button("Download") { download.begin(preview.content) }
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
private final class ChatMediaDownload {
    @ObservationIgnored private weak var window: NSWindow?
    private var panel: NSSavePanel?
    var error: String?
    var isPresenting: Bool { panel != nil }

    func setWindow(_ window: NSWindow?) {
        if self.window !== window { cancel() }
        self.window = window
    }

    func begin(_ content: ChatMediaPreview.Content) {
        guard panel == nil else { return }
        let file: ChatMediaDownloadFile
        switch content {
        case .image(let image):
            guard let imageFile = ChatMediaDownloadFile(data: image.data, filename: image.filename) else {
                error = "The original image is not a PNG or JPEG."
                return
            }
            file = imageFile
        case .visual(let visual, _):
            file = ChatMediaDownloadFile(widget: visual.widget)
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

struct ChatMediaDownloadFile {
    private let data: Data
    let type: UTType
    let filename: String

    init?(data: Data, filename: String) {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let identifier = CGImageSourceGetType(source) as String?,
              let type = UTType(identifier), type == .png || type == .jpeg,
              let ext = type.preferredFilenameExtension else { return nil }
        self.init(data: data, filename: filename, type: type, ext: ext, fallback: "Image")
    }

    @MainActor init(widget: VisualWidget) {
        self.init(data: VisualWidgetDocument.portableHTML(widget: widget), filename: widget.authoredDocument?.name ?? widget.title,
                  type: .html, ext: "html", fallback: "Visual")
    }

    private init(data: Data, filename: String, type: UTType, ext: String, fallback: String) {
        let leaf = filename.components(separatedBy: CharacterSet(charactersIn: "/\\")).last ?? ""
        let trim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "."))
        let invalid = CharacterSet.controlCharacters.union(.newlines).union(.init(charactersIn: ":*?\"<>|"))
        let name = leaf.components(separatedBy: invalid)
            .joined(separator: "_").trimmingCharacters(in: trim) as NSString
        let proposedExtension = name.pathExtension.lowercased()
        let suffix = type == .jpeg && proposedExtension == "jpg" ? "jpg" : ext
        let stem = name.deletingPathExtension.trimmingCharacters(in: trim)
        // Bound the suggestion in bytes, leaving room for the real extension.
        let boundedStem = String(decoding: stem.utf8.prefix(240), as: UTF8.self)
        self.data = data
        self.type = type
        self.filename = "\(boundedStem.isEmpty ? fallback : boundedStem).\(suffix)"
    }

    func write(to url: URL) throws {
        try data.write(to: url, options: .atomic)
    }
}
