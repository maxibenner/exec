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

        guard let row = textViews(in: content).first(where: { $0.string.hasPrefix("Start at the Philosopher") }),
              let layout = row.layoutManager, let container = row.textContainer else { fail("Missing wrapped reply") }
        let origin = row.textContainerOrigin
        func glyph(at index: Int) -> CGRect {
            let range = NSRange(location: layout.glyphIndexForCharacter(at: index), length: 1)
            return layout.boundingRect(forGlyphRange: range, in: container).offsetBy(dx: origin.x, dy: origin.y)
        }
        // Start on the second character to avoid clamping at the pane edge.
        let first = glyph(at: 1)
        let last = glyph(at: (row.string as NSString).length - 1)
        guard first.midY != last.midY, last.maxX + 40 < row.bounds.maxX else { fail("Reply needs wrapped text and a short final line") }
        let a = row.convert(NSPoint(x: first.minX + 0.1, y: first.midY), to: nil)
        let b = row.convert(NSPoint(x: last.maxX + 40, y: last.midY), to: nil)
        for reverse in [false, true] {
            let (start, end) = reverse ? (b, a) : (a, b)
            post(.leftMouseDown, at: start, in: window)
            post(.leftMouseDragged, at: end, in: window)
            post(.leftMouseUp, at: end, in: window)
            try? await Task.sleep(for: .milliseconds(350))
            guard let quote = row.investigationQuote(in: row.selectedRange()) else { fail("Drag did not select text (reverse: \(reverse)); key: \(window.isKeyWindow), active: \(NSApp.isActive), start: \(start), responder: \(String(describing: window.firstResponder)), hit: \(String(describing: content.hitTest(content.superview?.convert(start, from: nil) ?? start)))") }

            guard let region = transcript.scrollView?.cursorExclusionsInWindow.first else {
                fail("Loupe did not exclude the transcript cursor")
            }
            let index = reverse ? 1 : (row.string as NSString).length - 1
            let line = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: index), effectiveRange: nil)
            let expected = row.convert(NSPoint(x: reverse ? first.minX : last.maxX, y: line.minY + origin.y), to: nil)
            let face = region.insetBy(dx: 5, dy: 5)
            guard abs(face.midX - expected.x) < 1, (1...3).contains(face.minY - expected.y) else {
                fail("Loupe missed the active line or text edge (reverse: \(reverse), expected: \(expected), face: \(face))")
            }
            let button = NSPoint(x: region.midX, y: region.midY)
            post(.leftMouseDown, at: button, in: window)
            post(.leftMouseUp, at: button, in: window)
            try? await Task.sleep(for: .milliseconds(350))
            guard controller.presentation?.anchor.quote == quote else { fail("Loupe did not open Investigate for the selection") }
            controller.dismiss()
            try? await Task.sleep(for: .milliseconds(350))
        }
        print("PASS: forward and backward wrapped drags follow the active text edge and open Investigate")
        exit(EXIT_SUCCESS)
    }

    private static func textViews(in view: NSView) -> [LinkedText.TextView] {
        if let text = view as? LinkedText.TextView { return [text] }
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
