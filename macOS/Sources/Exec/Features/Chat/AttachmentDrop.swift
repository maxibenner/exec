import AppKit
import UniformTypeIdentifiers

/// One atomic mixed drop: failures leave the draft unchanged.
enum AttachmentDrop {
    struct Batch: Sendable {
        var images: [ImageAttachment] = []
        var files: [FileAttachment] = []
    }
    @MainActor static func load(_ providers: [NSItemProvider], existingImages: Int) async throws -> Batch {
        guard !providers.isEmpty, providers.count <= ImageAttachment.maximumCount + FileAttachment.maximumCount else {
            throw ExecError("Drop up to 600 images and four files.")
        }
        // Resolve URL types before decoding: ordinary files do not lower image resolution.
        var urls: [Int: URL] = [:]
        var imageCount = existingImages
        for (index, provider) in providers.enumerated() {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                let bytes = try await ImageDrop.data(from: provider, type: UTType.fileURL.identifier)
                guard let url = URL(dataRepresentation: bytes, relativeTo: nil), url.isFileURL else {
                    throw ExecError("Drop a local file, not a web link.")
                }
                urls[index] = url
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                if !FileAttachment.isVideo(url.lastPathComponent),
                   try url.resourceValues(forKeys: [.contentTypeKey]).contentType?.conforms(to: .image) == true { imageCount += 1 }
            } else { imageCount += 1 }
        }
        let maximumSide = ImageAttachment.maximumSide(count: imageCount)
        var batch = Batch()
        for (index, provider) in providers.enumerated() {
            if let url = urls[index] {
                let item = try await Task.detached(priority: .userInitiated) { try loadFile(url, maximumSide: maximumSide) }.value
                batch.images += item.images
                batch.files += item.files
            } else {
                batch.images.append(try await ImageDrop.loadImage(provider, maximumSide: maximumSide))
            }
            try ImageAttachment.validate(batch.images)
            try FileAttachment.validate(batch.files, images: batch.images)
        }
        return batch
    }
    static func loadFile(_ url: URL, maximumSide: Int = ImageAttachment.maximumSide(count: 1)) throws -> Batch {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentTypeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw ExecError("Attach regular files, not folders, packages, or symbolic links.")
        }
        let name = url.lastPathComponent
        if FileAttachment.isVideo(name) {
            var attachment = FileAttachment(name: name)
            try FileAttachment.validate([attachment])
            attachment.video = try StagedVideo(copying: url)
            return Batch(files: [attachment])
        }
        if values.contentType?.conforms(to: .image) == true {
            return Batch(images: [try ImageDrop.loadFile(url, maximumSide: maximumSide)])
        }
        let limit = ImageAttachment.maximumTotalBytes
        guard (values.fileSize ?? Int.max) <= limit else { throw ExecError(FileAttachment.sizeLimitMessage) }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: limit + 1) ?? Data()
        let attachment = FileAttachment(name: name, data: data)
        try FileAttachment.validate([attachment])
        return Batch(files: [attachment])
    }
}
