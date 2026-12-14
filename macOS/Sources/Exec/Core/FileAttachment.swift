import Foundation

/// Draft bytes are copied at drop time. Transcript attachments keep only the managed reference.
struct FileAttachment: Identifiable, Codable, Sendable, Equatable {
    let id: UUID
    let name: String
    var data: Data = Data()
    var path: String?

    init(id: UUID = UUID(), name: String, data: Data = Data(), path: String? = nil) {
        self.id = id; self.name = name; self.data = data; self.path = path
    }
    static let maximumCount = 4
    static let sizeLimitMessage = "Attached files and images must fit together within 32 MiB."

    static func isAudio(_ name: String) -> Bool {
        ["wav", "mp3", "m4a"].contains((name as NSString).pathExtension.lowercased())
    }

    static func validate(_ files: [Self], images: [ImageAttachment] = []) throws {
        guard files.count <= maximumCount, files.allSatisfy({
            !$0.name.isEmpty && $0.name.utf8.count <= 255 &&
            ![".", ".."].contains($0.name) && !$0.name.contains("/") && !$0.name.contains("\\") &&
            $0.name.rangeOfCharacter(from: .controlCharacters) == nil
        }) else { throw ExecError("Attach up to four files with valid filenames.") }
        // Native audio IDs refer to these files; count their bytes only once.
        let fileBytes = files.reduce(0) { $0 + $1.data.count }
        guard fileBytes + images.reduce(0, { $0 + $1.data.count }) <= ImageAttachment.maximumTotalBytes else {
            throw ExecError(sizeLimitMessage)
        }
    }
}
