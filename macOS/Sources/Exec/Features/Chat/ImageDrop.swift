import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Copies drop data immediately; saved messages never depend on the original file or a remote URL.
enum ImageDrop {
    @MainActor static func loadImage(_ provider: NSItemProvider, maximumSide: Int) async throws -> ImageAttachment {
        guard let type = provider.registeredTypeIdentifiers.first(where: {
            UTType($0)?.conforms(to: .image) == true
        }) else { throw ExecError("This drop does not contain an image.") }
        let bytes = try await data(from: provider, type: type)
        let name = provider.suggestedName ?? "Image"
        return try await Task.detached(priority: .userInitiated) {
            try normalize(bytes, name: name, maximumSide: maximumSide)
        }.value
    }

    @MainActor static func data(from provider: NSItemProvider, type: String) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: type) { data, error in
                if let data { continuation.resume(returning: data) }
                else { continuation.resume(throwing: error ?? ExecError("Could not read the dropped image.")) }
            }
        }
    }

    static func loadFile(_ url: URL, maximumSide: Int) throws -> ImageAttachment {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, (values.fileSize ?? Int.max) <= ImageAttachment.maximumTotalBytes else {
            throw ExecError("Drop an image file no larger than 32 MiB.")
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: ImageAttachment.maximumTotalBytes + 1) ?? Data()
        return try normalize(data, name: url.lastPathComponent, maximumSide: maximumSide)
    }

    /// Only re-encode previously prepared images if the larger selection requires it.
    static func fit(_ attachment: ImageAttachment, maximumSide: Int) throws -> ImageAttachment {
        guard let source = CGImageSourceCreateWithData(attachment.data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int else {
            throw ExecError("Could not read the draft image.")
        }
        guard max(w, h) > maximumSide else { return attachment }
        let resized = try normalize(attachment.data, name: attachment.name, maximumSide: maximumSide)
        return ImageAttachment(id: attachment.id, name: resized.name, mediaType: resized.mediaType, data: resized.data)
    }

    static func normalize(_ data: Data, name: String, maximumSide: Int,
                          maximumSourceBytes: Int = ImageAttachment.maximumTotalBytes,
                          maximumOutputBytes: Int = ImageAttachment.maximumTotalBytes) throws -> ImageAttachment {
        guard !data.isEmpty, data.count <= maximumSourceBytes,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 32_768, height <= 32_768,
              Double(width) * Double(height) <= 100_000_000,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maximumSide
              ] as CFDictionary) else {
            throw ExecError("Use a valid, non-animated image within the size limit and at most 100 megapixels.")
        }
        let hasAlpha = ![CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        let type: UTType = hasAlpha ? .png : .jpeg
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil) else {
            throw ExecError("Could not prepare the dropped image.")
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(destination), output.length <= maximumOutputBytes else {
            throw ExecError("The image is too large after resizing. Try a smaller image.")
        }
        return ImageAttachment(name: name, mediaType: hasAlpha ? "image/png" : "image/jpeg", data: output as Data)
    }
}
