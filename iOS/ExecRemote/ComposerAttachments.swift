import AVFoundation
import ExecRemote
import ImageIO
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The system pickers hand off copies to the draft; only Send uploads them.
struct ComposerAttachments: View {
    let store: RemoteStore
    let dismissKeyboard: () -> Void
    @State private var target: RemoteStore.AttachmentTarget?
    @State private var showingFiles = false
    @State private var showingPhotos = false
    @State private var showingCamera = false
    @State private var photoItems: [PhotosPickerItem] = []
    @Binding var working: Bool

    var body: some View {
        Menu {
            Button("Choose Files", systemImage: "folder") { open { showingFiles = true } }
            Button("Photo Library", systemImage: "photo.on.rectangle") { open { showingPhotos = true } }
            Button("Take Photo", systemImage: "camera") { openCamera() }
        } label: {
            Group {
                if working || store.isSendingAttachments { ProgressView() }
                else { Image(systemName: "paperclip").font(.body.weight(.semibold)) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Capsule())
        }
        .accessibilityLabel("Add Attachments")
        .accessibilityIdentifier("add-attachments")
        .disabled(!store.canAttach || working)
        .fileImporter(isPresented: $showingFiles, allowedContentTypes: [.data], allowsMultipleSelection: true) { result in
            guard let target else { return }
            switch result {
            case let .success(urls):
                importItems(urls, for: target, limit: urls.count) { url in
                    try await Task.detached(priority: .userInitiated) { try AttachmentImport.file(url) }.value
                }
            case let .failure(error):
                store.addAttachments([], to: target, error: error.localizedDescription)
            }
        }
        .photosPicker(isPresented: $showingPhotos, selection: $photoItems, maxSelectionCount: MessageImageLimits.count, matching: .images)
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty, let target else { return }
            photoItems = []
            let side = photoSide(adding: items.count)
            importItems(items, for: target, limit: MessageImageLimits.count) { item in
                guard let data = try await item.loadTransferable(type: Data.self) else { throw AttachmentImport.unreadable }
                return try await Task.detached(priority: .userInitiated) {
                    try AttachmentImport.photo(data, name: "Photo.jpg", side: side)
                }.value
            }
        }
        .fullScreenCover(isPresented: $showingCamera) {
            AttachmentCamera { image in
                showingCamera = false
                guard let image, let target else { return }
                let side = photoSide(adding: 1)
                importItems([image], for: target, limit: 1) { image in
                    // UIImagePickerController applies capture orientation when encoding.
                    guard let data = image.jpegData(compressionQuality: 0.9) else { throw AttachmentImport.unreadable }
                    return try await Task.detached(priority: .userInitiated) {
                        try AttachmentImport.photo(data, name: "Camera Photo.jpg", side: side)
                    }.value
                }
            }
            .ignoresSafeArea()
        }
    }

    private func photoSide(adding count: Int) -> Int {
        MessageImageLimits.maxSide(for: store.draftAttachments.filter { $0.kind == .photo }.count + count)
    }

    private func open(_ action: () -> Void) {
        guard let scope = store.attachmentTarget, store.canAttach else { return }
        target = scope
        dismissKeyboard()
        action()
    }

    private func openCamera() {
        open {
            guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
                store.error = "No camera is available. Choose a photo from your library instead."
                return
            }
            let scope = target
            Task {
                let allowed = await AVCaptureDevice.requestAccess(for: .video)
                guard scope == store.attachmentTarget, store.canAttach else { return }
                if allowed { showingCamera = true }
                else { store.error = "Allow camera access for Exec Remote in Settings to take a photo." }
            }
        }
    }

    private func importItems<T>(_ items: [T], for target: RemoteStore.AttachmentTarget, limit: Int,
                                load: @escaping @MainActor (T) async throws -> RemoteStore.DraftAttachment) {
        working = true
        Task { @MainActor in
            defer { working = false }
            var failure: String? = items.count > limit ? "You can attach up to \(limit) items of this type per message." : nil
            for item in items.prefix(limit) {
                guard target == store.attachmentTarget, store.canAttach else { return }
                do { store.addAttachments([try await load(item)], to: target) }
                catch { failure = error.localizedDescription }
            }
            store.addAttachments([], to: target, error: failure)
        }
    }
}

struct ComposerAttachmentStrip: View {
    let store: RemoteStore

    var body: some View {
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: 10) {
                ForEach(store.draftAttachments) { item in
                    ComposerAttachmentTile(item: item) { store.removeAttachment(item.id) }
                }
            }
            .padding(2)
        }
        .scrollIndicators(.hidden)
    }
}

private struct ComposerAttachmentTile: View {
    private static let height: CGFloat = 80
    let item: RemoteStore.DraftAttachment
    let remove: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Group {
            if item.kind == .photo {
                thumbnail
            } else {
                fileTile
            }
        }
        .overlay(alignment: .topTrailing) {
            Button(action: remove) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 22, height: 22)
                    .background(removeFill, in: Circle())
                    .padding(6)
                    .frame(width: ComposerRemoveLabel.hitSize, height: ComposerRemoveLabel.hitSize, alignment: .topTrailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove \(item.name)")
        }
    }

    private var removeFill: Color {
        colorScheme == .dark && item.kind == .file ? .white.opacity(0.20) : .black.opacity(0.42)
    }

    private var thumbnail: some View {
        let preview = item.preview.flatMap { UIImage(data: $0) }
        let width = preview.map { min(240, max(ComposerRemoveLabel.hitSize, Self.height * $0.size.width / $0.size.height)) } ?? 100
        return Group {
            if let preview { Image(uiImage: preview).resizable().scaledToFit() }
            else { Image(systemName: "photo").foregroundStyle(.secondary) }
        }
        .frame(width: width, height: Self.height)
        .background(Color.primary.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .accessibilityLabel("Attached image: \(item.name)")
    }

    private var fileTile: some View {
        let type = UTType(filenameExtension: (item.name as NSString).pathExtension)
        return HStack(spacing: 8) {
            Image(systemName: type?.conforms(to: .movie) == true ? "film" : "doc")
                .font(.title2).foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(item.name).font(.callout).lineLimit(2).frame(maxWidth: 160, alignment: .leading)
                .accessibilityLabel("Attached file: \(item.name)")
        }
        .padding(.trailing, 20)
        .padding(10)
        .frame(height: Self.height)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
    }
}

private enum AttachmentImport: LocalizedError {
    case photoTooLarge, unreadable

    var errorDescription: String? {
        switch self {
        case .photoTooLarge: "Photos must be 32 MiB or smaller."
        case .unreadable: "This attachment could not be opened."
        }
    }

    static func file(_ url: URL) throws -> RemoteStore.DraftAttachment {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let name = url.lastPathComponent
        var coordinationError: NSError?
        var result: Result<RemoteUploadFile, Error> = .failure(AttachmentImport.unreadable)
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readable in
            result = Result { try RemoteUploadFile(copying: readable) }
        }
        if let coordinationError { throw coordinationError }
        return .init(name: name, file: try result.get())
    }

    static func photo(_ data: Data, name: String, side: Int) throws -> RemoteStore.DraftAttachment {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { throw unreadable }
        func jpeg(pixels: Int, quality: Double) -> Data? {
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                            kCGImageSourceCreateThumbnailWithTransform: true,
                                            kCGImageSourceThumbnailMaxPixelSize: pixels]
            let output = NSMutableData()
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                  let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
            // Encode from rendered pixels, without the original photo's location or EXIF metadata.
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            return CGImageDestinationFinalize(destination) ? output as Data : nil
        }
        guard let normalized = jpeg(pixels: side, quality: 0.86) else { throw unreadable }
        guard normalized.count <= MessageImageLimits.bytes else { throw photoTooLarge }
        return .init(kind: .photo, name: name, data: normalized, preview: jpeg(pixels: 96, quality: 0.8))
    }
}

private struct AttachmentCamera: UIViewControllerRepresentable {
    let finished: (UIImage?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finished: finished) }
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = [UTType.image.identifier]
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        let finished: (UIImage?) -> Void
        init(finished: @escaping (UIImage?) -> Void) { self.finished = finished }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { finished(nil) }
        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            finished(info[.originalImage] as? UIImage)
        }
    }
}
