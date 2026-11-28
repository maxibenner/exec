import AppKit
import SwiftUI

@MainActor
struct ComposerCursorTests {
    func excludesControlsWithoutLeavingGaps() throws {
        let bounds = CGRect(x: 0, y: 0, width: 820, height: 100)
        let button = CGRect(x: 776, y: 56, width: 32, height: 32)
        let attachments = CGRect(x: 12, y: 12, width: 796, height: 24)
        let view = ComposerCursor.CursorView(frame: bounds)
        view.updateTrackingAreas()
        try expect(view.trackingAreas.count == 1 && view.trackingAreas[0].rect == bounds)
        try expect(view.hitTest(NSPoint(x: 4, y: 4)) == nil)
        view.exclusions = [button, attachments]
        view.updateTrackingAreas()
        let regions = ComposerCursor.regions(in: bounds, excluding: [button, attachments])
        try expect(view.trackingAreas.count == regions.count)
        try expect(regions.allSatisfy { region in view.trackingAreas.contains { $0.rect == region } })
        for region in regions {
            try expect(bounds.contains(region))
            try expect(region.intersection(button).isEmpty)
            try expect(region.intersection(attachments).isEmpty)
        }
        let area = regions.reduce(CGFloat.zero) { $0 + $1.width * $1.height }
        try expect(area == bounds.width * bounds.height - button.width * button.height - attachments.width * attachments.height)
    }

    private final class CursorWindow: NSWindow {
        var invalidatedText = false
        override func invalidateCursorRects(for view: NSView) {
            if view is LinkedText.TextView { invalidatedText = true }
            super.invalidateCursorRects(for: view)
        }
    }

    func overlappingTranscriptPointersAreRestoredWithoutMovingTheMouse() throws {
        _ = NSApplication.shared
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 240)
        let window = CursorWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        let container = CursorExclusionContainer(frame: bounds)
        window.contentView = container
        defer { window.contentView = nil }
        let host = TranscriptCursorHost(rootView: Color.clear)
        host.frame = bounds
        container.addSubview(host)
        let text = LinkedText.TextView(frame: bounds)
        text.isVerticallyResizable = false
        text.isSelectable = true
        container.addSubview(text)
        container.layoutSubtreeIfNeeded()

        let owner = NSObject()
        let original = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseMoved, .activeInKeyWindow],
                                      owner: owner, userInfo: nil)
        func areas() -> [NSTrackingArea] { host.trackingAreas.filter { ($0.owner as AnyObject?) === owner } }
        host.addTrackingArea(original)
        try expect(areas().count == 1 && areas().first === original)

        let occlusion = CGRect(x: 90, y: 60, width: 170, height: 90)
        let textBounds = text.visibleRect
        container.excludedCursorRectsInWindow = [host.convert(occlusion, to: nil)]
        window.invalidatedText = false
        text.refreshCursorExclusions()
        host.refreshCursorExclusions()
        try expect(window.invalidatedText && text.isSelectable && text.visibleRect == textBounds)
        let remaining = areas()
        try expect(remaining.count == 4 && remaining.allSatisfy { !$0.options.contains(.inVisibleRect) &&
                                                                 $0.rect.intersection(occlusion).isEmpty })
        try expect(remaining.contains { $0.rect.contains(CGPoint(x: 20, y: 20)) })
        let textOcclusion = text.convert(host.convert(occlusion, to: nil), from: nil)
        try expect(text.uncoveredCursorRects(in: textBounds).allSatisfy { $0.intersection(textOcclusion).isEmpty })

        container.excludedCursorRectsInWindow = []
        window.invalidatedText = false
        text.refreshCursorExclusions()
        host.refreshCursorExclusions()
        try expect(window.invalidatedText && text.uncoveredCursorRects(in: textBounds) == [textBounds])
        try expect(areas().count == 1 && areas().first === original)
        host.removeTrackingArea(original)
        try expect(areas().isEmpty)
    }
}
