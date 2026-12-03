#if canImport(ExecTranscript)
import ExecTranscript
#endif

/// Display projection only. Never filter the stored/synchronized wire history.
public struct RemoteTranscriptRow: Equatable, Sendable {
    public let id: String
    public enum Content: Equatable, Sendable {
        case message(RemoteJSON)
        case toolRun(count: Int, expanded: Bool)
        case tool(call: RemoteJSON, result: RemoteJSON, expanded: Bool, first: Bool = true, last: Bool = true)
    }

    public let content: Content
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
                                  description: call?["arguments"]["description"].string)
    }

    public static func project(_ snapshot: RemoteJSON, expanded: Set<String> = []) -> [Self] {
        var rows: [Self] = []
        var calls: [String: RemoteJSON] = [:]
        typealias Action = (id: String, call: RemoteJSON, result: RemoteJSON)
        var actions: [Action] = []
        var lastIssueID: String?
        var seen: Set<String> = []

        func appendCard(_ action: Action, first: Bool = true, last: Bool = true) {
            let id = "tool:\(action.id)"
            rows.append(Self(id: id, content: .tool(call: action.call, result: action.result,
                expanded: expanded.contains(id), first: first, last: last)))
        }
        func finishRun() {
            guard let last = actions.last else { return }
            defer { actions.removeAll(keepingCapacity: true); lastIssueID = nil }
            // Keep a live issue's badge stable as successful results arrive or
            // older actions are prepended with history.
            let id = "tool-run:\(lastIssueID ?? last.id)", open = expanded.contains(id)
            rows.append(Self(id: id, content: .toolRun(count: actions.count, expanded: open)))
            guard open else { return }
            for (index, action) in actions.enumerated() {
                appendCard(action, first: index == 0, last: index == actions.count - 1)
            }
        }

        for message in snapshot["messages"].array {
            guard let id = message["id"].string, !id.isEmpty, seen.insert(id).inserted else { continue }
            switch message["role"].string {
            case "user":
                finishRun()
                calls.removeAll(keepingCapacity: true)
                rows.append(Self(id: id, content: .message(message)))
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
                let outcome = message["outcome"].string
                guard outcome != "running" else { continue }
                let call = calls.removeValue(forKey: callID)
                let name = call?["name"].string
                if callID.hasPrefix("compaction:"), name == nil || name == "compact" { continue }
                let issue = ToolDisplayMetadata.isUnsuccessful(outcome)
                // Preserve unpaired failures on a paged transcript until their plan is backfilled.
                guard call != nil || issue else { continue }
                actions.append((id, call ?? .null, message))
                if issue { lastIssueID = id }
                if outcome == "completed", let call, let name,
                   let text = publicationText(name: name, call: call, result: message) {
                    finishRun()
                    // Remote publications have metadata, not trusted preview bytes.
                    rows.append(Self(id: id, content: .message(.object(["id": .string(id), "role": .string("tool"), "text": .string(text)]))))
                }
            default: continue
            }
        }
        // Approvals and cancellation can hide the indicator before the turn settles.
        let live: Bool
        switch snapshot["operation"]["state"].string {
        case "running", "cancelling", "awaiting_approval": live = true
        case nil: live = snapshot["activeToolCallID"].string?.isEmpty == false || snapshot["approval"] != .null || snapshot["generatingToolArguments"].bool
        default: live = false
        }
        if !live || lastIssueID != nil { finishRun() }
        return rows
    }

    private static func publicationText(name: String, call: RemoteJSON, result: RemoteJSON) -> String? {
        let details = result["details"]
        switch (name, details["type"].string) {
        case ("generate_image", "image") where details["origin"].string == "generated":
            return result["details"]["image"]["name"].string.map { "Generated image: \($0)" } ?? "Generated image"
        case ("take_screenshot", _) where call["arguments"]["target"].string == "list_windows" || details["type"].string == "windows": return nil
        case ("take_screenshot", _): return "Screenshot — preview unavailable"
        case ("show_file", "html"), ("show_file", "svg"), ("show_file", "shown_image"), ("show_html", "html"), ("show_visual", "visual"):
            let parts = [call["arguments"]["title"].string, result["text"].string].compactMap { $0 }.filter { !$0.isEmpty }
            return parts.isEmpty ? "Published result" : parts.joined(separator: "\n")
        case ("show_file", _), ("show_html", _), ("show_visual", _), ("generate_image", _): return "Preview unavailable"
        default: return nil
        }
    }
}
