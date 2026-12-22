import CryptoKit
import Darwin
import Foundation

/// Shared by the draft and any in-flight submission. Copy while the drop's security scope
/// is open so a later move, edit or deletion of the original cannot change what we send.
final class StagedVideo: Sendable, Equatable {
    let url: URL
    let byteCount: Int
    let sha256: String

    init(copying source: URL) throws {
        let inputFD = open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard inputFD >= 0 else { throw ExecError("Could not open the video attachment.") }
        let input = FileHandle(fileDescriptor: inputFD, closeOnDealloc: true)
        defer { try? input.close() }
        var info = stat()
        guard fstat(inputFD, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
            throw ExecError("Attach a regular video file.")
        }
        let length = Int(info.st_size)

        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(source.pathExtension)
        let outputFD = open(destination.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard outputFD >= 0 else { throw ExecError("Could not create a temporary video attachment.") }
        let output = FileHandle(fileDescriptor: outputFD, closeOnDealloc: true)
        do {
            var hash = SHA256()
            var count = 0
            while count < length {
                try Task.checkCancellation()
                try autoreleasepool {
                    guard let chunk = try input.read(upToCount: min(1024 * 1024, length - count)), !chunk.isEmpty else {
                        throw ExecError("The video changed during import. Attach it again.")
                    }
                    try output.write(contentsOf: chunk)
                    hash.update(data: chunk)
                    count += chunk.count
                }
            }
            try output.close()
            url = destination
            byteCount = count
            sha256 = hash.finalize().map { String(format: "%02x", $0) }.joined()
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    deinit { try? FileManager.default.removeItem(at: url) }
    static func == (lhs: StagedVideo, rhs: StagedVideo) -> Bool { lhs === rhs }
}
