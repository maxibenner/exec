import AppKit
import AVFoundation
import ExecTranscript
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

extension ChatImagePreview {
    init(direct image: NSImage, label: String, data: Data) {
        // The loader admits PNG and JPEG only. Don't use a URL, path, or alt text as a filename.
        self.init(image: image, label: label, data: data,
                  filename: data.starts(with: [0xff, 0xd8]) ? "Image.jpg" : "Image.png")
    }
}

struct ChatImageGallery {
    let items: [ChatImageGalleryItem]
    let index: Int
}

enum ChatImageGalleryItem {
    case attachment(ImageAttachment, label: String, aspectRatio: CGFloat? = nil)
    case direct(MarkdownImageSource, label: String, loader: DirectMarkdownImages, allowsRead: Bool, aspectRatio: CGFloat? = nil)
}

enum ChatImageOrigin {
    case standalone, attachments([ImageAttachment], index: Int), markdown(index: Int), tool
}

@MainActor @Observable final class ChatMediaPreview: Identifiable {
    fileprivate enum ImageState {
        case ready(ChatImagePreview), loading, unavailable
    }

    let video: FileAttachment?
    private let gallery: ChatImageGallery?
    fileprivate private(set) var index: Int
    private var localPreview: ChatImagePreview?
    @ObservationIgnored fileprivate weak var owner: TranscriptState?
    @ObservationIgnored private weak var transcript: TranscriptScrollView?
    @ObservationIgnored private weak var window: NSWindow?
    @ObservationIgnored private weak var previousFocus: NSView?
    private let focusedRow: UUID?

    init(_ content: ChatImagePreview?, owner: TranscriptState, gallery: ChatImageGallery? = nil, video: FileAttachment? = nil) {
        self.video = video
        let gallery = gallery.flatMap { $0.items.count > 1 && $0.items.indices.contains($0.index) ? $0 : nil }
        let index = gallery?.index ?? 0
        self.gallery = gallery
        self.index = index
        if case .direct = gallery?.items[index] {
            // The loader owns the current image and bytes, including when its cache is cleared.
            localPreview = nil
        } else {
            localPreview = content
        }
        self.owner = owner
        let transcript = owner.scrollView
        self.transcript = transcript
        window = transcript?.window
        let focus = window?.firstResponder as? NSView
        previousFocus = focus
        focusedRow = focus.flatMap { transcript?.rowID(containing: $0) }
    }

    var content: ChatImagePreview? {
        if case let .ready(image) = imageState { return image }
        return nil
    }

    fileprivate var imageState: ImageState {
        if case let .direct(source, label, loader, _, _) = gallery?.items[index] {
            switch loader.state(for: source) {
            case let .loaded(image, data): return .ready(ChatImagePreview(direct: image, label: label, data: data))
            case .loading: return .loading
            case .available, .unavailable: return .unavailable
            }
        }
        if let localPreview { return .ready(localPreview) }
        return .unavailable
    }

    fileprivate var placeholderSize: CGSize {
        let ratio: CGFloat? = switch gallery?.items[index] {
        case let .attachment(_, _, ratio), let .direct(_, _, _, _, ratio): ratio
        case nil: nil
        }
        return CGSize(width: ratio ?? MarkdownImageLayout.fallbackAspectRatio, height: 1)
    }

    var hasNavigation: Bool { gallery != nil }
    var canGoPrevious: Bool { index > 0 }
    var canGoNext: Bool { index + 1 < (gallery?.items.count ?? 0) }

    func move(_ offset: Int) {
        guard let gallery, offset != 0 else { return }
        let (target, overflow) = index.addingReportingOverflow(offset)
        guard !overflow, gallery.items.indices.contains(target) else { return }
        index = target
        switch gallery.items[target] {
        case let .attachment(attachment, label, _):
            localPreview = NSImage(data: attachment.data).map {
                ChatImagePreview(attachment: attachment, image: $0, label: label)
            }
        case let .direct(source, _, loader, allowsRead, _):
            localPreview = nil
            // Explicit selection is the only gallery action that starts a request.
            if allowsRead { loader.display(source) }
        }
    }

    var isPresented: Bool { owner?.preview === self }

    func dismiss() {
        if isPresented { owner?.closePreview(restoringFocus: true) }
    }

    func restoreFocus() {
        guard let transcript, owner?.scrollView === transcript, let window, transcript.window === window,
              let previousFocus, previousFocus.window === window, !previousFocus.isHiddenOrHasHiddenAncestor,
              transcript.rowID(containing: previousFocus) == focusedRow else { return }
        window.makeFirstResponder(previousFocus)
    }
}

private struct ConversationImagesKey: EnvironmentKey {
    static let defaultValue: ConversationImages? = nil
}

private struct ShowChatImageKey: EnvironmentKey {
    static let defaultValue: (@MainActor (ChatImagePreview, ChatImageOrigin) -> Void)? = nil
}

private struct ShowVideoKey: EnvironmentKey {
    static let defaultValue: (@MainActor (FileAttachment) -> Void)? = nil
}

extension EnvironmentValues {
    var showVideo: (@MainActor (FileAttachment) -> Void)? {
        get { self[ShowVideoKey.self] }
        set { self[ShowVideoKey.self] = newValue }
    }

    var conversationImages: ConversationImages? {
        get { self[ConversationImagesKey.self] }
        set { self[ConversationImagesKey.self] = newValue }
    }

    var showChatImage: (@MainActor (ChatImagePreview, ChatImageOrigin) -> Void)? {
        get { self[ShowChatImageKey.self] }
        set { self[ShowChatImageKey.self] = newValue }
    }
}

struct ChatMediaOverlay: View {
    private static let galleryFooterHeight: CGFloat = 36
    private static let unavailableSymbol: String = {
        let symbol = "photo.badge.exclamationmark"
        return NSImage(systemSymbolName: symbol, accessibilityDescription: nil) == nil ? "photo" : symbol
    }()

    let preview: ChatMediaPreview
    /// Full presenter viewport. The outer margin is a fit constraint, not part of the card.
    let availableSize: CGSize
    @FocusState private var cancelFocused: Bool
    @State private var download = ChatMediaDownload()
    @State private var galleryKeys = GalleryArrowKeys()
    @State private var playback: ChatVideoPlayback?
    @State private var videoFailed = false
    @State private var videoReady = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let visible = preview.video == nil || videoReady || videoFailed
        ZStack {
            if !visible { ProgressView().controlSize(.small) }
            if preview.video == nil || playback != nil || videoFailed {
                // Mount AVKit to decode the first frame, then reveal the entire fitted card.
                card
                    .opacity(visible ? 1 : 0)
                    .offset(y: visible || reduceMotion ? 0 : MediaPopupAppearance.entryOffset)
                    .allowsHitTesting(visible)
                    .accessibilityHidden(!visible)
            }
        }
        .animation(MediaPopupAppearance.fade, value: visible)
        .task {
            guard let video = preview.video else { return }
            do {
                let loaded = try await ChatVideoPlayback.load(video, profile: AgentService.profile)
                guard !Task.isCancelled, preview.isPresented else { return }
                playback = loaded
            } catch {
                if !Task.isCancelled { videoFailed = true }
            }
        }
        .onDisappear {
            playback?.player.pause()
            galleryKeys.stop()
            download.cancel()
            preview.owner?.previewDidDisappear(preview)
        }
    }

    private var card: some View {
        let inset: CGFloat = 16
        let margin: CGFloat = 24
        let spacing = MediaPopupAppearance.actionGap
        let footerHeight = preview.hasNavigation ? Self.galleryFooterHeight : PreviewActionStyle.height
        let area = CGRect(x: 0, y: 0, width: max(0, availableSize.width - 2 * (margin + inset)),
                          height: max(0, availableSize.height - 2 * (margin + inset) - spacing - footerHeight))
        let state = preview.imageState
        let mediaSize: CGSize = if case let .ready(image) = state {
            image.image.size
        } else {
            playback?.size ?? preview.placeholderSize
        }
        let size = NSImage.imageRect(fitting: mediaSize, in: area).size

        return VStack(spacing: spacing) {
            if videoFailed {
                Text("Video unavailable").foregroundStyle(.secondary)
            } else if let playback {
                ChatVideoViewport(player: playback.player) { videoReady = true }
                    .frame(width: size.width, height: size.height)
                    .onReceive(playback.item.publisher(for: \.status)) { status in
                        if status == .failed { videoFailed = true }
                    }
            } else {
                imageBody(state, size: size)
            }
            if preview.hasNavigation {
                galleryActions
                    .frame(minWidth: size.width)
                    .frame(height: footerHeight)
            } else {
                actions.fixedSize()
                    .frame(minWidth: size.width, alignment: .trailing)
            }
        }
        .fixedSize() // The card fits the image or its wider controls.
        .padding(inset)
        .background { MediaPopupAppearance.background }
        .contentShape(MediaPopupAppearance.shape)
        // If the card is in a sheet, attach Download to that sheet, not its occupied parent.
        .background(WindowReference { [preview, download] window in
            download.setWindow(window)
            if preview.hasNavigation {
                galleryKeys.attach(to: window) { [weak preview, weak download] offset in
                    guard let preview, preview.isPresented, let download,
                          !download.isPresenting, download.error == nil else { return false }
                    preview.move(offset)
                    return true
                }
            }
        })
        .onAppear { cancelFocused = true }
        .onChange(of: download.isPresenting) { _, isPresenting in
            if !isPresenting { cancelFocused = true }
        }
        .alert(preview.video == nil ? "Couldn't Download Image" : "Couldn't Download Video", isPresented: Binding(
            get: { download.error != nil },
            set: { if !$0 { download.error = nil } }
        ), presenting: download.error) { _ in
            Button("OK", role: .cancel) { cancelFocused = true }
        } message: { error in
            Text(verbatim: error)
        }
    }

    @ViewBuilder private func imageBody(_ state: ChatMediaPreview.ImageState, size: CGSize) -> some View {
        switch state {
        case let .ready(image):
            ChatImageViewport(preview: image, index: preview.index)
                .frame(width: size.width, height: size.height)
        case .loading, .unavailable:
            RoundedRectangle(cornerRadius: ChatImageAppearance.cornerRadius)
                .fill(Color(nsColor: .quaternarySystemFill))
                .frame(width: size.width, height: size.height)
                .overlay {
                    if case .unavailable = state {
                        let iconSize = min(24, min(size.width, size.height) / 2)
                        Image(systemName: Self.unavailableSymbol).resizable().scaledToFit()
                            .frame(width: iconSize, height: iconSize)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Image Unavailable")
                    }
                }
        }
    }

    private var galleryActions: some View {
        HStack(spacing: 8) {
            navigationButton("Previous Image", symbol: "chevron.backward", offset: -1)
                .disabled(!preview.canGoPrevious)
            navigationButton("Next Image", symbol: "chevron.forward", offset: 1)
                .disabled(!preview.canGoNext)
            Spacer(minLength: MediaPopupAppearance.actionGap)
            actions.fixedSize()
        }
    }

    private func navigationButton(_ title: LocalizedStringKey, symbol: String, offset: Int) -> some View {
        let button = Button { preview.move(offset) } label: {
            Label(title, systemImage: symbol)
                .labelStyle(.iconOnly)
                .frame(width: 20, height: 20)
        }
        return Group {
            if #available(macOS 26.0, *) {
                button.buttonStyle(.glass)
            } else {
                button.buttonStyle(.bordered)
            }
        }
        .buttonBorderShape(.circle)
        .controlSize(.regular)
        .help(title)
    }

    private var actions: some View {
        HStack(spacing: 8) {
            Button(preview.video == nil ? "Cancel" : "Close", role: .cancel) {
                // Finish releasing the button before starting the whole-card transition.
                DispatchQueue.main.async { preview.dismiss() }
            }
            .buttonStyle(PreviewActionStyle(prominent: false))
            .keyboardShortcut(.cancelAction)
            .focused($cancelFocused)
            Button("Download") { download.begin(preview) }
                .buttonStyle(PreviewActionStyle(prominent: true))
                .keyboardShortcut(.defaultAction)
                .disabled(download.isPresenting || (preview.video == nil && preview.content == nil))
        }
    }
}

/// A preview can be open without a focused SwiftUI button (for example with
/// keyboard navigation off). Handle arrows in its key window, not in other panes.
@MainActor private final class GalleryArrowKeys {
    private var monitor: Any?

    func attach(to window: NSWindow?, move: @escaping (Int) -> Bool) {
        stop()
        guard let window else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak window] event in
            guard let window, window.isKeyWindow, event.window === window, window.attachedSheet == nil,
                  event.modifierFlags.intersection([.command, .option, .shift, .control]).isEmpty,
                  let character = event.charactersIgnoringModifiers?.utf16.first else { return event }
            let offset: Int
            switch Int(character) {
            case NSLeftArrowFunctionKey: offset = -1
            case NSRightArrowFunctionKey: offset = 1
            default: return event
            }
            return move(offset) ? nil : event
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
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
            .background(prominent ? AppColors.systemAccent : Color.primary.opacity(0.08), in: .rect(cornerRadius: 6))
            .opacity(!isEnabled ? 0.45 : (configuration.isPressed ? 0.75 : 1))
    }
}

@MainActor @Observable
private final class ChatMediaDownload {
    @ObservationIgnored private weak var window: NSWindow?
    private var panel: NSSavePanel?
    private var isSaving = false
    var error: String?
    var isPresenting: Bool { panel != nil || isSaving }

    func setWindow(_ window: NSWindow?) {
        if self.window !== window { cancel() }
        self.window = window
    }

    func begin(_ preview: ChatMediaPreview) {
        guard !isPresenting else { return }
        let file: ChatMediaDownloadFile
        if let video = preview.video {
            file = ChatMediaDownloadFile(video: video, profile: AgentService.profile)
        } else if let image = preview.content, let download = ChatMediaDownloadFile(data: image.data, filename: image.filename) {
            file = download
        } else {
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
            self.isSaving = true
            Task {
                defer { self.isSaving = false }
                do {
                    try await Task.detached(priority: .userInitiated) { try file.write(to: url) }.value
                } catch {
                    self.error = error.localizedDescription
                }
            }
        }
    }

    func cancel() {
        guard let panel else { return }
        self.panel = nil // Ignore the completion from a disappearing preview.
        panel.cancel(nil)
    }
}

struct ChatMediaDownloadFile: Sendable {
    private enum Source: Sendable {
        case image(Data)
        case video(FileAttachment, profile: URL?)
    }

    private let source: Source
    let type: UTType
    let filename: String

    init(video: FileAttachment, profile: URL?) {
        // Retain the staged file until the save finishes, even if the preview closes.
        source = .video(video, profile: profile)
        filename = video.name.replacingOccurrences(of: ":", with: "_")
        type = UTType(filenameExtension: (filename as NSString).pathExtension.lowercased()) ?? .movie
    }

    init?(data: Data, filename: String) {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let identifier = CGImageSourceGetType(source) as String?,
              let type = UTType(identifier), type == .png || type == .jpeg,
              let ext = type.preferredFilenameExtension else { return nil }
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
        self.source = .image(data)
        self.type = type
        self.filename = "\(boundedStem.isEmpty ? "Image" : boundedStem).\(suffix)"
    }

    func write(to url: URL) throws {
        switch source {
        case let .image(data):
            try data.write(to: url, options: .atomic)
        case let .video(video, profile):
            let original = try ChatVideoPlayback.sourceURL(for: video, profile: profile)
            // Copy on disk, then publish the complete file without truncating an existing download.
            let manager = FileManager.default
            let folder = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                         appropriateFor: url, create: true)
            defer { try? manager.removeItem(at: folder) }
            let copy = folder.appendingPathComponent("video")
            try manager.copyItem(at: original, to: copy)
            if manager.fileExists(atPath: url.path) {
                _ = try manager.replaceItemAt(url, withItemAt: copy)
            } else {
                try manager.moveItem(at: copy, to: url)
            }
        }
    }
}
