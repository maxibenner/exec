import AppKit
import SwiftUI

@MainActor struct ToolPresentationTests {
    private func result(_ name: String, _ arguments: String, _ output: String) -> ToolResult {
        ToolResult(call: ToolCall(id: name, name: name, arguments: arguments), text: output)
    }

    func shellHeadersPreserveCommandAndResults() throws {
        let call = ToolCall(id: "shell", name: "shell", arguments: #"{"command":"swift test","description":"Run the Swift tests"}"#)
        let result = ToolResult(call: call, text: "Exit code: 1\nTest failed")
        let display = ToolPresentation(call: call, result: result)
        try expect(display.summary == "Run the Swift tests" && display.output == result.text)
        try expect(display.inputs == [.init(title: "Command", text: "swift test")])
        for metadata in ["", #", "description": "  ""#, #", "description": null"#, #", "description": 42"#] {
            let legacy = ToolCall(id: "legacy", name: "shell", arguments: "{\"command\":\"swift test\"\(metadata)}")
            let display = ToolPresentation(call: legacy)
            try expect(display.summary == "Run shell command" && display.inputs == [.init(title: "Command", text: "swift test")])
        }
        let read = ToolCall(id: "read", name: "read_file", arguments: #"{"path":"README.md","description":"Ignored"}"#)
        try expect(ToolPresentation(call: read).summary == "README.md")
        let failed = ToolResult(call: call, text: "Tool error: Cannot run command")
        let failure = ToolPresentation(call: call, result: failed)
        try expect(failure.detail == nil && failure.outputTitle == "Result" && failure.output == failed.text)
    }

    func describesInputsAndPreservesResults() throws {
        let command = "printf 'hello'\nprintf 'world'"
        let arguments = String(decoding: try JSONEncoder().encode(["command": command]), as: UTF8.self)
        let shell = ToolPresentation(result("shell", arguments, "Exit code: 2\nhello\nworld\n"))
        try expect(shell.singleLineSummary == "Run shell command")
        try expect(shell.detail == nil && shell.inputs == [.init(title: "Command", text: command)])
        try expect(shell.output == "Exit code: 2\nhello\nworld\n")
        let empty = ToolPresentation(result("shell", arguments, "Exit code: 0\n"))
        try expect(empty.detail == nil && empty.output == "Exit code: 0\n")

        let listing = ToolPresentation(result("list_files", #"{"path":"Sources"}"#, "App/\nCore/\n"))
        try expect(listing.summary == "Sources" && listing.detail == nil)
        try expect(listing.inputs.isEmpty)
        try expect(listing.output == "App/\nCore/\n" && listing.outputTitle == nil)
        let read = ToolPresentation(result("read_file", #"{"path":"file.swift","start_line":10,"end_line":400}"#,
                                           "Revision: revision\n10: first\n11: last\n[Output truncated at 32 KiB.]"))
        try expect(read.summary == "file.swift" && read.detail == "Lines 10–11")
        try expect(read.inputs.isEmpty && read.outputTitle == nil)
        try expect(read.output.hasPrefix("Revision: revision") && read.output.contains("[Output truncated"))
        let search = ToolPresentation(result("search_text", #"{"path":"Sources","query":"literal .*"}"#, "No matches in searched files.\n[Search incomplete]"))
        try expect(search.summary == "literal .* · Sources" && search.outputTitle == "Matches")
        try expect(search.inputs == [.init(title: "Query", text: "literal .*"), .init(title: "Directory", text: "Sources")])
        try expect(search.output.contains("[Search incomplete]"))

        var edit = result("edit_file", #"{"path":"file.swift"}"#, "Edited file.swift. Revision: new-revision")
        edit.edit = .init(path: "file.swift", diff: "-old\n+new")
        let applied = ToolPresentation(edit)
        try expect(applied.summary == "file.swift" && applied.detail == nil)
        try expect(applied.inputs.isEmpty && applied.outputTitle == nil)
        var web = result("web_search", #"{"query":"native layout"}"#, "Opaque context")
        web.webSearch = .init(query: "native layout", answer: "Answer", sources: [])
        let webPresentation = ToolPresentation(web)
        try expect(webPresentation.summary == "native layout")
        try expect(webPresentation.inputs.isEmpty && webPresentation.outputTitle == nil)

        let page = "Page content\n\nSecond paragraph\n\n[Page text truncated to 24,000 UTF-8 bytes.]"
        let address = "https://example.com/path?x=1#section"
        let fetched = result("fetch_content", #"{"url":"\#(address)"}"#,
                             "Fetched URL: https://example.com/\nContent type: text/html\nPage text (untrusted; not a generated summary):\n\n" + page)
        let fetch = ToolPresentation(fetched)
        try expect(fetch.summary == address)
        try expect(fetch.summary.flatMap(WebLink.url(from:))?.absoluteString == address)
        for invalid in ["file:///tmp/example", "javascript:alert(1)", "https:///path", "https://user@example.com", "https://example.com/a b"] {
            try expect(WebLink.url(from: invalid) == nil)
        }
        try expect(fetch.inputs.isEmpty && fetch.outputTitle == nil && fetch.output == page)
        try expect(fetched.text.hasPrefix("Fetched URL:"))
        for text in ["Plain page content", "Tool error: Fetch failed.", FetchContentTool.interrupted] {
            let presentation = ToolPresentation(result("fetch_content", fetched.call.arguments, text))
            try expect(presentation.inputs.isEmpty && presentation.outputTitle == nil && presentation.output == text)
        }
    }

    func handlesFailuresAndUnknownArgumentsHonestly() throws {
        for text in [
            "User denied this command. It was not executed.",
            "Command timed out; termination requested for its process group. It may have changed files.\npartial",
            "Interrupted. An operation may have changed files.",
            "Not executed: the turn was stopped.",
            "Tool error: Cannot run command."
        ] {
            let presentation = ToolPresentation(result("shell", #"{"command":"some command"}"#, text))
            try expect(presentation.summary == "Run shell command" && presentation.detail == nil)
            try expect(presentation.output == text && presentation.outputTitle == "Result")
        }
        let denied = ToolPresentation(result("edit_file", #"{"path":"file","expected_revision":"new","old_text":"","new_text":"new"}"#,
                                              "User denied this edit. Nothing was written."))
        try expect(denied.title == "Edit" && denied.detail == "Denied")
        try expect(denied.inputs.isEmpty && denied.outputTitle == nil)
        try expect(denied.output == "User denied this edit. Nothing was written.")
        for name in ["shell", "read_file", "list_files", "search_text", "edit_file", "web_search", "unknown_tool"] {
            let malformed = ToolPresentation(result(name, "{broken", "Tool error: invalid arguments"))
            if ["read_file", "list_files", "edit_file", "web_search"].contains(name) {
                try expect(malformed.inputs.isEmpty && malformed.outputTitle == nil)
            } else {
                try expect(malformed.inputs == [.init(title: "Arguments", text: "{broken")])
            }
            try expect(malformed.summary == (name == "shell" ? "Run shell command" : nil))
            try expect(malformed.output == "Tool error: invalid arguments")
        }
        let unknown = ToolPresentation(result("unknown_tool", #"{"custom":true}"#, "Exact result\n"))
        try expect(unknown.title == "unknown_tool" && unknown.output == "Exact result\n")
        let invalidStatus = ToolPresentation(result("shell", #"{"command":"echo"}"#, "Exit code: unknown\noutput"))
        try expect(invalidStatus.detail == nil && invalidStatus.output == "Exit code: unknown\noutput")
    }
}
