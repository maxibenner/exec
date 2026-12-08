import AppKit

@MainActor struct UserBubblePasteTests {
    func rendersAndCopiesCompactPastes() throws {
        _ = NSApplication.shared
        let prefix = "🐈[", first = " cafe\u{301}\r\n雪\t", second = "👩🏽‍💻", suffix = "]尾"
        let source = prefix + first + second + suffix
        let ranges = [MessagePasteRange(start: prefix.utf8.count, length: first.utf8.count),
                      MessagePasteRange(start: (prefix + first).utf8.count, length: second.utf8.count)]
        let index = prefix.utf16.count
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for queued in [false, true] {
            let text = UserBubbleText(text: source, pasteRanges: ranges, isQueued: queued).rendered
            let view = LinkedText.TextView(frame: NSRect(x: 0, y: 0, width: 400, height: 100))
            view.update(text)
            try expect(view.string == prefix + "\u{fffc}\u{fffc}" + suffix)
            let color: NSColor = queued ? .labelColor : .white
            try expect(text.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == color)
            for (offset, full) in [first, second].enumerated() {
                let position = index + offset
                var run = NSRange()
                let tip = text.attribute(.toolTip, at: position, effectiveRange: &run) as? String
                try expect(run == NSRange(location: position, length: 1) && tip?.utf8.elementsEqual(full.utf8) == true)
                let badge = text.attribute(.attachment, at: position, effectiveRange: nil) as? ComposerPasteAttachment
                let cell = badge?.attachmentCell as? NSTextAttachmentCell
                try expect(cell?.stringValue == (offset == 0 ? "2 pasted words" : "0 pasted words"))
                try expect(cell?.attributedStringValue.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == color)
            }
            for (range, expected) in [(NSRange(location: index, length: 1), first),
                                      (NSRange(location: index + 1, length: 2), second + "]"),
                                      (NSRange(location: 0, length: text.length), source)] {
                view.setSelectedRange(range)
                try expect(view.writablePasteboardTypes == [.string])
                try expect(view.writeSelection(to: board, types: view.writablePasteboardTypes))
                try expect(board.string(forType: .string)?.utf8.elementsEqual(expected.utf8) == true)
            }
            let size = LinkedText.measuredSize(of: text, width: nil)
            try expect(size.width > 40 && size.width < 400)
            try expect(LinkedText.measuredSize(of: text, width: 60).height > size.height)
        }
    }

    func invalidRangesKeepEntireMessagePlain() throws {
        let text = "X🦊 tail"
        let valid = MessagePasteRange(start: 0, length: 1)
        for bad in [MessagePasteRange(start: -1, length: 1), .init(start: 1, length: 0), .init(start: 1, length: -1),
                    .init(start: 100, length: 1), .init(start: 1, length: .max), .init(start: .max, length: .max),
                    .init(start: 2, length: 3), .init(start: 1, length: 3), valid] {
            let rendered = UserBubbleText(text: text, pasteRanges: [valid, bad], isQueued: false).rendered
            try expect(rendered.isEqual(to: LinkedText.attributed(AttributedString(text), foregroundColor: .white)))
        }
    }
}
