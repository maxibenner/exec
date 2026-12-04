import Foundation

/// The range is relative to the rendered text of this particular message surface (UTF-16).
struct InvestigationAnchor: Codable, Hashable {
    let messageID: UUID
    let surface: String
    let range: NSRange
    let quote: String

    var isValid: Bool {
        !surface.isEmpty && range.location >= 0 && range.length > 0 &&
            range.length <= Int.max - range.location && !quote.allSatisfy(\.isWhitespace)
    }
}

/// The entire on-disk payload of a completed investigation. No transcript or request context.
struct InvestigationRecord: Identifiable, Codable, Equatable {
    let id: UUID
    let anchor: InvestigationAnchor
    let query: String
    let answer: String
}

/// One atomic file per session, in completion order. This is intentionally a purgeable cache.
struct InvestigationCache: Equatable {
    let directory: URL?

    init(temporaryDirectory: URL = FileManager.default.temporaryDirectory,
         profile: AgentBundleConfiguration? = try? AgentBundleConfiguration()) {
        // Never fall back to the production namespace for a malformed bundle override.
        directory = profile.map {
            temporaryDirectory.appendingPathComponent("local.exec.investigations.\($0.profileName)", isDirectory: true)
        }
    }

    private func file(_ sessionID: UUID) throws -> URL {
        guard let directory else { throw ExecError("Invalid investigation cache profile.") }
        return directory.appendingPathComponent(sessionID.uuidString).appendingPathExtension("json")
    }

    func load(_ sessionID: UUID) throws -> [InvestigationRecord] {
        do {
            let data = try Data(contentsOf: file(sessionID))
            return try JSONDecoder().decode([InvestigationRecord].self, from: data)
        } catch CocoaError.fileReadNoSuchFile { return [] }
    }

    func append(_ record: InvestigationRecord, sessionID: UUID) throws -> [InvestigationRecord] {
        let destination = try file(sessionID)
        let records = try load(sessionID) + [record]
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(records).write(to: destination, options: .atomic)
        return records
    }

    func remove(_ sessionID: UUID) throws {
        do { try FileManager.default.removeItem(at: file(sessionID)) }
        catch CocoaError.fileNoSuchFile { /* No completed investigations. */ }
    }
}
