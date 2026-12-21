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

    public struct ManagedImage: Equatable, Sendable {
        public let id: UUID
        public let name: String?

        public let aspectRatio: CGFloat?

        public init?(_ image: RemoteJSON) {
            guard let raw = image["id"].string, let id = UUID(uuidString: raw) else { return nil }
            self.id = id
            self.name = image["name"].string
            if let width = image["width"].number, let height = image["height"].number, width > 0, height > 0,
               (width / height).isFinite, width / height > 0 {
                aspectRatio = CGFloat(width / height)
            } else { aspectRatio = nil }
        }
    }

    /// The only source capability exposed to the renderer. Locations and other
    /// source kinds stay on the publishing call; the paired host resolves names.
    public struct IllustrationImages: Hashable, Sendable {
        public let publicationID: UUID
        public let revision: String
        public let names: [String]
    }

    public private(set) var illustrationImages: IllustrationImages?
    public let content: Content
    public private(set) var images: [ManagedImage] = []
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
        // Only build the UUID index if the page actually publishes live images.
        lazy var uuidCounts = messages.reduce(into: [UUID: Int]()) { counts, message in
            if let raw = message["id"].string, raw.utf8.count == 36, let uuid = UUID(uuidString: raw) {
                counts[uuid, default: 0] += 1
            }
        }
        var planIndex: Int?
        for (index, message) in messages.enumerated() {
            if message["role"].string != "tool" { planIndex = message["role"].string == "assistant" ? index : nil }
            guard let id = message["id"].string, !id.isEmpty, seen.insert(id).inserted else { continue }
            switch message["role"].string {
            case "user":
                finishRun()
                calls.removeAll(keepingCapacity: true)
                let images = message["images"].array.compactMap(ManagedImage.init)
                rows.append(Self(id: id, content: .message(message), images: images))
            case "assistant":
                let text = message["text"].string ?? ""
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !message["images"].array.isEmpty {
                    finishRun()
                    rows.append(Self(id: id, content: .message(message)))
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
                        var row = Self(id: id, content: illustration)
                        if name == "show_file", let planIndex, messages[planIndex]["status"].string == "completed",
                           let revision = call["arguments"]["revision"].string, id.utf8.count == 36, let uuid = UUID(uuidString: id) {
                            let disabled = Set(snapshot["metadata"]["disabledTools"].array.compactMap(\.string))
                            let names = declaredImageNames(call["arguments"]["sources"], disabled: disabled)
                            if !names.isEmpty, uuidCounts[uuid] == 1 {
                                row.illustrationImages = .init(publicationID: uuid, revision: revision, names: names)
                            }
                        }
                        rows.append(row)
                    } else {
                        let image = bound ? managedImage(name: name, call: call, result: message) : nil
                        let caption = name == "generate_image" && image != nil ? "" : text
                        let metadata: RemoteJSON = .object(["id": .string(id), "role": .string("tool"), "text": .string(caption)])
                        rows.append(Self(id: id, content: .message(metadata), images: image.map { [$0] } ?? []))
                    }
                }
            default: continue
            }
        }
        finishRun()
        return rows
    }

    private static func managedImage(name: String, call: RemoteJSON, result: RemoteJSON) -> ManagedImage? {
        let details = result["details"], image = details["image"], args = call["arguments"]
        switch (name, details["type"].string, details["origin"].string) {
        case ("generate_image", "image", "generated"): break
        case ("show_file", "shown_image", _):
            guard let id = image["id"].string, args["path"].string == "asset:" + id,
                  let revision = image["sha256"].string, revision.wholeMatch(of: #/[0-9a-f]{64}/#) != nil,
                  args["revision"].string == revision else { return nil }
        default: return nil
        }
        return ManagedImage(image)
    }

    private static func verifiedHTML(name: String, call: RemoteJSON, result: RemoteJSON, caption: String) -> Content? {
        let details = result["details"], args = call["arguments"]
        guard name == "show_file" || name == "show_html", details["type"].string == "html",
              details["version"].number == 1, let path = details["name"].string, path.utf8.count <= 255,
              path.wholeMatch(of: #/[A-Za-z0-9][A-Za-z0-9._-]*\.html/#) != nil,
              args[name == "show_html" ? "name" : "path"].string == path,
              let revision = details["revision"].string, args["revision"].string == revision,
              let summary = args["summary"].string, let text = result["text"].string, summary.utf8.elementsEqual(text.utf8),
              let html = details["source"].string, html.utf8.count <= 256 * 1024, !html.utf8.contains(0),
              !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              SHA256.hash(data: Data(html.utf8)).map({ String(format: "%02x", $0) }).joined() == revision else { return nil }
        return .illustration(source: html, revision: revision, caption: caption)
    }

    /// Fail closed on ambiguous or malformed manifests. Actual location / read
    /// policy is enforced on the host; never turn a source string into a request here.
    private static func declaredImageNames(_ value: RemoteJSON, disabled: Set<String>) -> [String] {
        guard !disabled.contains("show_file"), case let .array(items) = value, items.count <= 12 else { return [] }
        var seen: Set<String> = [], names: [String] = [], hasStream = false
        for item in items {
            guard case let .object(fields) = item,
                  fields.keys.allSatisfy({ ["name", "kind", "source", "refresh", "sha256"].contains($0) }),
                  let name = item["name"].string, name.utf8.count <= 32, name.utf8.allSatisfy({ $0 < 128 }),
                  name.wholeMatch(of: #/[A-Za-z][A-Za-z0-9_-]{0,31}/#) != nil, seen.insert(name).inserted,
                  let source = item["source"].string,
                  let kind = item["kind"].string else { return [] }
            switch item["refresh"] {
            case .null, .bool(false): break
            case .bool(true) where kind == "image" || kind == "text": break
            default: return []
            }
            if item["sha256"] != .null {
                guard kind == "script", let pin = item["sha256"].string,
                      pin.wholeMatch(of: #/[0-9a-f]{64}/#) != nil else { return [] }
            }
            if source.hasPrefix("asset:") {
                guard kind == "image", item["refresh"] == .bool(false), source.utf8.count == 42,
                      UUID(uuidString: String(source.dropFirst(6))) != nil else { return [] }
                names.append(name)
                continue
            }
            guard validDeclaredLocation(source) else { return [] }
            switch kind {
            case "image":
                if !disabled.contains(source.hasPrefix("https://") ? "fetch_content" : "read_file") { names.append(name) }
            case "text": break
            case "script" where source.hasPrefix("https://") || source.hasSuffix(".js"): break
            case "stream" where !hasStream && source.hasPrefix("https://"): hasStream = true
            default: return []
            }
        }
        return names
    }

    // Syntax only: the paired endpoint owns public-address and workspace read policy.
    private static func validDeclaredLocation(_ source: String) -> Bool {
        guard !source.isEmpty, source.utf8.count <= 2048 else { return false }
        if source.hasPrefix("https://") {
            let authority = source.dropFirst(8).prefix { $0 != "/" && $0 != "?" }
            guard !authority.isEmpty, !authority.contains("@"), !source.contains("\\"), !source.contains("#"),
                  source.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
                  let url = URLComponents(string: source), url.host?.isEmpty == false, url.url != nil,
                  url.rangeOfPort == nil || url.port == 443 else { return false }
            return true
        }
        return source.utf8.allSatisfy { $0 < 128 } && source.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { part in
            guard (1...255).contains(part.utf8.count), part.first != ".", part.last != ".",
                  part.wholeMatch(of: #/[A-Za-z0-9_.-]+/#) != nil else { return false }
            return part.prefix { $0 != "." }.uppercased().wholeMatch(of: #/AUX|CON|PRN|NUL|COM[1-9]|LPT[1-9]/#) == nil
        }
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
