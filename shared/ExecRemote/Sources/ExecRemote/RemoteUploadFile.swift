import Foundation

/// Keeps picker bytes independent of the provider's security-scoped URL.
/// Copies of a draft share the same private snapshot until send or removal.
public final class RemoteUploadFile: Sendable {
    private let snapshot: URL?
    private let bytes: Data?
    public let size: Int

    public init(copying url: URL) throws {
        let fm = FileManager.default
        let copy = fm.temporaryDirectory.appending(path: UUID().uuidString)
        do {
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw CocoaError(.fileReadUnsupportedScheme) }
            try fm.copyItem(at: url, to: copy)
            let values = try copy.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true, let count = values.fileSize else { throw CocoaError(.fileReadUnknown) }
            size = count
            snapshot = copy
            bytes = nil
        } catch {
            try? fm.removeItem(at: copy)
            throw error
        }
    }

    public init(data: Data) {
        size = data.count
        bytes = data
        snapshot = nil
    }

    deinit { if let snapshot { try? FileManager.default.removeItem(at: snapshot) } }

    func chunk(at offset: Int, length: Int) throws -> Data {
        if let bytes { return bytes.dropFirst(offset).prefix(length) }
        guard let snapshot else { throw CocoaError(.fileReadUnknown) }
        if length == 0 { return Data() }
        let handle = try FileHandle(forReadingFrom: snapshot)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        guard let chunk = try handle.read(upToCount: length), chunk.count == length else { throw CocoaError(.fileReadCorruptFile) }
        return chunk
    }
}
