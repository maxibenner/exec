import AppKit

@MainActor struct LinkedTextInvestigationTests {
    func selectionMenuAndHighlights() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = InvestigationCache(temporaryDirectory: root, profile: try AgentBundleConfiguration(info: [:]))
        let controller = InvestigationController(cache: cache)
        let session = UUID(), scope = InvestigationScope(controller: controller, messageID: UUID(), surface: "body")
        let text = NSMutableAttributedString(attributedString: LinkedText.attributed(AttributedString("🌱 apple pear\nnext")))
        let word = (text.string as NSString).range(of: "apple")
        let overlap = NSRange(location: word.location + 2, length: 3)
        let link = URL(string: "https://example.invalid/")!
        text.addAttributes([.link: link, MarkdownText.codeSnippet: "apple"], range: word)
        func save(_ range: NSRange, _ quote: String) throws -> InvestigationRecord {
            let anchor = InvestigationAnchor(messageID: scope.messageID, surface: scope.surface, range: range, quote: quote)
            let record = InvestigationRecord(id: UUID(), anchor: anchor, query: "?", answer: "Answer")
            _ = try cache.append(record, sessionID: session)
            return record
        }
        let old = try save(word, "apple"), newest = try save(overlap, "ple")
        _ = try save(word, "stale")
        _ = try save(NSRange(location: NSNotFound, length: 7), "missing")
        controller.bind(sessionID: session) { _, _ in throw CheckFailure(description: "Unexpected request") }

        let frame = NSRect(x: 0, y: 0, width: 360, height: 100)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        let storage = NSTextStorage(), layout = InvestigationLayoutManager(), container = NSTextContainer(size: frame.size)
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        let view = LinkedText.TextView(frame: frame, textContainer: container)
        view.isEditable = false
        view.isSelectable = true
        window.contentView = view
        defer { window.contentView = nil }
        view.update(text)
        func point(_ index: Int, fraction: CGFloat = 0.25) -> NSPoint {
            let rect = layout.boundingRect(forGlyphRange: NSRange(location: layout.glyphIndexForCharacter(at: index), length: 1), in: container)
            return view.convert(NSPoint(x: rect.minX + rect.width * fraction + view.textContainerOrigin.x,
                                        y: rect.midY + view.textContainerOrigin.y), to: nil)
        }
        func event(_ type: NSEvent.EventType, _ pt: NSPoint, count: Int = 1) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: pt, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1)!
        }
        let finalLetter = point(NSMaxRange(word) - 1, fraction: 0.85)
        let contextClick = event(.rightMouseDown, finalLetter)
        view.setSelectedRange(word)
        let unscoped = view.menu(for: contextClick)!
        try expect(unscoped.item(withTitle: "Investigate…") == nil && unscoped.item(withTitle: "Copy Code") != nil)
        func actions(_ menu: NSMenu) -> [String] {
            menu.items.flatMap { item in
                (item.action.map { [NSStringFromSelector($0)] } ?? []) + (item.submenu.map(actions) ?? [])
            }
        }
        let kept = actions(unscoped)
        try expect(kept.contains("copy:") && kept.contains("copyLink:") && kept.contains("startSpeaking:"))
        try expect(Set(kept).isDisjoint(with: ["cut:", "paste:", "pasteAsPlainText:", "underline:", "toggleSmartInsertDelete:"]))

        view.updateInvestigations(in: scope, enabled: true)
        try expect(layout.ranges == [word, overlap] && view.investigation(at: word.location)?.id == old.id)
        try expect(view.investigation(at: overlap.location)?.id == newest.id && view.selectedRange() == word)
        // Neither the word AppKit will auto-select, nor a nearest glyph in blank space, counts.
        view.setSelectedRange(NSRange(location: 0, length: 2))
        try expect(view.menu(for: contextClick)?.item(withTitle: "Investigate…") == nil)
        view.setSelectedRange(NSRange(location: 0, length: text.length))
        let blank = NSPoint(x: frame.maxX - 1, y: finalLetter.y)
        try expect(view.menu(for: event(.rightMouseDown, blank))?.item(withTitle: "Investigate…") == nil)
        view.setSelectedRange(word)
        let menu = view.menu(for: contextClick)!
        guard let item = menu.item(withTitle: "Investigate…"), let action = item.action else {
            throw CheckFailure(description: "Missing investigation on the final selected character")
        }
        view.update(NSAttributedString(string: "🌱 other pear\nnext"))
        try expect(layout.ranges.isEmpty)
        view.setSelectedRange(NSRange(location: 0, length: 0))
        NSApp.sendAction(action, to: item.target, from: item)
        try expect(controller.presentation?.anchor == old.anchor)
        controller.dismiss()

        let badge = ComposerDraft(parts: [.text("<"), .paste("original\n🌱"), .text(">")]).attributedString(font: .systemFont(ofSize: 13))
        view.update(badge)
        try expect(view.investigationQuote(in: NSRange(location: 0, length: badge.length)) == "<original\n🌱>")
        view.update(text)
        try verifyStackedPaint(layout, sample: overlap)
        var opened: [URL] = []
        let coordinator = LinkedText.Coordinator()
        coordinator.open = { opened.append($0) }
        view.delegate = coordinator
        defer { withExtendedLifetime(coordinator) {} }
        let start = point(overlap.location), end = point(NSMaxRange(word) - 1, fraction: 0.9)
        func press(_ pt: NSPoint, dragTo: NSPoint? = nil, count: Int = 1) {
            // Supply tracking events to this process only, not the desktop/window server.
            let up = event(.leftMouseUp, dragTo ?? pt, count: count)
            NSApp.postEvent(up, atStart: true)
            if let dragTo { NSApp.postEvent(event(.leftMouseDragged, dragTo, count: count), atStart: true) }
            view.mouseDown(with: event(.leftMouseDown, pt, count: count))
            if let up = window.nextEvent(matching: .leftMouseUp, until: .now, inMode: .default, dequeue: true) {
                view.mouseUp(with: up)
            }
        }
        press(start, dragTo: end)
        try expect(view.selectedRange() == overlap && storage.attribute(.link, at: overlap.location, effectiveRange: nil) as? URL == link)
        press(start)
        press(start, count: 2)
        try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.1))
        try expect(view.selectedRange() == word && !controller.isPresented)
        press(start)
        try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.1))
        guard case let .answer(record, saved: true) = controller.presentation?.phase, record.id == newest.id else {
            throw CheckFailure(description: "Single click on the overlap must reopen the newest saved answer")
        }
        controller.dismiss()
        try expect(opened.isEmpty)
        view.updateInvestigations(in: nil, enabled: true)
        view.setSelectedRange(NSRange(location: 0, length: 0))
        press(start)
        try expect(opened == [link])
        try expect(layout.ranges.isEmpty && storage.attribute(.link, at: overlap.location, effectiveRange: nil) as? URL == link)
    }

    private func verifyStackedPaint(_ layout: InvestigationLayoutManager, sample: NSRange) throws {
        let ranges = layout.ranges
        defer { layout.ranges = ranges }
        // Sample only the overlapping glyphs on a transparent, offscreen surface.
        // A single replacement background (last mark wins) would have equal opacity.
        func opacity(layers: Int) -> Int {
            layout.ranges = Array(ranges.prefix(layers))
            let width = 360, height = 100
            let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            layout.drawBackground(forGlyphRange: layout.glyphRange(forCharacterRange: sample, actualCharacterRange: nil), at: .zero)
            NSGraphicsContext.restoreGraphicsState()
            let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
            return stride(from: 3, to: width * height * 4, by: 4).reduce(0) { $0 + Int(bytes[$1]) }
        }
        let none = opacity(layers: 0), one = opacity(layers: 1), two = opacity(layers: 2)
        try expect(none < one && one < two)
    }
}
