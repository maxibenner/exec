import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
import ExecRemote
import ExecTranscript

/// Private Caches storage: <host digest>/<conversation UUID>/<asset UUID or scoped image digest>.
/// Derive MIME from the bytes rather than trusting a sidecar.
struct RemoteImageCache: Sendable {
    static let standard = Self(root: URL.cachesDirectory.appending(path: "ExecRemote/Images-v1"))
    let root: URL
    var byteLimit = 64 * 1024 * 1024
    static let imageLimit = MessageImageLimits.bytes
    private static let io = DispatchQueue(label: "ExecRemote.image-cache", qos: .utility)

    struct Namespace: Equatable, Sendable {
        fileprivate let digest: String
        init(_ host: PairedHost) {
            digest = RemoteImageCache.digest([host.invitation.relay, host.invitation.route, host.invitation.hostKey])
        }
    }

    struct Key: Hashable, Sendable {
        fileprivate let filename: String
        fileprivate let illustration: Bool
        fileprivate let limit: Int

        init(publication: RemoteTranscriptRow.IllustrationImages, name: String) {
            illustration = true
            limit = 2 * 1024 * 1024
            filename = "illustration-" + RemoteImageCache.digest([publication.publicationID.uuidString, publication.revision, name])
        }
        init(messageID: String, source: MarkdownImageSource) {
            illustration = false
            if case .asset = source { limit = RemoteImageCache.imageLimit } else { limit = 8 * 1024 * 1024 }
            switch source {
            case let .asset(id): filename = id.uuidString // Preserve existing downloads.
            case let .workspace(path): filename = "message-" + RemoteImageCache.digest([messageID, "workspace", path])
            case let .https(url): filename = "message-" + RemoteImageCache.digest([messageID, "https", url])
            }
        }
    }

    private static func digest(_ fields: [String]) -> String {
        var hash = SHA256()
        for field in fields {
            hash.update(data: Data("\(field.utf8.count):".utf8))
            hash.update(data: Data(field.utf8))
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // The composer already normalized these bytes. Carry just their description
    // in the optimistic row and verify an upload receipt before indexing the bytes.
    struct PhotoMetadata: Sendable {
        let width: Int
        let height: Int
        let mediaType: String
        private let sha256: String

        init?(_ data: Data) {
            guard data.count <= imageLimit, let type = imageType(data),
                  let (width, height) = dimensions(data, type: type) else { return nil }
            self.width = width; self.height = height
            mediaType = mime(type)
            sha256 = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }

        func matches(_ reference: RemoteJSON, byteCount: Int) -> Bool {
            reference["mediaType"].string == mediaType && reference["byteCount"].number == Double(byteCount)
                && reference["sha256"].string?.lowercased() == sha256
        }
    }

    private static func imageType(_ data: Data) -> UTType? {
        if data.starts(with: [0x89, 0x50, 0x4e, 0x47, 13, 10, 26, 10]) { return .png }
        if data.starts(with: [0xff, 0xd8, 0xff]) { return .jpeg }
        return nil
    }

    private static func mime(_ type: UTType) -> String { type == .png ? "image/png" : "image/jpeg" }

    private static func dimensions(_ data: Data, type: UTType, illustration: Bool = false) -> (Int, Int)? {
        guard let image = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetType(image) as String? == type.identifier,
              CGImageSourceGetStatus(image) == .statusComplete, CGImageSourceGetCount(image) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
              let w = properties[kCGImagePropertyPixelWidth] as? Int, (1...8192).contains(w),
              let h = properties[kCGImagePropertyPixelHeight] as? Int, (1...8192).contains(h), (!illustration || w * h <= 32_000_000)
        else { return nil }
        return (w, h)
    }

    private static func mediaType(_ data: Data, for key: Key) -> String? {
        guard let type = imageType(data), !key.illustration || dimensions(data, type: type, illustration: true) != nil else { return nil }
        return mime(type)
    }

    private static func payload(_ response: RemoteJSON, for key: Key) -> (String, Substring)? {
        if key.illustration {
            guard let url = response["value"].string,
                  url.utf8.count <= ((key.limit + 2) / 3) * 4 + "data:image/jpeg;base64,".utf8.count else { return nil }
            for type in ["image/png", "image/jpeg"] {
                let prefix = "data:\(type);base64,"
                if url.hasPrefix(prefix) { return (type, url.dropFirst(prefix.count)) }
            }
            return nil
        }
        guard let type = response["mediaType"].string, let data = response["data"].string else { return nil }
        return (type, data[...])
    }

    private func file(_ host: Namespace, _ conversation: UUID, _ image: Key) -> URL {
        root.appending(path: host.digest).appending(path: conversation.uuidString).appending(path: image.filename)
    }

    // Submit reads/writes from the store's isolation, in order with invalidations;
    // no unstructured task can enqueue an obsolete write after a purge.
    @MainActor func read(_ host: Namespace, _ conversation: UUID, _ image: Key) async -> (Data, String)? {
        let url = file(host, conversation, image)
        return await withCheckedContinuation { continuation in
            Self.io.async {
                let fm = FileManager.default
                guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      info.isRegularFile == true else { continuation.resume(returning: nil); return }
                guard let size = info.fileSize, size <= image.limit,
                      let data = try? Data(contentsOf: url), data.count == size,
                      let type = Self.mediaType(data, for: image) else {
                    try? fm.removeItem(at: url)
                    continuation.resume(returning: nil); return
                }
                try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
                continuation.resume(returning: (data, type))
            }
        }
    }

    @MainActor func store(_ response: RemoteJSON, _ host: Namespace, _ conversation: UUID, _ image: Key) async throws -> (Data, String) {
        let url = file(host, conversation, image)
        return try await withCheckedThrowingContinuation { continuation in
            Self.io.async {
                guard let (type, encoded) = Self.payload(response, for: image), encoded.utf8.count <= ((image.limit + 2) / 3) * 4,
                      let data = Data(base64Encoded: String(encoded)),
                      let payload = store(data, type: type, for: image, at: url) else {
                    continuation.resume(throwing: RemoteFailure("Invalid or oversized image response.")); return
                }
                continuation.resume(returning: payload)
            }
        }
    }

    /// Queue the original upload bytes in the same asset slot as a download before history can expose them.
    @MainActor func seedUpload(_ data: Data, _ host: Namespace, _ conversation: UUID, asset: UUID, mediaType: String) {
        let image = Key(messageID: "", source: .asset(asset))
        let url = file(host, conversation, image)
        Self.io.async { _ = store(data, type: mediaType, for: image, at: url) }
    }

    private func store(_ data: Data, type: String, for image: Key, at url: URL) -> (Data, String)? {
        guard data.count <= image.limit, Self.mediaType(data, for: image) == type else { return nil }
        // A full or unwritable cache must not prevent viewing valid bytes.
        try? write(data, to: url)
        return (data, type)
    }

    private func write(_ data: Data, to url: URL) throws {
        guard data.count <= byteLimit else { return }
        let fm = FileManager.default, dir = url.deletingLastPathComponent()
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        var entries: [(url: URL, size: Int, date: Date)] = []
        var total = data.count, scanFailed = false
        guard let files = fm.enumerator(at: root, includingPropertiesForKeys: keys, errorHandler: { _, _ in
            scanFailed = true; return false
        }) else { return }
        for case let file as URL in files where file != url {
            let info = try file.resourceValues(forKeys: Set(keys))
            if info.isRegularFile == true, let size = info.fileSize {
                total += size
                entries.append((file, size, info.contentModificationDate ?? .distantPast))
            }
        }
        guard !scanFailed else { return }
        if total > byteLimit {
            for entry in entries.sorted(by: { $0.date < $1.date }) {
                try fm.removeItem(at: entry.url)
                // Drop empty conversation/host directories along with their last asset.
                let conversation = entry.url.deletingLastPathComponent()
                let host = conversation.deletingLastPathComponent()
                if host.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path {
                    for directory in [conversation, host] where (try? fm.contentsOfDirectory(atPath: directory.path).isEmpty) == true {
                        try? fm.removeItem(at: directory)
                    }
                }
                total -= entry.size
                if total <= byteLimit { break }
            }
        }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic, .completeFileProtection])
    }

    func purge(_ host: Namespace, conversation: UUID? = nil) {
        let directory = root.appending(path: host.digest)
        Self.io.sync {
            try? FileManager.default.removeItem(at: conversation.map { directory.appending(path: $0.uuidString) } ?? directory)
        }
    }

    func retain(_ conversations: Set<UUID>, on host: Namespace) {
        let directory = root.appending(path: host.digest)
        Self.io.async {
            let fm = FileManager.default
            for child in (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] {
                if let id = UUID(uuidString: child.lastPathComponent), !conversations.contains(id) {
                    try? fm.removeItem(at: child)
                }
            }
        }
    }
}
