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

    func onlyCompletedImagesBecomeTranscriptRows() async throws {
        _ = NSApplication.shared
        NSApp.finishLaunching()
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let image = ImageAttachment(name: "generated.png", mediaType: "image/png", data: bitmap.representation(using: .png, properties: [:])!)
        for name in ["generate_image", "take_screenshot"] {
            let call = ToolCall(id: "image", name: name, arguments: #"{"prompt":"Draw a tree"}"#)
            var result = ToolResult(call: call, text: "Metadata")
            if name == "generate_image" { result.generatedImage = image } else { result.screenshot = image }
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
    }
}
