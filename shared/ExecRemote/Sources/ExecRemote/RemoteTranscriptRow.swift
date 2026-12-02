#if canImport(ExecTranscript)
import ExecTranscript
#endif

/// Display projection only. Never filter the stored/synchronized wire history.
public struct RemoteTranscriptRow: Equatable, Sendable {
    public let id: String
    public let message: RemoteJSON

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

    public static func project(_ snapshot: RemoteJSON) -> [Self] {
        var calls: [String: RemoteJSON] = [:]
        var seen: Set<String> = []
        return snapshot["messages"].array.compactMap { message in
            guard let id = message["id"].string, !id.isEmpty, seen.insert(id).inserted else { return nil }
            switch message["role"].string {
            case "user": return Self(id: id, message: message)
            case "assistant":
                for call in message["calls"].array { if let id = call["id"].string { calls[id] = call } }
                guard !(message["text"].string ?? "").isEmpty || !message["images"].array.isEmpty else { return nil }
                return Self(id: id, message: message)
            case "tool":
                guard message["outcome"].string == "completed", let callID = message["callID"].string,
                      let call = calls[callID] else { return nil }
                let details = message["details"], args = call["arguments"]
                let text: String
                switch (call["name"].string, details["type"].string) {
                case ("generate_image", "image") where details["origin"].string == "generated":
                    text = details["image"]["name"].string.map { "Generated image: \($0)" } ?? "Generated image"
                case ("show_file", "html"), ("show_file", "svg"), ("show_file", "shown_image"), ("show_html", "html"), ("show_visual", "visual"):
                    let parts = [args["title"].string, message["text"].string].compactMap { $0 }.filter { !$0.isEmpty }
                    text = parts.isEmpty ? "Published result" : parts.joined(separator: "\n")
                default: return nil
                }
                return Self(id: id, message: .object(["id": .string(id), "role": .string("assistant"), "text": .string(text)]))
            default: return nil
            }
        }
    }
}
