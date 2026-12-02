#if canImport(ExecTranscript)
import ExecTranscript
#endif

/// Display projection only. Never filter the stored/synchronized wire history.
public struct RemoteTranscriptRow: Equatable, Sendable {
    public let id: String
    public enum Content: Equatable, Sendable {
        case message(RemoteJSON)
        case toolRun(count: Int, expanded: Bool)
        case tool(call: RemoteJSON, result: RemoteJSON, expanded: Bool, first: Bool, last: Bool)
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
        var run: [(id: String, call: RemoteJSON, result: RemoteJSON)] = []
        var seen: Set<String> = []
        var runStart = 0

        func finishRun() {
            // Anchor to the last result: prepending older tools to a loaded run
            // changes its count, not the identity of its disclosure.
            guard let last = run.last else { return }
            let id = "tool-run:\(last.id)", open = expanded.contains(id)
            var trace = [Self(id: id, content: .toolRun(count: run.count, expanded: open))]
            if open {
                for (index, tool) in run.enumerated() {
                    let id = "tool:\(tool.id)"
                    trace.append(Self(id: id, content: .tool(call: tool.call, result: tool.result,
                        expanded: expanded.contains(id), first: index == 0, last: index == run.count - 1)))
                }
            }
            // Keep live publications visible, with the settled trace above them.
            rows.insert(contentsOf: trace, at: runStart)
            run.removeAll(keepingCapacity: true)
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
                // A proposal alone isn't a run. Consume its paired result once;
                // sync replaces mutable delegate results in place by message ID.
                guard let callID = message["callID"].string, let call = calls.removeValue(forKey: callID),
                      !(callID.hasPrefix("compaction:") && call["name"].string == "compact") else { continue }
                if run.isEmpty { runStart = rows.endIndex }
                run.append((id, call, message))
                if let text = publicationText(call: call, result: message) {
                    let publication: RemoteJSON = .object(["id": .string(id), "role": .string("assistant"), "text": .string(text)])
                    rows.append(Self(id: id, content: .message(publication)))
                }
            default: continue
            }
        }
        // Indicator visibility is delayed and can be suppressed during approval.
        // It is not evidence that the final tool-only run has settled.
        let live: Bool
        switch snapshot["operation"]["state"].string {
        case "running", "cancelling", "awaiting_approval": live = true
        case nil: live = snapshot["activeToolCallID"].string?.isEmpty == false || snapshot["approval"] != .null || snapshot["generatingToolArguments"].bool
        default: live = false
        }
        if !live { finishRun() }
        return rows
    }

    private static func publicationText(call: RemoteJSON, result: RemoteJSON) -> String? {
        guard result["outcome"].string == "completed" else { return nil }
        let details = result["details"]
        switch (call["name"].string, details["type"].string) {
        case ("generate_image", "image") where details["origin"].string == "generated":
            return details["image"]["name"].string.map { "Generated image: \($0)" } ?? "Generated image"
        case ("show_file", "html"), ("show_file", "svg"), ("show_file", "shown_image"), ("show_html", "html"), ("show_visual", "visual"):
            let parts = [call["arguments"]["title"].string, result["text"].string].compactMap { $0 }.filter { !$0.isEmpty }
            return parts.isEmpty ? "Published result" : parts.joined(separator: "\n")
        default: return nil
        }
    }
}
