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
    var attachmentID: UUID?
    var thumbnailBounds: CGRect = .zero
}

typealias PreviewImage = (data: Data, filename: String, attachmentID: UUID?)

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
    let sourceFrame: CGRect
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
        // The image can be smaller than its tile. Keep its screen rect even for loader-owned previews.
        sourceFrame = content.map { NSImage.imageRect(fitting: $0.image.size, in: $0.thumbnailBounds) } ?? .zero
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

    // Never initiate network or workspace reads to populate Quick Look.
    func availableImages() -> [Int: PreviewImage] {
        var images: [Int: PreviewImage] = [:]
        if let gallery {
            for (i, item) in gallery.items.enumerated() {
                switch item {
                case let .attachment(attachment, _, _):
                    images[i] = (attachment.data, attachment.name, attachment.id)
                case let .direct(source, _, loader, _, _):
                    if case let .loaded(_, data) = loader.state(for: source) { images[i] = (data, "Image", nil) }
                }
            }
        }
        if let content { images[index] = (content.data, content.filename, content.attachmentID) }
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

    // A draft can also have a UUID. Only hand Quick Look the managed file if it
    // contains exactly the pixels' source bytes already approved for this preview.
    func managedURL(id: UUID, session: URL) -> URL? {
        let ext = type == .png ? "png" : "jpg"
        let url = session.appendingPathComponent("images", isDirectory: true)
            .appendingPathComponent("\(id.uuidString.lowercased()).\(ext)", isDirectory: false)
        guard url.resolvingSymlinksInPath().path == url.path,
              let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              info.isRegularFile == true, info.fileSize == data.count,
              let stored = try? Data(contentsOf: url, options: .mappedIfSafe), stored == data else { return nil }
        return url
    }

    func write(to url: URL) throws {
        try data.write(to: url, options: .atomic)
    }
}

// Only in-memory previews need temporary files. Managed images and videos are borrowed.
final class PreviewFiles: Sendable {
    private let directory: URL?
    private let session: URL?
    let indices: [Int]
    let selected: URL
    private let images: [Int: PreviewImage]

    init(video: FileAttachment, profile: URL?) throws {
        try FileAttachment.validate([video])
        guard FileAttachment.isVideo(video.name) else { throw CocoaError(.fileReadUnsupportedScheme) }
        let source: URL
        if let staged = video.staged {
            source = staged.url
        } else {
            guard let profile, let session = video.previewSessionID else { throw ExecError("Video attachment unavailable.") }
            let prefix = "$SESSION/inputs/"
            guard let path = video.path, path.hasPrefix(prefix) else { throw CocoaError(.fileReadNoPermission) }
            let name = String(path.dropFirst(prefix.count))
            guard !name.isEmpty, !name.contains("/"), name != "..", name != "." else { throw CocoaError(.fileReadNoPermission) }
            source = profile.appendingPathComponent("sessions").appendingPathComponent(session.uuidString.lowercased())
                .appendingPathComponent("inputs").appendingPathComponent(name)
            guard source.resolvingSymlinksInPath().path == source.path else {
                throw CocoaError(.fileReadNoPermission)
            }
        }
        let attributes = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink != true else {
            throw CocoaError(.fileReadNoPermission)
        }
        directory = nil
        self.session = nil
        selected = source
        indices = [0]
        images = [:]
    }

    init(images: [Int: PreviewImage], selection: Int, session: URL?) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            self.images = images
            self.session = session
            indices = images.keys.sorted()
            directory = root
            selected = try Self.resolve(images[selection], at: selection, session: session, in: root)
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    func prepare(_ position: Int) throws -> URL {
        guard let directory else { return selected }
        let index = indices[position]
        return try Self.resolve(images[index], at: index, session: session, in: directory)
    }

    private static func resolve(_ image: PreviewImage?, at index: Int, session: URL?, in directory: URL) throws -> URL {
        try Task.checkCancellation()
        guard let image, let file = ChatMediaDownloadFile(data: image.data, filename: image.filename) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if let id = image.attachmentID, let session, let url = file.managedURL(id: id, session: session) {
            return url
        }
        let folder = directory.appendingPathComponent(String(index), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = folder.appendingPathComponent(file.filename)
        try file.write(to: url)
        return url
    }

    deinit { if let directory { try? FileManager.default.removeItem(at: directory) } }
}

struct ImageQuickLook: NSViewRepresentable {
    let preview: ChatMediaPreview?

    func makeNSView(context: Context) -> Presenter { Presenter() }
    func updateNSView(_ view: Presenter, context: Context) { view.show(preview) }
    static func dismantleNSView(_ view: Presenter, coordinator: ()) { view.show(nil) }

    // A nil URL is Quick Look's loading state. Prepare only items the panel requests.
    final class GalleryItem: NSObject, QLPreviewItem {
        var previewItemURL: URL?
        var preparation: Task<Void, Never>?
        deinit { preparation?.cancel() }
    }

    final class Presenter: NSView, @preconcurrency QLPreviewPanelDataSource, @preconcurrency QLPreviewPanelDelegate {
        private var preview: ChatMediaPreview?
        private var items: [Int: GalleryItem] = [:]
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
            items.removeAll()
            files = nil
            if let previous { previous.owner?.previewDidDisappear(previous) }
            guard let item else { return }
            preview = item
            let images = item.availableImages(), index = item.index, video = item.video
            let profile = AgentService.profile
            let session = item.owner?.sessionDirectory
            preparation = Task { [weak self] in
                do {
                    let task = Task.detached(priority: .userInitiated) {
                        if let video { return try PreviewFiles(video: video, profile: profile) }
                        return try PreviewFiles(images: images, selection: index, session: session)
                    }
                    let result = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
                    guard let self, !Task.isCancelled, item.isPresented else { return }
                    files = result
                    guard window?.makeFirstResponder(self) == true, let panel = QLPreviewPanel.shared() else {
                        item.dismiss()
                        return
                    }
                    panel.updateController()
                    // Don't reuse the previous item's shape while Quick Look loads the new file.
                    if !panel.isVisible, !panel.styleMask.contains(.fullScreen), let screen = window?.screen,
                       let size = item.content?.image.size, size.width > 0, size.height > 0 {
                        let area = screen.visibleFrame
                        let scale = min(1, area.width * 0.9 / size.width, area.height * 0.85 / size.height)
                        let content = NSRect(x: 0, y: 0, width: size.width * scale, height: size.height * scale)
                        var frame = panel.frameRect(forContentRect: content)
                        frame.origin = NSPoint(x: area.midX - frame.width / 2, y: area.midY - frame.height / 2)
                        panel.setFrame(frame.integral, display: false, animate: false)
                    }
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
                panel.currentPreviewItemIndex = files.indices.firstIndex(of: preview?.index ?? 0) ?? 0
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
            guard event.type == .keyDown, let files, files.indices.count > 1,
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                  files.indices.indices.contains(panel.currentPreviewItemIndex) else { return false }
            let step: Int
            switch event.keyCode {
            case 123, 126: step = -1
            case 124, 125: step = 1
            default: return false
            }
            let next = panel.currentPreviewItemIndex + step
            if files.indices.indices.contains(next) { panel.currentPreviewItemIndex = next }
            return true
        }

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
        func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { files?.indices.count ?? 0 }
        func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
            guard let files, files.indices.indices.contains(index) else { return nil }
            if files.indices[index] == preview?.index { return files.selected as NSURL }
            if let item = items[index] { return item }
            let item = GalleryItem()
            items[index] = item
            item.preparation = Task { [weak self, weak item, weak panel] in
                let task = Task.detached(priority: .userInitiated) { try files.prepare(index) }
                do {
                    let url = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
                    guard let item, let panel, self?.files === files else { return }
                    item.previewItemURL = url
                    if panel.currentPreviewItemIndex == index { panel.refreshCurrentPreviewItem() }
                } catch {
                    guard !Task.isCancelled, self?.files === files, panel?.currentPreviewItemIndex == index else { return }
                    NSApp.presentError(error)
                }
            }
            return item
        }
    }
}
