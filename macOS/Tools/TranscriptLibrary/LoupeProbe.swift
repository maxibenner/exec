#if SELECTION_LOUPE
import AppKit

/// Run the demo executable with --smoke-test. Events stay in this app's queue.
@MainActor enum LoupeProbe {
    static func run(_ controller: InvestigationController, transcript: TranscriptState) async {
        guard CommandLine.arguments.contains("--smoke-test") else { return }
        try? await Task.sleep(for: .milliseconds(700))
        guard let window = NSApp.windows.first(where: { $0.title == "Selection Loupe Test" }),
              let content = window.contentView else { fail("Demo window did not mount") }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        try? await Task.sleep(for: .milliseconds(350))

        let texts = textViews(in: content)
        for (prefix, reverse) in [("Start at the Philosopher", false), ("I’m planning a quiet weekend", true)] {
            guard let row = texts.first(where: { $0.string.hasPrefix(prefix) }) else { fail("Missing row: \(prefix)") }
            let a = row.convert(NSPoint(x: 18, y: 8), to: nil)
            let b = row.convert(NSPoint(x: 170, y: 8), to: nil)
            let (start, end) = reverse ? (b, a) : (a, b)
            post(.leftMouseDown, at: start, in: window)
            post(.leftMouseDragged, at: end, in: window)
            post(.leftMouseUp, at: end, in: window)
            try? await Task.sleep(for: .milliseconds(350))
            guard let quote = row.investigationQuote(in: row.selectedRange()) else { fail("Drag did not select text in \(prefix); key: \(window.isKeyWindow), active: \(NSApp.isActive), start: \(start), responder: \(String(describing: window.firstResponder)), hit: \(String(describing: content.hitTest(content.superview?.convert(start, from: nil) ?? start)))") }

            guard let region = transcript.scrollView?.cursorExclusionsInWindow.first else {
                fail("Loupe did not exclude the transcript cursor")
            }
            let highlights = row.selectionHighlightRects().map { row.convert($0, to: nil) }
            let face = region.insetBy(dx: 5, dy: 5)
            guard let highlightTop = highlights.map(\.maxY).max(), abs(face.midX - end.x) < 1,
                  (1...3).contains(face.minY - highlightTop) else {
                fail("Loupe face is not just above the highlight")
            }
            let button = NSPoint(x: region.midX, y: region.midY)
            post(.leftMouseDown, at: button, in: window)
            post(.leftMouseUp, at: button, in: window)
            try? await Task.sleep(for: .milliseconds(350))
            guard controller.presentation?.anchor.quote == quote else { fail("Loupe did not open Investigate for the selection") }
            controller.dismiss()
            try? await Task.sleep(for: .milliseconds(350))
        }
        print("PASS: loupe clears both highlights, excludes transcript cursors, and opens Investigate")
        exit(EXIT_SUCCESS)
    }

    private static func textViews(in view: NSView) -> [SelectionLoupeTextView] {
        if let text = view as? SelectionLoupeTextView { return [text] }
        return view.subviews.flatMap { textViews(in: $0) }
    }

    private static func post(_ type: NSEvent.EventType, at location: NSPoint, in window: NSWindow) {
        guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else {
            fail("Could not create mouse event")
        }
        NSApp.postEvent(event, atStart: false)
    }

    private static func fail(_ message: String) -> Never {
        print("FAIL: \(message)")
        exit(EXIT_FAILURE)
    }
}
#endif
