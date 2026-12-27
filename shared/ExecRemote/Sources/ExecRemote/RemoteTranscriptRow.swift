import Foundation
#if canImport(ExecTranscript)
import ExecTranscript
#endif

extension RemoteJSON {
    public var displayToolName: String {
        ToolDisplayMetadata.displayName(for: self["name"].string ?? "Tool", mode: self["arguments"]["mode"].string)
    }
}

/// Display projection only. Never filter the stored/synchronized wire history.
public struct RemoteTranscriptRow: Equatable, Sendable {
    public let id: String
    public enum Content: Equatable, Sendable {
        case message(RemoteJSON)
        case site(Site)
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

    /// Local roots and paths belong to the host. A result ID, not a path
    /// supplied by the page, identifies the publication to the paired API.
    public struct Site: Hashable, Sendable {
        public let messageID: UUID
        public let onlineURL: URL?
        public let preferredHeight: Int?

        fileprivate init?(messageID: UUID, details: RemoteJSON) {
            guard details["type"].string == "site", let path = details["path"].string, !path.isEmpty else { return nil }
            switch details["root"] {
            case .null:
                guard let url = URL(string: path), ["http", "https"].contains(url.scheme?.lowercased()),
                      url.host?.isEmpty == false, url.user == nil, url.password == nil else { return nil }
                onlineURL = url
            case let .string(root) where !root.isEmpty:
                onlineURL = nil
            default: return nil
            }
            self.messageID = messageID
            preferredHeight = details["preferredHeight"].number.flatMap { Int(exactly: $0) }
        }
    }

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
        guard snapshot["activeToolCallID"].string?.isEmpty == false else { return nil }
        let call = activeCall(in: snapshot)
        // The executing call can be outside the loaded page.
        return ToolActivity.label(name: call?["name"].string ?? snapshot["activeToolName"].string ?? "",
                                  description: call?["arguments"]["description"].string,
                                  target: call?["arguments"]["target"].string,
                                  mode: call?["arguments"]["mode"].string ?? snapshot["activeToolMode"].string)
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
        // Only build the UUID index if the page actually publishes sites.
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
                let name = call.displayToolName
                if name == "compact", callID.hasPrefix("compaction:") { continue }
                switch ToolDisplayMetadata(name: name).transcriptStyle(target: call["arguments"]["target"].string,
                                                                        resultType: message["details"]["type"].string) {
                case .activityOnly: continue
                case .action: actions.append((id, call, message))
                case .publication:
                    finishRun()
                    let text = publicationText(name: name, result: message)
                    // A provider ID alone isn't a publication binding. The result must
                    // follow its own plan at the ordinal of its own call on this page.
                    let bound = planIndex.map { plan in
                        let calls = messages[plan]["calls"].array, ordinal = index - plan - 1
                        return calls.indices.contains(ordinal) && calls[ordinal] == call
                    } ?? false
                    if bound, name == "show_file", let planIndex, messages[planIndex]["status"].string == "completed",
                       id.utf8.count == 36, let uuid = UUID(uuidString: id), uuidCounts[uuid] == 1,
                       !snapshot["metadata"]["disabledTools"].array.contains(.string("show_file")),
                       let site = Site(messageID: uuid, details: message["details"]) {
                        rows.append(Self(id: id, content: .site(site)))
                    } else {
                        let image = bound ? managedImage(name: name, result: message) : nil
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

    private static func managedImage(name: String, result: RemoteJSON) -> ManagedImage? {
        let details = result["details"]
        guard name == "generate_image", details["type"].string == "image",
              details["origin"].string == "generated" else { return nil }
        return ManagedImage(details["image"])
    }

    private static func publicationText(name: String, result: RemoteJSON) -> String {
        let details = result["details"]
        switch (name, details["type"].string) {
        case ("generate_image", "image") where details["origin"].string == "generated":
            return result["details"]["image"]["name"].string.map { "Generated image: \($0)" } ?? "Generated image"
        default: return "Preview unavailable"
        }
    }
}
