import AppKit

@MainActor struct ComposerPasteEditingTests {
    private func paste(_ text: String, into editor: NSTextView) throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try expect(board.setString(text, forType: .string))
        // Let AppKit negotiate the pasteboard type, just as it does for Cmd-V.
        try expect(editor.readSelection(from: board))
    }

    func replacesSelectionAndCopiesMixedBadgeText() throws {
        _ = NSApplication.shared
        let view = ComposerTextInput.EditorScrollView()
        let editor = view.editor
        var draft = ComposerDraft("🐈[old]尾")
        view.onChange = { draft = $0 }
        view.update(draft: draft, session: ObjectIdentifier(view), request: nil, enabled: true, focused: false)

        let first = "  cafe\u{301}\r\n雪\t"
        let second = "👩🏽‍💻\nβ  "
        editor.setSelectedRange((editor.string as NSString).range(of: "old"))
        try paste(first, into: editor)
        editor.insertText(" + ", replacementRange: editor.selectedRange())
        try paste(second, into: editor)
        try expect(editor.string == "🐈[\u{fffc} + \u{fffc}]尾")
        try expect(draft.parts == [.text("🐈["), .paste(first), .text(" + "), .paste(second), .text("]尾")])
        try expect(draft.text.utf8.elementsEqual("🐈[\(first) + \(second)]尾".utf8))

        // Exercise the write and delete steps of Cut without using the general clipboard.
        editor.setSelectedRange((editor.string as NSString).range(of: "\u{fffc} + \u{fffc}"))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try expect(editor.writeSelection(to: board, types: editor.writablePasteboardTypes))
        try expect(board.string(forType: .string)?.utf8.elementsEqual("\(first) + \(second)".utf8) == true)
        editor.delete(nil)
        try expect(draft.parts == [.text("🐈[]尾")])

        editor.selectAll(nil)
        try paste("/clear", into: editor)
        try expect(draft.command == nil && draft.text == "/clear")
        try expect(ComposerDraft("/clear").command?.page == .clear)
    }

    func undoesAndRedoesAtomicPasteEdits() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 80),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let view = ComposerTextInput.EditorScrollView()
        window.contentView = view
        defer { window.contentView = nil }
        let editor = view.editor
        var draft = ComposerDraft("LoldR")
        view.onChange = { draft = $0 }
        view.update(draft: draft, session: ObjectIdentifier(view), request: nil, enabled: true, focused: false)
        try expect(window.makeFirstResponder(editor))
        editor.setSelectedRange(NSRange(location: 1, length: 3))
        let raw = "one\ntwo"
        try paste(raw, into: editor)
        let pasted = draft.parts
        try expect(pasted == [.text("L"), .paste(raw), .text("R")])

        guard let undo = editor.undoManager else { throw CheckFailure(description: "Composer has no undo manager") }
        try expect(undo.canUndo)
        undo.undo()
        try expect(draft.parts == [.text("LoldR")] && undo.canRedo)
        undo.redo()
        try expect(draft.parts == pasted)

        editor.setSelectedRange(NSRange(location: 2, length: 0)) // Just after the badge.
        editor.deleteBackward(nil)
        try expect(draft.parts == [.text("LR")])
        undo.undo()
        try expect(draft.parts == pasted)
        undo.redo()
        try expect(draft.parts == [.text("LR")])
    }

    func restoresCompactBadgeWithoutCrossingSessions() throws {
        _ = NSApplication.shared
        let originalSession = ComposerEditingState(), plainSession = ComposerEditingState()
        func show(_ view: ComposerTextInput.EditorScrollView, _ draft: ComposerDraft, in session: ComposerEditingState) {
            view.update(draft: draft, session: ObjectIdentifier(session), request: nil,
                        enabled: true, focused: false, editingState: session)
        }

        let raw = String(repeating: "👩🏽‍💻e\u{301}\n", count: 100)
        var saved = ComposerDraft("")
        let original = ComposerTextInput.EditorScrollView()
        original.onChange = { saved = $0 }
        show(original, saved, in: originalSession)
        try paste(raw, into: original.editor)
        original.detach()

        let remounted = ComposerTextInput.EditorScrollView()
        show(remounted, saved, in: originalSession)
        let editor = remounted.editor
        try expect(editor.string == "\u{fffc}")
        let badge = editor.textStorage?.attribute(.attachment, at: 0, effectiveRange: nil) as? ComposerPasteAttachment
        try expect(badge?.text == raw)
        try expect((badge?.attachmentCell as? NSTextAttachmentCell)?.stringValue == "300 pasted characters")
        let width: CGFloat = 360
        let size = badge?.attachmentCell?.cellSize() ?? .zero
        try expect(size.width > 0 && size.width < width && size.height > 0)
        let compactHeight = remounted.height(for: width)

        // Same expanded text, but this session typed it: no badge should carry over.
        show(remounted, ComposerDraft(raw), in: plainSession)
        try expect(editor.string == raw && editor.textStorage?.attribute(.attachment, at: 0, effectiveRange: nil) == nil)
        try expect(remounted.height(for: width) > 2 * compactHeight)
    }
}
