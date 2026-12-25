import AppKit
import Quartz
import SwiftUI

/// Foreground event lane. No session data, screenshots or external requests.
@MainActor struct MediaPopupPaneTests {
    private struct Editor: NSViewRepresentable {
        let editor: NSTextView
        func makeNSView(context: Context) -> NSTextView { editor }
        func updateNSView(_ view: NSTextView, context: Context) {
            // Match ComposerTextInput: a disabled detail must not offer its editor
            // to SwiftUI when the split view reconciles native focus on reopen.
            view.isEditable = context.environment.isEnabled
            view.isSelectable = context.environment.isEnabled
        }
    }

    static func fixtureImage() throws -> (NSImage, Data) {
        let image = NSImage(size: .init(width: 64, height: 32), flipped: false) { rect in
            NSColor.systemBlue.setFill(); rect.fill(); return true
        }
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else {
            throw CheckFailure(description: "Could not make a fixture image")
        }
        return (image, png)
    }

    func quickLookGallery() async throws {
        let state = TranscriptState(), editor = NSTextView()
        let host = NSHostingController(rootView: VStack(spacing: 0) {
            TranscriptView(messages: [], state: state)
            Editor(editor: editor).frame(height: 60)
        }.frame(minWidth: 450, minHeight: 450).transcriptMediaOverlay(state: state))
        let window = NSWindow(contentViewController: host)
        window.center(); window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        defer { window.orderOut(nil); window.contentView = nil }
        try await wait("window ready") { state.scrollView?.window === window && window.isKeyWindow }
        try expect(window.makeFirstResponder(editor))

        let (image, png) = try Self.fixtureImage()
        let images = ["First.png", "Second.png", "Third.png"].map { ImageAttachment(name: $0, mediaType: "image/png", data: png) }
        var selected = ChatImagePreview(attachment: images[1], image: image, label: "Middle")
        selected.thumbnailBounds = window.convertToScreen(CGRect(x: 40, y: 100, width: 80, height: 80))
        state.showImage(selected, origin: .attachments(images, index: 1))
        try await wait("native Quick Look gallery") {
            QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared()?.isVisible == true
        }
        guard let panel = QLPreviewPanel.shared() else { throw CheckFailure(description: "Missing Quick Look panel") }
        try await wait("selected image") { panel.currentPreviewItemIndex == 1 }
        func arrow(_ code: UInt16, _ character: String) throws {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function],
                                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                                               context: nil, characters: character, charactersIgnoringModifiers: character,
                                               isARepeat: false, keyCode: code) else { throw CheckFailure(description: "Missing arrow") }
            NSApp.sendEvent(event)
        }
        try arrow(123, "\u{f702}")
        try await wait("previous image") { panel.currentPreviewItem?.previewItemURL?.lastPathComponent == "First.png" }
        try arrow(124, "\u{f703}")
        try await wait("middle image") { panel.currentPreviewItemIndex == 1 }
        try arrow(124, "\u{f703}")
        try await wait("next image") { panel.currentPreviewItem?.previewItemURL?.lastPathComponent == "Third.png" }
        panel.close()
        try await wait("restore focus") { state.preview == nil && window.firstResponder === editor }
    }

    private func wait(_ description: String, until condition: () -> Bool) async throws {
        for _ in 0..<150 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw CheckFailure(description: "Timed out: \(description)")
    }

}
