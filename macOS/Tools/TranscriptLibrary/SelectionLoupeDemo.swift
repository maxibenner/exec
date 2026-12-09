#if SELECTION_LOUPE
import AppKit
import SwiftUI

struct SelectionLoupeDemo: View {
    @State private var transcript = TranscriptState()
    @State private var sessionID = UUID()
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
        .mediaPopup(item: { controller.presentation }, dismiss: controller.dismiss) { item, size in
            InvestigationPopup(controller: controller, item: item, windowSize: size)
        }
        .onExitCommand(perform: controller.dismiss)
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
        let overlay = SelectionLoupeOverlay(investigate: { [weak self] in
            guard let self, self.selectedRange() == range else { return }
            _ = NSApp.sendAction(action, to: self, from: item)
        })
        let side: CGFloat = 38
        let bounds = content.bounds.insetBy(dx: 4, dy: 4)
        let x = release.x - side / 2
        let y = content.isFlipped ? release.y - 7 - side : release.y + 7
        overlay.sizingOptions = []
        overlay.frame = NSRect(x: min(max(x, bounds.minX), bounds.maxX - side),
                               y: min(max(y, bounds.minY), bounds.maxY - side),
                               width: side, height: side)
        content.addSubview(overlay, positioned: .above, relativeTo: nil)
        overlay.watchEvents(in: window)
    }
}

private struct SelectionLoupeButton: View {
    let investigate: () -> Void
    @State private var appeared = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
        .opacity(appeared ? 1 : 0)
        .offset(y: appeared || reduceMotion ? 0 : 5)
        .onAppear {
            withAnimation(.easeOut(duration: 0.18)) { appeared = true }
        }
    }
}

private final class SelectionLoupeOverlay: NSHostingView<SelectionLoupeButton> {
    private var monitor: Any?

    convenience init(investigate: @escaping () -> Void) {
        self.init(rootView: SelectionLoupeButton(investigate: investigate))
        rootView = SelectionLoupeButton { [weak self] in
            self?.dismiss()
            investigate()
        }
    }

    func watchEvents(in window: NSWindow) {
        NotificationCenter.default.addObserver(self, selector: #selector(dismiss),
                                               name: NSWindow.didResignKeyNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(dismiss),
                                               name: NSWindow.didResizeNotification, object: window)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown,
                                                             .otherMouseDown, .scrollWheel, .keyDown]) { [weak self] event in
            guard let self, let window = self.window, event.window === window else { return event }
            if event.type != .leftMouseDown || !self.bounds.contains(self.convert(event.locationInWindow, from: nil)) {
                self.dismiss()
            }
            return event
        }
    }

    @objc private func dismiss() {
        removeFromSuperview()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            NotificationCenter.default.removeObserver(self)
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
        super.viewWillMove(toWindow: newWindow)
    }
}
#endif
