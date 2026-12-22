import AppKit
import ExecTranscript
import ImageIO
import Quartz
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
    var sourceFrame: CGRect = .zero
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
    case attachment(ImageAttachment, label: String, published: Bool = false, aspectRatio: CGFloat? = nil)
    case direct(MarkdownImageSource, label: String, loader: DirectMarkdownImages, allowsRead: Bool, aspectRatio: CGFloat? = nil)
}

enum ChatImageOrigin {
    case standalone, attachments([ImageAttachment], index: Int), markdown(index: Int), tool
}

@MainActor @Observable final class ChatMediaPreview: Identifiable {
    fileprivate enum ImageState {
        case ready(ChatImagePreview), loading, unavailable
    }

    let sourceFrame: CGRect
    private let gallery: ChatImageGallery?
    fileprivate private(set) var index: Int
    private var localPreview: ChatImagePreview?
    @ObservationIgnored fileprivate weak var owner: TranscriptState?
    @ObservationIgnored private weak var transcript: TranscriptScrollView?
    @ObservationIgnored private weak var window: NSWindow?
    @ObservationIgnored private weak var previousFocus: NSView?
    private let focusedRow: UUID?

    init(_ content: ChatImagePreview, owner: TranscriptState, gallery: ChatImageGallery? = nil) {
        let gallery = gallery.flatMap { $0.items.count > 1 && $0.items.indices.contains($0.index) ? $0 : nil }
        let index = gallery?.index ?? 0
        sourceFrame = content.sourceFrame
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

    // Never initiate network or workspace reads to populate Quick Look.
    func availableImages() -> [Int: (Data, String)] {
        var images: [Int: (Data, String)] = [:]
        if let gallery {
            for (i, item) in gallery.items.enumerated() {
                switch item {
                case let .attachment(attachment, _, _, _):
                    images[i] = (attachment.data, attachment.name)
                case let .direct(source, _, loader, _, _):
                    if case let .loaded(_, data) = loader.state(for: source) { images[i] = (data, "Image") }
                }
            }
        }
        if let content { images[index] = (content.data, content.filename) }
        return images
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
        case let .attachment(attachment, label, published, _):
            if published {
                localPreview = ChatImagePreview(published: attachment, label: label)
            } else {
                localPreview = NSImage(data: attachment.data).map {
                    ChatImagePreview(attachment: attachment, image: $0, label: label)
                }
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

extension EnvironmentValues {
    var conversationImages: ConversationImages? {
        get { self[ConversationImagesKey.self] }
        set { self[ConversationImagesKey.self] = newValue }
    }

    var showChatImage: (@MainActor (ChatImagePreview, ChatImageOrigin) -> Void)? {
        get { self[ShowChatImageKey.self] }
        set { self[ShowChatImageKey.self] = newValue }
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
        self.filename = "\(boundedStem.isEmpty ? "Image" : boundedStem).\(suffix)"
    }

    func write(to url: URL) throws {
        try data.write(to: url, options: .atomic)
    }
}

// Quick Look needs file URLs. Keep its editable copies separate from immutable agent assets.
final class PreviewFiles: Sendable {
    private let directory: URL
    let urls: [URL]
    let selected: URL

    init(images: [Int: (Data, String)], selection: Int) throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            var items: [URL] = []
            var positions: [URL: Int] = [:]
            for (i, image) in images.sorted(by: { $0.key < $1.key }) {
                try Task.checkCancellation()
                guard let file = ChatMediaDownloadFile(data: image.0, filename: image.1) else { continue }
                let folder = root.appendingPathComponent(String(i), isDirectory: true)
                try manager.createDirectory(at: folder, withIntermediateDirectories: false)
                let url = folder.appendingPathComponent(file.filename)
                try file.write(to: url)
                items.append(url)
                positions[url] = i
            }
            guard let current = items.first(where: { positions[$0] == selection }) else { throw CocoaError(.fileReadCorruptFile) }
            directory = root
            urls = items
            selected = current
        } catch {
            try? manager.removeItem(at: root)
            throw error
        }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

struct ImageQuickLook: NSViewRepresentable {
    let preview: ChatMediaPreview?

    func makeNSView(context: Context) -> Presenter { Presenter() }
    func updateNSView(_ view: Presenter, context: Context) { view.show(preview) }
    static func dismantleNSView(_ view: Presenter, coordinator: ()) { view.show(nil) }

    final class Presenter: NSView, @preconcurrency QLPreviewPanelDataSource, @preconcurrency QLPreviewPanelDelegate {
        private var preview: ChatMediaPreview?
        private var files: PreviewFiles?
        private var preparation: Task<Void, Never>?
        private weak var panel: QLPreviewPanel?
        override var acceptsFirstResponder: Bool { preview != nil }

        func show(_ item: ChatMediaPreview?) {
            guard preview !== item else { return }
            preparation?.cancel()
            let previous = preview
            preview = nil
            panel?.orderOut(nil)
            files = nil
            if let previous { previous.owner?.previewDidDisappear(previous) }
            guard let item else { return }
            preview = item
            let images = item.availableImages(), index = item.index
            preparation = Task { [weak self] in
                do {
                    let task = Task.detached(priority: .userInitiated) { try PreviewFiles(images: images, selection: index) }
                    let result = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
                    guard let self, !Task.isCancelled, item.isPresented else { return }
                    files = result
                    guard window?.makeFirstResponder(self) == true, let panel = QLPreviewPanel.shared() else {
                        item.dismiss()
                        return
                    }
                    panel.updateController()
                    panel.makeKeyAndOrderFront(nil)
                } catch {
                    guard !Task.isCancelled else { return }
                    item.dismiss()
                    NSApp.presentError(error)
                }
            }
        }

        override nonisolated func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
            MainActor.assumeIsolated { files != nil }
        }
        override nonisolated func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
            MainActor.assumeIsolated {
                guard let files else { return }
                self.panel = panel
                panel.dataSource = self
                panel.delegate = self
                panel.currentPreviewItemIndex = files.urls.firstIndex(of: files.selected) ?? 0
            }
        }
        override nonisolated func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
            MainActor.assumeIsolated {
                panel.delegate = nil
                panel.dataSource = nil
                self.panel = nil
                preview?.dismiss()
            }
        }
        // Quick Look forwards navigation keys it doesn't handle to the owning app.
        func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
            guard event.type == .keyDown, let files, files.urls.count > 1,
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                  files.urls.indices.contains(panel.currentPreviewItemIndex) else { return false }
            let step: Int
            switch event.keyCode {
            case 123, 126: step = -1
            case 124, 125: step = 1
            default: return false
            }
            let next = panel.currentPreviewItemIndex + step
            if files.urls.indices.contains(next) { panel.currentPreviewItemIndex = next }
            return true
        }

        // Give the native zoom animation real pixels instead of a generic file placeholder.
        func previewPanel(_ panel: QLPreviewPanel!, sourceFrameOnScreenFor item: (any QLPreviewItem)!) -> NSRect {
            guard item.previewItemURL == files?.selected, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return .zero }
            return preview?.sourceFrame ?? .zero
        }

        func previewPanel(_ panel: QLPreviewPanel!, transitionImageFor item: (any QLPreviewItem)!,
                          contentRect: UnsafeMutablePointer<NSRect>!) -> Any! {
            guard item.previewItemURL == files?.selected, let image = preview?.content?.image else { return nil }
            contentRect?.pointee = NSRect(origin: .zero, size: image.size)
            return image
        }

        func windowWillClose(_ notification: Notification) { preview?.dismiss() }
        func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { files?.urls.count ?? 0 }
        func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
            guard let files, files.urls.indices.contains(index) else { return nil }
            return files.urls[index] as NSURL
        }
    }
}
