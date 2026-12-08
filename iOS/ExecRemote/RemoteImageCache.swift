import CryptoKit
import Foundation
import ExecRemote
import ExecTranscript

/// Private Caches storage: <host digest>/<conversation UUID>/<asset UUID or message digest>.
/// Derive MIME from the bytes rather than trusting a sidecar.
struct RemoteImageCache: Sendable {
    static let standard = Self(root: URL.cachesDirectory.appending(path: "ExecRemote/Images-v1"))
    let root: URL
    var byteLimit = 64 * 1024 * 1024
    static let imageLimit = 8 * 1024 * 1024 // Matches the host's MAX_IMAGE_BYTES.
    private static let io = DispatchQueue(label: "ExecRemote.image-cache", qos: .utility)

    struct Namespace: Equatable, Sendable {
        fileprivate let digest: String
        init(_ host: PairedHost) {
            digest = RemoteImageCache.digest([host.invitation.relay, host.invitation.route, host.invitation.hostKey])
        }
    }

    struct Key: Hashable, Sendable {
        fileprivate let filename: String
        init(messageID: String, source: MarkdownImageSource) {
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

    private static func mediaType(_ data: Data) -> String? {
        if data.starts(with: [0x89, 0x50, 0x4e, 0x47, 13, 10, 26, 10]) { return "image/png" }
        if data.starts(with: [0xff, 0xd8, 0xff]) { return "image/jpeg" }
        return nil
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
                guard let size = info.fileSize, size <= Self.imageLimit,
                      let data = try? Data(contentsOf: url), data.count == size,
                      let type = Self.mediaType(data) else {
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
                guard let type = response["mediaType"].string, ["image/png", "image/jpeg"].contains(type),
                      let encoded = response["data"].string, encoded.utf8.count <= ((Self.imageLimit + 2) / 3) * 4,
                      let data = Data(base64Encoded: encoded), data.count <= Self.imageLimit,
                      Self.mediaType(data) == type else {
                    continuation.resume(throwing: RemoteFailure("Invalid or oversized image response.")); return
                }
                // A full/unwritable cache must not prevent viewing valid host bytes.
                try? write(data, to: url)
                continuation.resume(returning: (data, type))
            }
        }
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
