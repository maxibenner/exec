import CryptoKit
import Foundation

struct ToolCall: Codable, Sendable, Equatable {
    let id: String
    let name: String
    let arguments: String
}

struct ToolResult: Codable, Sendable, Equatable {
    struct AppliedEdit: Codable, Sendable, Equatable {
        let path: String
        let diff: String
    }
    let call: ToolCall
    let text: String
    var edit: AppliedEdit?
    var webSearch: WebSearchResult?
    var screenshot: ImageAttachment?
    var generatedImage: ImageAttachment?
    var visual: VisualWidget?
    var outcome: String?
    var pageText: String?
}

extension VisualWidget {
    static func completed(call: ToolCall, outcome: String?, version: Double?) -> Self? {
        guard call.name == "show_visual", outcome == "completed", version == 1,
              let visual = try? CodingTools.decode(Self.self, call), visual.authoredDocument == nil,
              (180...520).contains(visual.preferredHeight)
        else { return nil }
        return visual
    }

    static func published(call: ToolCall, outcome: String?, version: Double?, name: String?,
                          revision: String?, source: String?) -> Self? {
        struct Publication: Decodable {
            let name, revision, title, summary: String
            let preferred_height: Int
        }
        guard call.name == "show_html", outcome == "completed", version == 1,
              let name, name.utf8.count <= 255, name.wholeMatch(of: #/[A-Za-z0-9][A-Za-z0-9._-]*\.html/#) != nil,
              let revision, revision.utf8.count == 64, let source, !source.isEmpty, source.utf8.count <= 24 * 1024,
              let args = try? CodingTools.decode(Publication.self, call), args.name.utf8.elementsEqual(name.utf8),
              args.revision == revision, (180...520).contains(args.preferred_height),
              SHA256.hash(data: Data(source.utf8)).map({ String(format: "%02x", $0) }).joined() == revision
        else { return nil }
        return .document(name: name, source: source, title: args.title, summary: args.summary, preferredHeight: args.preferred_height)
    }
}

enum CodingTools {
    // Display metadata must never affect command validation or execution.
    // Older persisted calls may not include a description.
    static func shellDescription(_ call: ToolCall) -> String? {
        guard call.name == "shell" else { return nil }
        struct Arguments: Decodable { let description: String? }
        guard let arguments = try? decode(Arguments.self, call),
              let description = arguments.description?.trimmingCharacters(in: .whitespacesAndNewlines),
              !description.isEmpty else { return nil }
        return description
    }

    static func decode<T: Decodable>(_ type: T.Type, _ call: ToolCall) throws -> T {
        guard call.arguments.utf8.count <= 32_768 else { throw ExecError("Tool arguments exceeded 32 KiB.") }
        do { return try JSONDecoder().decode(type, from: Data(call.arguments.utf8)) }
        catch { throw ExecError("Invalid arguments for \(call.name).") }
    }
}
