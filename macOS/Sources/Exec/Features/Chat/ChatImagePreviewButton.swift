import AppKit
import SwiftUI

extension ChatImagePreview {
    init(attachment: ImageAttachment, image: NSImage, label: String) {
        self.init(image: image, label: label, data: attachment.data, filename: attachment.name, attachmentID: attachment.id)
    }
}

extension NSCursor {
    static var chatImageZoomIn: NSCursor {
        if #available(macOS 15, *) { return .zoomIn }
        return .pointingHand
    }
}

struct ChatImagePreviewButton<Label: View>: View {
    let preview: ChatImagePreview?
    var origin: ChatImageOrigin = .standalone
    var removeButtonSize: CGFloat = 0
    @ViewBuilder var label: Label
    @State private var anchor = Anchor()
    private final class Anchor { weak var view: NSView? }
    @Environment(\.showChatImage) private var showChatImage
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        if let preview, let showChatImage {
            Button {
                var image = preview
                if let view = anchor.view, let window = view.window {
                    image.thumbnailBounds = window.convertToScreen(view.convert(view.bounds, to: nil))
                }
                showChatImage(image, origin)
            } label: { label.contentShape(Rectangle()) }
                .buttonStyle(ImagePreviewButtonStyle())
                .background {
                    if isEnabled { ImagePreviewCursor(removeButtonSize: removeButtonSize) { anchor.view = $0 } }
                }
        } else {
            label
        }
    }
}

/// Keep the thumbnail unchanged on mouse-down; the loupe already indicates it can be opened.
private struct ImagePreviewButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}

/// Cursor only: the native view must not intercept clicks or wheel events
/// from the SwiftUI button, its remove control or either enclosing scroll view.
private struct ImagePreviewCursor: NSViewRepresentable {
    let removeButtonSize: CGFloat

    let attach: (NSView) -> Void
    func makeNSView(context: Context) -> CursorView { CursorView() }
    func updateNSView(_ view: CursorView, context: Context) {
        attach(view)
        view.removeButtonSize = removeButtonSize
    }

    final class CursorView: NSView, CursorExclusionUpdating {
        var removeButtonSize: CGFloat = 0 {
            didSet {
                guard removeButtonSize != oldValue else { return }
                updateTrackingAreas()
                window?.invalidateCursorRects(for: self)
            }
        }
        private var lastExclusions: [CGRect] = []
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        private var previewCursorRects: [CGRect] {
            let remove = CGRect(x: bounds.maxX - removeButtonSize, y: bounds.minY,
                                width: removeButtonSize, height: removeButtonSize)
            return CursorRegions.uncovered(in: visibleRect, excluding: [remove])
                .filter { !$0.isEmpty }.flatMap { uncoveredCursorRects(in: $0) }
        }

        override func resetCursorRects() {
            super.resetCursorRects()
            for rect in previewCursorRects { addCursorRect(rect, cursor: .chatImageZoomIn) }
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            for area in trackingAreas { removeTrackingArea(area) }
            for rect in previewCursorRects {
                addTrackingArea(NSTrackingArea(rect: rect, options: [.activeInKeyWindow, .cursorUpdate, .mouseMoved],
                                              owner: self, userInfo: nil))
            }
        }

        override func cursorUpdate(with event: NSEvent) { updateCursor(for: event) }
        override func mouseMoved(with event: NSEvent) { updateCursor(for: event) }

        private func updateCursor(for event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            if previewCursorRects.contains(where: { $0.contains(point) }) { NSCursor.chatImageZoomIn.set() }
        }

        func refreshCursorExclusions() {
            let exclusions = cursorExclusions(in: visibleRect)
            guard exclusions != lastExclusions else { return }
            lastExclusions = exclusions
            updateTrackingAreas()
            window?.invalidateCursorRects(for: self)
        }
    }
}
