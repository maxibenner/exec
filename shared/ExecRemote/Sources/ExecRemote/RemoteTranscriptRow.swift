import CryptoKit
import Foundation
#if canImport(ExecTranscript)
import ExecTranscript
#endif

/// Display projection only. Never filter the stored/synchronized wire history.
public struct RemoteTranscriptRow: Equatable, Sendable {
    public let id: String
    public enum Content: Equatable, Sendable {
        case message(RemoteJSON)
        case illustration(source: String, revision: String, caption: String)
        case toolRun(count: Int, expanded: Bool)
        case tool(call: RemoteJSON, result: RemoteJSON, expanded: Bool, first: Bool = true, last: Bool = true)
    }

    public struct ImageDownload: Equatable, Sendable {
        public let id: UUID
        public let name: String?

        fileprivate init?(_ image: RemoteJSON) {
            guard let raw = image["id"].string, let id = UUID(uuidString: raw) else { return nil }
            self.id = id
            self.name = image["name"].string
        }
    }

    public let content: Content
    public private(set) var downloads: [ImageDownload] = []
    public var message: RemoteJSON {
        if case .message(let value) = content { return value }
        return .null
    }

    public static func activeCall(in snapshot: RemoteJSON) -> RemoteJSON? {
        guard let id = snapshot["activeToolCallID"].string, !id.isEmpty else { return nil }
        for message in snapshot["messages"].array.reversed() where message["role"].string == "assistant" {
            if let call = message["calls"].array.first(where: { $0["id"].string == id }) { return call }
        }
        return nil
    }

    public static func toolActivityLabel(in snapshot: RemoteJSON) -> String? {
        guard snapshot["operation"]["state"].string == "running", snapshot["approval"] == .null else { return nil }
        guard snapshot["activeToolCallID"].string?.isEmpty == false else {
            return ToolActivity.argumentGenerationLabel(generatingToolArguments: snapshot["generatingToolArguments"].bool,
                                                        generatingIllustration: snapshot["generatingIllustration"].bool)
        }
        let call = activeCall(in: snapshot)
        // The executing call can be outside the loaded page.
        return ToolActivity.label(name: call?["name"].string ?? snapshot["activeToolName"].string ?? "",
                                  description: call?["arguments"]["description"].string,
                                  target: call?["arguments"]["target"].string)
    }

    public static func project(_ snapshot: RemoteJSON, expanded: Set<String> = [], preservingRunIDs: Set<String> = []) -> [Self] {
        var rows: [Self] = []
        var calls: [String: RemoteJSON] = [:]
        typealias Action = (id: String, call: RemoteJSON, result: RemoteJSON)
        var actions: [Action] = []
        var seen: Set<String> = []

        func finishRun() {
            guard let first = actions.first else { return }
            defer { actions.removeAll(keepingCapacity: true) }
            // Anchor to the first visible result. If paging reveals earlier results
            // in this run, retain the badge the reader has already seen.
            let anchor = actions.first { preservingRunIDs.contains("tool-run:\($0.id)") } ?? first
            let id = "tool-run:\(anchor.id)", open = expanded.contains(id)
            rows.append(Self(id: id, content: .toolRun(count: actions.count, expanded: open)))
            guard open else { return }
            for (index, action) in actions.enumerated() {
                let cardID = "tool:\(action.id)"
                rows.append(Self(id: cardID, content: .tool(call: action.call, result: action.result,
                    expanded: expanded.contains(cardID), first: index == 0, last: index == actions.count - 1)))
            }
        }

        let messages = snapshot["messages"].array
        var planIndex: Int?
        var knownImages: [UUID: ImageDownload] = [:]
        for (index, message) in messages.enumerated() {
            if message["role"].string != "tool" { planIndex = message["role"].string == "assistant" ? index : nil }
            guard let id = message["id"].string, !id.isEmpty, seen.insert(id).inserted else { continue }
            switch message["role"].string {
            case "user":
                finishRun()
                calls.removeAll(keepingCapacity: true)
                let images = message["images"].array.compactMap(ImageDownload.init)
                for image in images { knownImages[image.id] = image }
                rows.append(Self(id: id, content: .message(message), downloads: images))
            case "assistant":
                let text = message["text"].string ?? ""
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !message["images"].array.isEmpty {
                    finishRun()
                    var downloads: [ImageDownload] = []
                    if !knownImages.isEmpty, text.contains("!["), text.contains("asset:") {
                        var used: Set<UUID> = []
                        func collect(_ block: MarkdownBlock) {
                            for ref in block.imageReferences {
                                if case .asset(let id) = ref.source, let image = knownImages[id], used.insert(id).inserted {
                                    downloads.append(image)
                                }
                            }
                            block.children.forEach(collect)
                        }
                        MarkdownDocument.parse(text).forEach(collect)
                    }
                    rows.append(Self(id: id, content: .message(message), downloads: downloads))
                }
                for call in message["calls"].array {
                    if let id = call["id"].string, !id.isEmpty { calls[id] = call }
                }
            case "tool":
                guard let callID = message["callID"].string, !callID.isEmpty else { continue }
                switch message["outcome"].string {
                case "failed", "denied", "interrupted", "not_executed":
                    // Retain issues from quiet tools and at history page boundaries.
                    actions.append((id, calls.removeValue(forKey: callID) ?? .null, message))
                    continue
                case "completed": break
                default: continue // Mutable delegation progress isn't a finalized result.
                }
                guard let call = calls.removeValue(forKey: callID) else { continue }
                let name = call["name"].string ?? "Tool"
                if name == "compact", callID.hasPrefix("compaction:") { continue }
                switch ToolDisplayMetadata(name: name).transcriptStyle(target: call["arguments"]["target"].string,
                                                                        resultType: message["details"]["type"].string) {
                case .activityOnly: continue
                case .action: actions.append((id, call, message))
                case .publication:
                    finishRun()
                    let text = publicationText(name: name, call: call, result: message)
                    // A provider ID alone isn't a publication binding. The result must
                    // follow its own plan at the ordinal of its own call on this page.
                    let bound = planIndex.map { plan in
                        let calls = messages[plan]["calls"].array, ordinal = index - plan - 1
                        return calls.indices.contains(ordinal) && calls[ordinal] == call
                    } ?? false
                    if bound, let illustration = verifiedHTML(name: name, call: call, result: message, caption: text) {
                        rows.append(Self(id: id, content: illustration))
                    } else {
                        let image = bound ? managedImage(name: name, call: call, result: message) : nil
                        if let image { knownImages[image.id] = image }
                        let metadata: RemoteJSON = .object(["id": .string(id), "role": .string("tool"), "text": .string(text)])
                        rows.append(Self(id: id, content: .message(metadata), downloads: image.map { [$0] } ?? []))
                    }
                }
            default: continue
            }
        }
        finishRun()
        return rows
    }

    private static func managedImage(name: String, call: RemoteJSON, result: RemoteJSON) -> ImageDownload? {
        let details = result["details"], image = details["image"], args = call["arguments"]
        switch (name, details["type"].string, details["origin"].string) {
        case ("generate_image", "image", "generated"): break
        case ("show_file", "shown_image", _):
            guard let id = image["id"].string, args["path"].string == "asset:" + id,
                  let revision = image["sha256"].string, revision.wholeMatch(of: #/[0-9a-f]{64}/#) != nil,
                  args["revision"].string == revision else { return nil }
        default: return nil
        }
        return ImageDownload(image)
    }

    private static func verifiedHTML(name: String, call: RemoteJSON, result: RemoteJSON, caption: String) -> Content? {
        let details = result["details"], args = call["arguments"]
        guard name == "show_file" || name == "show_html", details["type"].string == "html",
              details["version"].number == 1, let path = details["name"].string, path.utf8.count <= 255,
              path.wholeMatch(of: #/[A-Za-z0-9][A-Za-z0-9._-]*\.html/#) != nil,
              args[name == "show_html" ? "name" : "path"].string == path,
              let revision = details["revision"].string, args["revision"].string == revision,
              let summary = args["summary"].string, let text = result["text"].string, summary.utf8.elementsEqual(text.utf8),
              let html = details["source"].string, html.utf8.count <= 24 * 1024, !html.utf8.contains(0),
              !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              SHA256.hash(data: Data(html.utf8)).map({ String(format: "%02x", $0) }).joined() == revision else { return nil }
        return .illustration(source: html, revision: revision, caption: caption)
    }

    private static func publicationText(name: String, call: RemoteJSON, result: RemoteJSON) -> String {
        let details = result["details"]
        switch (name, details["type"].string) {
        case ("generate_image", "image") where details["origin"].string == "generated":
            return result["details"]["image"]["name"].string.map { "Generated image: \($0)" } ?? "Generated image"
        case ("show_file", "html"), ("show_file", "svg"), ("show_file", "shown_image"), ("show_html", "html"), ("show_visual", "visual"):
            let parts = [call["arguments"]["title"].string, result["text"].string].compactMap { $0 }.filter { !$0.isEmpty }
            return parts.isEmpty ? "Published result" : parts.joined(separator: "\n")
        default: return "Preview unavailable"
        }
    }
}
