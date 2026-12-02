import AppKit
import SwiftUI

@MainActor
struct ComposerTextInputTests {
    @Observable final class Model {
        var draft = ComposerDraft()
        var focused = false
        var placeholder = "Message"
    }

    private struct Host: View {
        @Bindable var model: Model
        var body: some View {
            ComposerTextInput(draft: $model.draft, focused: $model.focused,
                              session: ObjectIdentifier(model), enabled: true, placeholder: model.placeholder,
                              onSubmit: {}, onMove: { _ in false }, onEscape: {})
                .frame(width: 400).fixedSize(horizontal: false, vertical: true)
        }
    }

    func bridgesFocusAndPreservesComposition() async throws {
        _ = NSApplication.shared
        let model = Model()
        let host = NSHostingView(rootView: Host(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 240),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        func findEditor(in view: NSView) -> ComposerTextInput.EditorScrollView? {
            if let editor = view as? ComposerTextInput.EditorScrollView { return editor }
            return view.subviews.lazy.compactMap { findEditor(in: $0) }.first
        }
        guard let view = findEditor(in: host) else { throw CheckFailure(description: "Composer editor not mounted") }
        // Native mouse/keyboard focus must update the state used by the palette
        // and border; background clicks must be able to request focus in turn.
        try expect(window.makeFirstResponder(view.editor))
        try await settle()
        try expect(model.focused)
        try expect(window.makeFirstResponder(host))
        try await settle()
        try expect(!model.focused)
        model.focused = true
        try await settle()
        try expect(window.firstResponder === view.editor)
        let oneLine = host.fittingSize.height
        model.draft = ComposerDraft(String(repeating: "line\n", count: 30))
        try await settle()
        host.layoutSubtreeIfNeeded()
        try expect(host.fittingSize.height > oneLine && host.fittingSize.height <= oneLine * 8)
        model.draft = ComposerDraft()
        try await settle()
        view.editor.setMarkedText("かな", selectedRange: NSRange(location: 2, length: 0),
                                  replacementRange: NSRange(location: 0, length: 0))
        model.placeholder = "Changed while composing"
        try await settle()
        try expect(view.editor.hasMarkedText() && view.editor.string == "かな")
        // A genuine external replacement still wins over provisional input.
        model.draft = ComposerDraft("replacement")
        try await settle()
        try expect(view.editor.string == "replacement")
        model.focused = false
        try await settle()
        try expect(window.firstResponder !== view.editor)
    }

    func retiredEditorsCannotApplyQueuedFocus() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 240),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let root = NSView(frame: window.contentLayoutRect)
        let original = ComposerTextInput.EditorScrollView()
        let replacement = ComposerTextInput.EditorScrollView()
        original.frame = NSRect(x: 20, y: 20, width: 400, height: 40)
        replacement.frame = NSRect(x: 20, y: 100, width: 400, height: 40)
        root.addSubview(original)
        root.addSubview(replacement)
        window.contentView = root
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        let session = ObjectIdentifier(root)
        let state = ComposerEditingState()
        let draft = ComposerDraft()
        var originalReports: [Bool] = []
        original.onFocus = { originalReports.append($0) }
        original.update(draft: draft, session: session, request: 1, enabled: true,
                        focused: true, editingState: state)
        // Claim the shared presentation before the original's queued focus runs.
        replacement.update(draft: draft, session: session, request: nil, enabled: true,
                           focused: false, editingState: state)
        original.editor.onFocus?(true)
        try await settle()
        try expect(window.firstResponder !== original.editor && originalReports.isEmpty)

        var replacementReports: [Bool] = []
        let responderBeforeDetaching = window.firstResponder
        replacement.onFocus = { replacementReports.append($0) }
        replacement.editor.onFocus?(true)
        replacement.update(draft: draft, session: session, request: 2, enabled: true,
                           focused: true, editingState: state)
        // Even when callbacks retain the old representable, detaching invalidates
        // work already queued on the main thread.
        replacement.detach()
        try await settle()
        try expect(window.firstResponder === responderBeforeDetaching && replacementReports.isEmpty)
    }

    func preservesViewportAcrossFocusChanges() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let root = NSView(frame: window.contentLayoutRect)
        let view = ComposerTextInput.EditorScrollView()
        view.frame = NSRect(x: 20, y: 20, width: 500, height: 120)
        root.addSubview(view)
        let other = NSTextField(string: "Another field")
        other.frame = NSRect(x: 20, y: 200, width: 300, height: 24)
        root.addSubview(other)
        window.contentView = root
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        let session = NSObject()
        let draft = ComposerDraft((1...40).map { "Line \($0): a long composer draft" }.joined(separator: "\n"))
        view.update(draft: draft, session: ObjectIdentifier(session), request: 1, enabled: true, focused: true)
        try await settle()
        try expect(window.firstResponder === view.editor)
        view.editor.setSelectedRange(NSRange(location: draft.text.utf16.count, length: 0))
        view.editor.scrollRangeToVisible(view.editor.selectedRange())
        try await settle()
        let bottom = view.contentView.bounds.origin
        try expect(bottom.y > 0)

        // Include manually scrolling away from the caret, not just following it.
        for origin in [bottom, NSPoint(x: 0, y: bottom.y / 2)] {
            view.contentView.scroll(to: origin)
            view.reflectScrolledClipView(view.contentView)
            let selection = view.editor.selectedRange()
            try expect(window.makeFirstResponder(other))
            try await settle()
            try expect(view.contentView.bounds.origin == origin)
            // Unrelated SwiftUI updates must not replace the draft or viewport.
            view.update(draft: draft, session: ObjectIdentifier(session), request: 1, enabled: true, focused: false)
            try expect(window.makeFirstResponder(view.editor))
            try await settle()
            try expect(view.contentView.bounds.origin == origin)
            try expect(view.editor.selectedRange() == selection)
            view.update(draft: draft, session: ObjectIdentifier(session), request: 2, enabled: true, focused: true)
            try await settle()
            try expect(view.contentView.bounds.origin == origin && view.editor.selectedRange() == selection)
            // Mouse refocus is covered through NSApplication.run() in
            // ComposerEventTests; native mouse tracking needs a running app loop.
        }
        view.update(draft: ComposerDraft(), session: ObjectIdentifier(session), request: 2, enabled: true, focused: true)
        try await settle()
        try expect(view.editor.string.isEmpty && view.contentView.bounds.origin == .zero)
        try expect(view.editor.selectedRange() == NSRange(location: 0, length: 0))
        // Field-style Tab traversal must not insert a literal tab in the draft.
        view.editor.nextKeyView = other
        view.editor.doCommand(by: #selector(NSResponder.insertTab(_:)))
        try expect(window.firstResponder === other.currentEditor())
        try expect(view.editor.string.isEmpty)
    }

    func sizesAndRoutesEditingCommands() throws {
        _ = NSApplication.shared
        let view = ComposerTextInput.EditorScrollView()
        let session = NSObject()
        func setText(_ text: String) {
            view.update(draft: ComposerDraft(text), session: ObjectIdentifier(session), request: nil,
                        enabled: true, focused: false)
        }
        setText("")
        let oneLine = view.height(for: 400)
        setText("one\ntwo")
        try expect(view.height(for: 400) > oneLine)
        setText(String(repeating: "line\n", count: 40))
        let maximum = view.height(for: 400)
        try expect(maximum <= oneLine * 8 && maximum > oneLine * 7)
        setText(String(repeating: "wrapped text ", count: 8))
        try expect(view.height(for: 140) > view.height(for: 600))

        var submitted = 0
        var escaped = 0
        var moves: [Int] = []
        var changed = ""
        view.onSubmit = { submitted += 1 }
        view.onEscape = { escaped += 1 }
        view.onMove = { moves.append($0); return true }
        view.onChange = { changed = $0.text }
        try expect(view.textView(view.editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        try expect(submitted == 1)
        try expect(!view.textView(view.editor, doCommandBy: #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:))))
        try expect(view.textView(view.editor, doCommandBy: #selector(NSResponder.moveUp(_:))))
        try expect(view.textView(view.editor, doCommandBy: #selector(NSResponder.moveDown(_:))))
        try expect(moves == [-1, 1])
        view.onMove = { _ in false }
        try expect(!view.textView(view.editor, doCommandBy: #selector(NSResponder.moveDown(_:))))
        try expect(view.textView(view.editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        try expect(escaped == 1)
        setText("")
        view.editor.insertText("hello", replacementRange: NSRange(location: 0, length: 0))
        try expect(changed == "hello")
        view.editor.setMarkedText("composing", selectedRange: NSRange(location: 9, length: 0),
                                  replacementRange: NSRange(location: 0, length: 5))
        try expect(!view.textView(view.editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        try expect(submitted == 1)
    }

    func drawsConsistentCaret() throws {
        _ = NSApplication.shared
        let view = ComposerTextInput.EditorScrollView()
        try expect(view.editor.insertionPointColor == NSColor.controlAccentColor)
        // Draw offscreen with a fixed test color, independent of the system accent,
        // active app and blink phase. Do not change the user's appearance settings.
        let editor = CaretDrawingEditor(usingTextLayoutManager: false)
        editor.insertionPointColor = AppColors.nativeBlue
        editor.frame = NSRect(x: 0, y: 0, width: 100, height: 30)
        for scale in [1, 2] {
            for x: CGFloat in [-0.5, 24.5] {
                let rect = NSRect(x: x, y: 2, width: 1, height: 20)
                let caret = editor.caretRect(for: rect)
                try expect(caret.width == 2 && caret.minX >= 0)
                let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 100 * scale,
                                              pixelsHigh: 30 * scale, bitsPerSample: 8, samplesPerPixel: 4,
                                              hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                              bytesPerRow: 0, bitsPerPixel: 0)!
                let context = NSGraphicsContext(bitmapImageRep: bitmap)!
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = context
                context.cgContext.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
                NSColor.white.setFill()
                NSRect(x: 0, y: 0, width: 100, height: 30).fill()
                // Even a native callback supplying a text color must use blue.
                editor.drawInsertionPoint(in: rect, color: .black, turnedOn: true)
                context.flushGraphics()
                NSGraphicsContext.restoreGraphicsState()
                // Fractional backing coordinates may split an edge over two
                // pixels; compare ink coverage rather than counting edge pixels.
                let blueCoverage = (0..<bitmap.pixelsWide).reduce(CGFloat.zero) { coverage, x in
                    guard let color = bitmap.colorAt(x: x, y: 10 * scale)?.usingColorSpace(.deviceRGB) else { return coverage }
                    return coverage + max(0, color.blueComponent - color.redComponent)
                }
                try expect(abs(blueCoverage - CGFloat(2 * scale)) < 0.03)
            }
        }
    }

    private final class CaretDrawingEditor: ComposerTextInput.Editor {
        override var shouldDrawInsertionPoint: Bool { true }
    }

    private func settle() async throws { try await Task.sleep(for: .milliseconds(30)) }
}
