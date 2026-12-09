#if DEBUG && targetEnvironment(simulator)
import CryptoKit
import Foundation
import ExecRemote

/// Transcript-only fake responses. Time advances the synthetic response on
/// ordinary store reads; no model, network, Keychain, or background producer.
@MainActor enum TranscriptUIFixture {
    static var enabled: Bool { ProcessInfo.processInfo.arguments.contains("--transcript-fixture") }
    // The real store scopes managed-image reads to a UUID conversation.
    static var lightboxSessionID: String? {
        enabled && ProcessInfo.processInfo.arguments.contains("--transcript-lightbox") ? "00000000-0000-4000-8000-000000000001" : nil
    }
    private static let imageID = "00000000-0000-4000-8000-000000000002"
    private static let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGPgEpEDAABoAD1UCKP3AAAAAElFTkSuQmCC"
    private static let lightboxMessages: [RemoteJSON] = {
        let html = "<!doctype html><img alt='Illustration tile' width='96' height='64' src='data:image/png;base64,\(png)'>"
        let revision = SHA256.hash(data: Data(html.utf8)).map { String(format: "%02x", $0) }.joined()
        let args: RemoteJSON = .object(["path": .string("tile.html"), "revision": .string(revision), "summary": .string("Illustration fixture")])
        return [.object(["id": .string("photo"), "role": .string("user"), "text": .string("Lightbox fixture"),
                         "images": .array([.object(["id": .string(imageID), "name": .string("Transcript tile"), "width": .number(1), "height": .number(1)])])]),
                .object(["id": .string("plan"), "role": .string("assistant"), "status": .string("completed"),
                         "calls": .array([.object(["id": .string("show"), "name": .string("show_file"), "arguments": args])])]),
                .object(["id": .string("board"), "role": .string("tool"), "callID": .string("show"), "outcome": .string("completed"),
                         "text": args["summary"], "details": .object(["type": .string("html"), "version": .number(1), "name": args["path"],
                                                                  "revision": args["revision"], "source": .string(html)])])]
    }()

    private struct Turn {
        let text: String
        let started: Date
    }
    private static var turns: [String: Turn] = [:]
    private static var failedEarlierRequests: Set<String> = []

    static func request(_ method: String, _ path: String, body: RemoteJSON?, resumedToolReply: Bool) async throws -> RemoteJSON? {
        guard enabled, path.hasPrefix("/v1/conversations/") else { return nil }
        let parts = path.split(separator: "/")
        guard parts.count >= 4 else { return nil }
        let id = String(parts[2])
        if id == lightboxSessionID, method == "GET", path == "/v1/conversations/\(id)/images/\(imageID)" {
            return .object(["mediaType": .string("image/png"), "data": .string(png)])
        }
        if method == "POST", parts[3] == "turns" || parts[3] == "steer" {
            turns[id] = Turn(text: body?["text"].string ?? "Fixture question", started: Date())
            return .object(["operationID": .string("transcript-operation-\(id)")])
        }
        guard method == "GET", parts[3].hasPrefix("sync") else { return nil }
        if ProcessInfo.processInfo.arguments.contains("--transcript-follow"), turns[id] == nil {
            turns[id] = Turn(text: "Synthetic existing response", started: Date())
        }
        let tools = ProcessInfo.processInfo.arguments.contains("--transcript-tools")
        let markdown = ProcessInfo.processInfo.arguments.contains("--transcript-markdown")
        // Stable phases for accessibility checks, independent of poll timing.
        let replying = tools && (resumedToolReply || ProcessInfo.processInfo.arguments.contains("--transcript-tool-reply"))
        let generatingArguments = tools && id == "fixture-2" && !replying
        var messages = tools ? toolMessages(generatingArguments: generatingArguments) : markdown ? markdownMessages : scrollMessages(id)
        if id == lightboxSessionID { messages = lightboxMessages }
        let pasteBadges = ProcessInfo.processInfo.arguments.contains("--transcript-paste-badges")
        if pasteBadges { messages = [pasteMessage(id: "sent-paste", text: "Original sent paste\nSecond sent line")] }
        if replying {
            messages += [.object(["id": .string("result-inspect"), "role": .string("tool"), "callID": .string("inspect"),
                                  "outcome": .string("failed"), "text": .string("The file could not be inspected.")]),
                         .object(["id": .string("result-active"), "role": .string("tool"), "callID": .string("active"),
                                  "outcome": .string("completed"), "text": .string("Isolated final output")]),
                         .object(["id": .string("reply"), "role": .string("assistant"), "text": .string("Here is the result."),
                                  "status": .string("streaming")])]
        }
        let query = URLComponents(string: "https://fixture.invalid\(path)")?.queryItems ?? []
        let before = query.first { $0.name == "before" }?.value
        let after = query.first { $0.name == "after" }?.value
        let start: Int
        let end: Int
        let reset: Bool
        if let before, let index = messages.firstIndex(where: { $0["id"].string == before }) {
            if ProcessInfo.processInfo.arguments.contains("--transcript-paging") {
                try await Task.sleep(for: .seconds(4))
            }
            if ProcessInfo.processInfo.arguments.contains("--transcript-paging-fail-once"),
               failedEarlierRequests.insert(id).inserted {
                throw URLError(.networkConnectionLost)
            }
            start = max(0, index - 32); end = index; reset = false
        } else if let after, let index = messages.firstIndex(where: { $0["id"].string == after }) {
            start = index; end = messages.count; reset = false
        } else {
            start = tools ? 0 : max(0, messages.count - 32); end = messages.count; reset = true
        }
        let duration: TimeInterval = ProcessInfo.processInfo.arguments.contains("--transcript-follow") ? 30 : 20
        let active = tools || turns[id].map { Date().timeIntervalSince($0.started) < duration } == true
        var snapshot: [String: RemoteJSON] = [
            "id": .string(id), "metadata": .object(["title": .string("Session \(id.split(separator: "-").last ?? "")")]),
            "messages": .array(Array(messages[start..<end])),
            "operation": .object(["id": .string(turns[id] == nil ? "transcript-idle-\(id)" : "transcript-operation-\(id)"),
                                   "state": .string(active ? "running" : "completed")])
        ]
        if pasteBadges {
            snapshot["pendingInput"] = .array([pasteMessage(id: "queued-paste", text: "Original queued paste\nSecond queued line")])
        }
        if generatingArguments { snapshot["generatingToolArguments"] = .bool(true) }
        else if tools && !replying { snapshot["activeToolCallID"] = .string("active") }
        return .object(["snapshot": .object(snapshot), "offset": .number(Double(start)), "total": .number(Double(messages.count)),
                        "reset": .bool(reset), "prefix": messages.isEmpty ? .null : .string(String(repeating: "a", count: 64))])
    }
    private static func scrollMessages(_ id: String) -> [RemoteJSON] {
        let count = ProcessInfo.processInfo.arguments.contains("--transcript-paging") ? 64 : 24
        var messages: [RemoteJSON] = (1...count).map { index in
            .object(["id": .string("history-\(index)"), "role": .string(index.isMultiple(of: 2) ? "assistant" : "user"),
                     "text": .string("\(id) reading marker \(index)\nSynthetic history for paging and manual reading."), "status": .string("completed")])
        }
        if let turn = turns[id] {
            let interval = ProcessInfo.processInfo.arguments.contains("--transcript-follow") ? 0.45 : 0.3
            // The reconnect check samples the reconciled bubble, not streaming.
            // Buffered sends do not pin, so keep that reply inside the viewport.
            let limit = ProcessInfo.processInfo.arguments.contains("--offline-reconnect-fixture") ? 1 : 60
            let count = min(limit, max(1, Int(Date().timeIntervalSince(turn.started) / interval) + 1))
            let text = (1...count).map { "Response paragraph \($0). This synthetic answer grows while the reader keeps a stable viewport." }.joined(separator: "\n\n")
            messages += [.object(["id": .string("submitted-user"), "role": .string("user"), "text": .string(turn.text)]),
                         .object(["id": .string("streaming-answer"), "role": .string("assistant"), "text": .string(text), "status": .string(count < limit ? "streaming" : "completed")])]
        }
        return messages
    }
    private static func pasteMessage(id: String, text: String) -> RemoteJSON {
        .object(["id": .string(id), "role": .string("user"), "text": .string(text),
                 "pasteRanges": .array([.object(["start": .number(0), "length": .number(Double(text.utf8.count))])])])
    }
    private static var markdownMessages: [RemoteJSON] {
        let answer = """
        Before native blocks.

        ```swift
        let first = 1
        let second = 2
        print("A_long_unbroken_code_line_abcdefghijklmnopqrstuvwxyz_abcdefghijklmnopqrstuvwxyz_abcdefghijklmnopqrstuvwxyz")
        ```

        Between native blocks.

        | Name | Center | Count | Details | Rightmost |
        | :--- | :---: | ---: | --- | ---: |
        | Native table | Middle | 12345 | Full_width_\(String(repeating: "column_", count: 28)) | Last column |
        | Second row | Aligned | 67890 | Selectable text | Final value |

        After native blocks.
        """
        return [.object(["id": .string("markdown-user"), "role": .string("user"),
                         "text": .string("**Literal user text** and `inline code`"), "status": .string("completed")]),
                .object(["id": .string("markdown-answer"), "role": .string("assistant"),
                         "text": .string(answer), "status": .string("completed")])]
    }
    private static func toolMessages(generatingArguments: Bool) -> [RemoteJSON] {
        func shell(_ id: String, command: String, description: String) -> RemoteJSON {
            .object(["id": .string(id), "name": .string("shell"),
                     "arguments": .object(["command": .string(command), "description": .string(description)])])
        }
        let calls: [RemoteJSON] = [shell("first", command: "pwd\nprintf 'first'", description: "  "),
            .object(["id": .string("quiet"), "name": .string("list_files"), "arguments": .object(["path": .string(".")])]),
            .object(["id": .string("second"), "name": .string("read_file"), "arguments": .object(["path": .string("Notes.txt")])]),
            .object(["id": .string("inspect"), "name": .string("inspect_file"), "arguments": .object(["path": .string("Missing.svg")])]),
            shell("active", command: "printf 'active'", description: "Print active")]
        let messages: [RemoteJSON] = [
            .object(["id": .string("tool-question"), "role": .string("user"), "text": .string("Check the workspace")]),
            .object(["id": .string("tool-calls"), "role": .string("assistant"), "calls": .array(calls),
                     "status": .string(generatingArguments ? "streaming" : "completed"),
                     "text": .string(generatingArguments ? "I'll check the workspace." : "")])
        ]
        if generatingArguments { return messages }
        return messages + ["first", "quiet", "second"].map { id in
            .object(["id": .string("result-\(id)"), "role": .string("tool"), "callID": .string(id),
                     "outcome": .string("completed"), "text": .string("Isolated \(id) output")])
        }
    }
}
#endif
