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

        let first = "  cafe\u{301}\r\n雪\t\n" + String(repeating: "first paste\n", count: 80)
        let second = "👩🏽‍💻\nβ  \n" + String(repeating: "second paste\n", count: 80)
        editor.setSelectedRange((editor.string as NSString).range(of: "old"))
        try paste(first, into: editor)
        editor.insertText(" + ", replacementRange: editor.selectedRange())
        try paste(second, into: editor)
        try expect(editor.string == "🐈[\u{fffc} + \u{fffc}]尾")
        try expect(draft.parts == [.text("🐈["), .paste(first), .text(" + "), .paste(second), .text("]尾")])
        try expect(draft.text.utf8.elementsEqual("🐈[\(first) + \(second)]尾".utf8))
        let firstIndex = "🐈[".utf16.count
        for (index, expected) in [(firstIndex, first), (firstIndex + 4, second)] {
            var run = NSRange()
            let tip = editor.textStorage?.attribute(.toolTip, at: index, effectiveRange: &run) as? String
            try expect(tip?.utf8.elementsEqual(expected.utf8) == true && run == NSRange(location: index, length: 1))
        }
        try expect(editor.textStorage?.attribute(.toolTip, at: firstIndex + 1, effectiveRange: nil) == nil)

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
        try expect(draft.parts == [.inlinePaste("/clear")] && draft.command == nil && editor.string == "/clear")
        let remounted = ComposerTextInput.EditorScrollView()
        remounted.update(draft: draft, session: ObjectIdentifier(remounted), request: nil, enabled: true, focused: false)
        try expect(ComposerDraft(attributedString: remounted.editor.attributedString()).command == nil)
        editor.setSelectedRange(NSRange(location: 3, length: 0))
        editor.insertText("X", replacementRange: editor.selectedRange())
        try expect(draft.parts == [.inlinePaste("/cl"), .text("X"), .inlinePaste("ear")])
        try expect(ComposerDraft("/clear").command?.page == .clear)
    }

    func badgesOnlyUseLargePastes() throws {
        _ = NSApplication.shared
        let view = ComposerTextInput.EditorScrollView()
        let editor = view.editor
        var draft = ComposerDraft()
        view.onChange = { draft = $0 }
        view.update(draft: draft, session: ObjectIdentifier(view), request: nil, enabled: true, focused: false)
        for (text, compact) in [
            (String(repeating: "👩🏽‍💻", count: 799), false),
            (String(repeating: "👩🏽‍💻", count: 800), true),
            ("one\r\n\r\ntwo\n \nthree\nfour\nfive\nsix", false)
        ] {
            editor.selectAll(nil)
            try paste(text, into: editor)
            try expect(editor.string == (compact ? "\u{fffc}" : text))
            try expect(draft.parts == [compact ? .paste(text) : .inlinePaste(text)])
            try expect(draft.text.utf8.elementsEqual(text.utf8))
        }
    }

    func badgeDoesNotGrowASingleLine() throws {
        _ = NSApplication.shared
        let view = ComposerTextInput.EditorScrollView()
        let editor = view.editor
        view.update(draft: ComposerDraft(), session: ObjectIdentifier(view), request: nil, enabled: true, focused: false)
        let width: CGFloat = 360
        let standardHeight = view.height(for: width)
        try paste(String(repeating: "a", count: 800), into: editor)
        let badge = editor.textStorage?.attribute(.attachment, at: 0, effectiveRange: nil) as? ComposerPasteAttachment
        try expect((badge?.attachmentCell as? NSTextAttachmentCell)?.stringValue == "1 pasted word")
        try expect(view.height(for: width) == standardHeight)
        editor.insertText(" Agyp", replacementRange: editor.selectedRange())
        try expect(view.height(for: width) == standardHeight)
        editor.insertText("Agyp ", replacementRange: NSRange(location: 0, length: 0))
        try expect(view.height(for: width) == standardHeight)
        editor.insertText("\nnext line", replacementRange: editor.selectedRange())
        try expect(view.height(for: width) == 2 * standardHeight)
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
        let raw = String(repeating: "line one\nline two\n", count: 50)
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

        let raw = String(repeating: "👩🏽‍💻 cafe\u{301}!\r\n", count: 100)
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
        try expect((badge?.attachmentCell as? NSTextAttachmentCell)?.stringValue == "100 pasted words")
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
