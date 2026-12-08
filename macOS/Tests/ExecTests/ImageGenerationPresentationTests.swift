import AppKit
import SwiftUI

@MainActor struct ImageGenerationPresentationTests {
    func showsOnlyPromptInputsWithoutChangingTheHeader() throws {
        let references = ["", ",\"input_image_ids\":null", ",\"input_image_ids\":[]",
                          ",\"input_image_ids\":[\"\(UUID())\"]"]
        for reference in references {
            for transparent in [false, true] {
                let arguments = "{\"prompt\":\"Draw a tree\",\"transparent_background\":\(transparent)\(reference)}"
                for outcome in [nil, "running", "completed", "failed"] as [String?] {
                    let result = outcome.map { ToolDisplayResult(text: "Result", outcome: $0) }
                    let presentation = ToolPresentation(name: "generate_image", arguments: arguments, result: result)
                    try expect(presentation.summary == "Draw a tree")
                    try expect(presentation.inputs == [.init(title: "Prompt", text: "Draw a tree")])
                    try expect(presentation.detail == (outcome == "failed" ? "Error" : nil))
                }
            }
        }
    }

    func onlyCompletedGeneratedImagesBecomeTranscriptRows() async throws {
        _ = NSApplication.shared
        NSApp.finishLaunching()
        let call = ToolCall(id: "image", name: "generate_image", arguments: #"{"prompt":"Draw a tree"}"#)
        var result = ToolResult(call: call, text: "Metadata", generatedImage: fixtureImage("generated.png", size: 2))
        for outcome in [nil, "running", "failed", "completed"] as [String?] {
            result.outcome = outcome
            let message = Message(role: .tool, text: result.text, toolResult: result)
            try expect(message.isVisibleInTranscript == (outcome == "completed"))
            if let output = message.transcriptToolOutput {
                let host = NSHostingView(rootView: ToolMessageView(output: output, state: TranscriptState(), message: message))
                host.layoutSubtreeIfNeeded()
                try expect(host.fittingSize.height > 0)
            }
        }
    }

    func screenshotPreviewsStayInExpandedToolCards() throws {
        _ = NSApplication.shared
        NSApp.finishLaunching()
        let list = ToolCall(id: "list", name: "take_screenshot", arguments: #"{"target":"list_windows"}"#)
        let capture = ToolCall(id: "capture", name: "take_screenshot", arguments: #"{"target":"desktop","window_id":0}"#)
        let plan = Message(role: .assistant, text: "", toolCalls: [list, capture])
        let listing = Message(role: .tool, text: "", toolResult: .init(call: list, text: "Visible windows", outcome: "completed"))
        let pending = Message(role: .tool, text: "", status: .streaming, pendingTool: .init(call: capture))
        try expect(TranscriptProjection([plan, listing, pending]).isEmpty)

        let result = ToolResult(call: capture, text: "Capture metadata",
                                screenshot: fixtureImage("screenshot.png", size: 96), outcome: "completed")
        let screenshot = Message(role: .tool, text: result.text, toolResult: result)
        let history = [plan, listing, screenshot]
        let closed = TranscriptProjection(history)
        guard closed.count == 1, case .run(let runID, 1, false) = closed[0] else {
            throw CheckFailure(description: "Only the capture should count, without a standalone image row")
        }
        let opened = TranscriptProjection(history, expandedRuns: [runID])
        guard opened.count == 2, case .card(let cardID, capture, screenshot, true, true) = opened[1] else {
            throw CheckFailure(description: "The capture should be inspectable as a tool card")
        }
        let state = TranscriptState()
        func cardHeight(expanded: Bool) -> CGFloat {
            state.expanded[cardID] = expanded
            let view = ToolHistoryCard(call: capture, message: screenshot, state: state, cardID: cardID,
                                       roundsTop: true, roundsBottom: true)
            let host = NSHostingView(rootView: view.frame(width: 350))
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.height
        }
        let collapsedHeight = cardHeight(expanded: false), expandedHeight = cardHeight(expanded: true)
        guard collapsedHeight > 0, expandedHeight - collapsedHeight >= 80 else {
            throw CheckFailure(description: "Expected the capture preview only in the expanded card (heights: \(collapsedHeight), \(expandedHeight))")
        }
        try expect(TranscriptImageGallery.build(from: opened, state: state, images: nil, rowID: cardID, origin: .tool) == nil)
    }

    private func fixtureImage(_ name: String, size: Int) -> ImageAttachment {
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        return ImageAttachment(name: name, mediaType: "image/png", data: bitmap.representation(using: .png, properties: [:])!)
    }
}
