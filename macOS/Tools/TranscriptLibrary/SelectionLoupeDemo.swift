#if SELECTION_LOUPE
import AppKit
import SwiftUI

struct SelectionLoupeDemo: View {
    @State private var transcript = TranscriptState()
    @State private var sessionID = UUID()
    @State private var loupe = SelectionLoupePresentation()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var messages = [
        Message(id: UUID(), role: .user, text: "I’m planning a quiet weekend in Kyoto. Can you suggest somewhere to start?"),
        Message(id: UUID(), role: .assistant, text: """
        Start at the Philosopher’s Path early in the morning. The canal-side walk runs through a residential neighborhood, and the small bridges make it easy to pause or take a detour.

        From there, head toward Nanzen-ji. The brick aqueduct behind the temple is a surprising contrast to the wooden gates. Leave a little time to explore the side streets on your way back.
        """),
        Message(id: UUID(), role: .user, text: "What if it rains? I’d still like to spend some time outdoors without rushing."),
        Message(id: UUID(), role: .assistant, text: """
        Keep the canal walk if it’s only drizzling, then stop for tea. If the rain gets heavier, swap the longer walk for a covered market and save the temple grounds for a break in the weather.
        """)
    ]

    var body: some View {
        let controller = transcript.investigations
        VStack(spacing: 0) {
            Text("Select text, then click the magnifying glass above where you released.")
                .foregroundStyle(.secondary)
                .font(.subheadline)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            Divider()
            TranscriptView(messages: messages, state: transcript)
        }
        .frame(minWidth: 480, minHeight: 420)
        .overlay(alignment: .topLeading) {
            GeometryReader { _ in
                if let selection = loupe.selection {
                    SelectionLoupeButton {
                        var transaction = Transaction(animation: nil)
                        transaction.disablesAnimations = true
                        withTransaction(transaction) { loupe.dismiss() }
                        selection.investigate()
                    }
                    .frame(width: SelectionLoupe.side, height: SelectionLoupe.side)
                    .background {
                        TranscriptCursorOverlay(state: transcript, regions: [SelectionLoupe.buttonBounds], modalPane: nil)
                    }
                    .onHover { if $0 { NSCursor.arrow.set() } }
                    .position(selection.center)
                    .id(selection.id)
                    .transition(.asymmetric(insertion: reduceMotion ? .opacity : .opacity.combined(with: .offset(y: SelectionLoupe.entranceTravel)),
                                            removal: .identity))
                }
            }
            // AppKit's release point is relative to the full window content,
            // including the title bar on a full-size content window.
            .ignoresSafeArea()
        }
        .animation(.easeOut(duration: 0.18), value: loupe.selection?.id)
        .onReceive(NotificationCenter.default.publisher(for: SelectionLoupe.didSelect)) { notification in
            guard let selection = notification.object as? SelectionLoupe,
                  selection.controller === controller else { return }
            loupe.present(selection)
        }
        .onDisappear(perform: loupe.dismiss)
        .mediaPopup(item: { controller.presentation }, dismiss: controller.dismiss) { item, size in
            InvestigationPopup(controller: controller, item: item, windowSize: size)
        }
        .onExitCommand(perform: controller.dismiss)
        .task { await LoupeProbe.run(controller, transcript: transcript) }
        .onAppear {
            controller.bind(sessionID: sessionID) { quote, _ in
                "This is a local demo response. The Investigate popup received the selected text: \(quote)"
            }
        }
    }
}

/// The demo build substitutes this subclass without changing the shipping transcript.
final class SelectionLoupeTextView: LinkedText.TextView {
    override func mouseDown(with event: NSEvent) {
        // TextKit tracks the drag synchronously, including the mouse-up event.
        super.mouseDown(with: event)
        let range = selectedRange()
        guard range.length > 0, let window, window.firstResponder === self,
              let content = window.contentView,
              let item = investigationMenuItem(at: range.location), let action = item.action else { return }
        let releaseInWindow: NSPoint
        if let mouseUp = NSApp.currentEvent, mouseUp.type == .leftMouseUp, mouseUp.window === window {
            releaseInWindow = mouseUp.locationInWindow
        } else {
            releaseInWindow = window.mouseLocationOutsideOfEventStream
        }
        let release = content.convert(releaseInWindow, from: nil)
        guard content.bounds.contains(release) else { return }
        guard let controller = investigationScope?.controller else { return }
        let point = SelectionLoupe.pointInOverlay(release, content: content)
        let highlights = selectionHighlightRects().map { local in
            let rect = convert(local, to: content)
            let top = content.isFlipped ? rect.minY : rect.maxY
            let origin = SelectionLoupe.pointInOverlay(CGPoint(x: rect.minX, y: top), content: content)
            return CGRect(origin: origin, size: rect.size)
        }
        let selection = SelectionLoupe(controller: controller, window: window, release: point,
                                      highlights: highlights, size: content.bounds.size) { [weak self] in
            guard let self, self.selectedRange() == range else { return }
            _ = NSApp.sendAction(action, to: self, from: item)
        }
        NotificationCenter.default.post(name: SelectionLoupe.didSelect, object: selection)
    }

    func selectionHighlightRects() -> [CGRect] {
        guard let layout = layoutManager, let container = textContainer else { return [] }
        let glyphs = layout.glyphRange(forCharacterRange: selectedRange(), actualCharacterRange: nil)
        let origin = textContainerOrigin
        var rects: [CGRect] = []
        layout.enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: glyphs, in: container) { rect, _ in
            rects.append(rect.offsetBy(dx: origin.x, dy: origin.y))
        }
        return rects
    }

}

@MainActor private struct SelectionLoupe: Identifiable {
    static let didSelect = Notification.Name("SelectionLoupeTest.didSelect")
    static let side: CGFloat = 38
    static let faceRadius: CGFloat = 14
    static let highlightGap: CGFloat = 2
    static let entranceTravel: CGFloat = 2
    static let buttonBounds = CGRect(x: 0, y: 0, width: side, height: side)
    let id = UUID()
    let controller: InvestigationController
    weak var window: NSWindow?
    let release: CGPoint
    let highlights: [CGRect]
    let size: CGSize
    let investigate: () -> Void

    var center: CGPoint {
        let inset = Self.side / 2 + 4
        let x = min(max(release.x, inset), size.width - inset)
        let line = highlights.min { distanceToRelease($0) < distanceToRelease($1) }
        // Place the glass face, not its larger cursor region, just above the highlight.
        let radius = Self.faceRadius
        let clearance = radius + Self.highlightGap
        var y = (line?.minY ?? release.y) - clearance
        for rect in highlights.sorted(by: { $0.minY > $1.minY }) {
            let path = CGRect(x: x - radius, y: y - radius,
                              width: 2 * radius, height: 2 * radius + Self.entranceTravel)
            if rect.intersects(path) { y = rect.minY - clearance }
        }
        return CGPoint(x: x, y: min(max(y, inset), size.height - inset))
    }

    private func distanceToRelease(_ rect: CGRect) -> CGFloat {
        max(rect.minY - release.y, release.y - rect.maxY, 0)
    }

    static func pointInOverlay(_ point: CGPoint, content: NSView) -> CGPoint {
        CGPoint(x: point.x - content.bounds.minX,
                y: content.isFlipped ? point.y - content.bounds.minY : content.bounds.maxY - point.y)
    }

    func contains(_ locationInWindow: CGPoint) -> Bool {
        guard let content = window?.contentView else { return false }
        let point = Self.pointInOverlay(content.convert(locationInWindow, from: nil), content: content)
        return Self.buttonBounds.offsetBy(dx: center.x - Self.side / 2, dy: center.y - Self.side / 2).contains(point)
    }
}

private struct SelectionLoupeButton: View {
    let investigate: () -> Void

    var body: some View {
        let button = Button {
            investigate()
        } label: {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .semibold))
                .frame(width: 19, height: 19)
        }
        Group {
            if #available(macOS 26.0, *) {
                button.buttonStyle(.glass)
            } else {
                button.buttonStyle(.bordered)
            }
        }
        .buttonBorderShape(.circle)
        .accessibilityLabel("Investigate selected text")
    }
}

@MainActor @Observable private final class SelectionLoupePresentation: NSObject {
    private(set) var selection: SelectionLoupe?
    @ObservationIgnored private var monitor: Any?

    func present(_ selection: SelectionLoupe) {
        dismiss()
        self.selection = selection
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown,
                                                             .otherMouseDown, .scrollWheel, .keyDown]) { [weak self] event in
            guard let self, let selection = self.selection, let window = selection.window,
                  event.window === window else { return event }
            if event.type != .leftMouseDown || !selection.contains(event.locationInWindow) {
                self.dismiss()
            }
            return event
        }
        if let window = selection.window {
            NotificationCenter.default.addObserver(self, selector: #selector(dismissOnResize(_:)),
                                                   name: NSWindow.didResizeNotification, object: window)
        }
    }

    @objc private func dismissOnResize(_ notification: Notification) { dismiss() }

    func dismiss() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        NotificationCenter.default.removeObserver(self)
        selection = nil
    }
}
#endif
