import AppKit

@MainActor struct LinkedTextInvestigationTests {
    func selectionMenuAndNativeInteraction() async throws {
        _ = NSApplication.shared
        let controller = InvestigationController()
        let scope = InvestigationScope(controller: controller, messageID: UUID(), surface: "body")
        controller.bind(sessionID: UUID(), request: { quote, query in
            try expect(quote == "apple" && query == "Why?")
            return "Answer"
        })
        let text = NSMutableAttributedString(attributedString: LinkedText.attributed(AttributedString("🌱 apple pear\nnext")))
        let word = (text.string as NSString).range(of: "apple")
        let link = URL(string: "https://example.invalid/")!
        text.addAttributes([.link: link, MarkdownText.codeSnippet: "apple"], range: word)

        let frame = NSRect(x: 0, y: 0, width: 360, height: 100)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        let storage = NSTextStorage(), layout = NSLayoutManager(), container = NSTextContainer(size: frame.size)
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
        let copyCode = unscoped.item(withTitle: "Copy Code")
        try expect(unscoped.item(withTitle: "Investigate…") == nil && copyCode?.target === view && copyCode?.representedObject as? String == "apple")
        func actions(_ menu: NSMenu) -> [String] {
            menu.items.flatMap { item in
                (item.action.map { [NSStringFromSelector($0)] } ?? []) + (item.submenu.map(actions) ?? [])
            }
        }
        let kept = actions(unscoped)
        try expect(kept.contains("copy:") && kept.contains("copyLink:"))
        try expect(Set(kept).isDisjoint(with: ["cut:", "paste:", "pasteAsPlainText:", "underline:", "toggleSmartInsertDelete:",
                                              "startSpeaking:", "stopSpeaking:"]))

        view.investigationScope = scope
        let pear = (text.string as NSString).range(of: "pear")
        try await verifyPresentedMenus(view, in: window, selectedPoint: finalLetter, otherPoint: point(pear.location),
                                       original: word, next: pear)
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
        let anchor = InvestigationAnchor(messageID: scope.messageID, surface: scope.surface, range: word, quote: "apple")
        let originalText = NSAttributedString(attributedString: storage)
        try expect(NSApp.sendAction(action, to: item.target, from: item))
        try expect(controller.presentation?.anchor == anchor)
        try expect(view.selectedRanges.allSatisfy { $0.rangeValue.length == 0 })
        controller.submit("Why?")
        let deadline = ContinuousClock.now + .seconds(3)
        while case .loading = controller.presentation?.phase, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        guard case let .answer(record) = controller.presentation?.phase else {
            throw CheckFailure(description: "Expected the investigation to complete")
        }
        try expect(record.anchor == anchor)
        controller.dismiss()
        try expect(view.selectedRanges.allSatisfy { $0.rangeValue.length == 0 } && storage.isEqual(to: originalText))

        var opened: [URL] = []
        let coordinator = LinkedText.Coordinator()
        coordinator.open = { opened.append($0) }
        view.delegate = coordinator
        defer { withExtendedLifetime(coordinator) {} }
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
        view.setSelectedRange(NSRange(location: 0, length: 0))
        press(point(word.location + 2))
        try expect(opened == [link] && !controller.isPresented)
        try expect(storage.attribute(.link, at: word.location, effectiveRange: nil) as? URL == link)

        view.setSelectedRange(NSRange(location: 0, length: 0))
        press(point(pear.location), dragTo: point(NSMaxRange(pear) - 1, fraction: 0.9))
        try expect(view.selectedRange() == pear)
        view.setSelectedRange(NSRange(location: 0, length: 0))
        let pearMiddle = point(pear.location + 1)
        press(pearMiddle)
        press(pearMiddle, count: 2)
        try expect(view.selectedRange() == pear && !controller.isPresented)

        // A stale menu item retains the original quote without clearing a newer selection.
        view.update(NSAttributedString(string: "🌱 other pear\nnext"))
        let currentSelection = view.selectedRange()
        try expect(currentSelection.length > 0)
        try expect(NSApp.sendAction(action, to: item.target, from: item))
        try expect(controller.presentation?.anchor == anchor && view.selectedRange() == currentSelection)
        controller.dismiss()

        let badge = ComposerDraft(parts: [.text("<"), .paste("original\n🌱"), .text(">")]).attributedString(font: .systemFont(ofSize: 13))
        view.update(badge)
        try expect(view.investigationQuote(in: NSRange(location: 0, length: badge.length)) == "<original\n🌱>")
    }

    // A contextual plug-in can appear in the tracked menu's accessibility children
    // without ever appearing in NSMenu.items. Inspect our own menu, not the screen.
    @MainActor private final class MenuTracking: NSObject {
        var displayed: Set<String> = []
        var model: Set<String> = []
        var copyTarget: NSTextView?

        @objc func began(_ note: Notification) {
            guard let menu = note.object as? NSMenu else { return }
            // Sample on the first turn of the native tracking loop rather than
            // assuming that a synthetic mouse press holds a menu for N seconds.
            perform(#selector(sample(_:)), with: menu, afterDelay: 0, inModes: [.eventTracking])
        }

        @objc private func sample(_ menu: NSMenu) {
            displayed = Set((menu.accessibilityChildren() ?? []).compactMap { ($0 as? NSAccessibilityProtocol)?.accessibilityTitle() })
            model = Set(menu.items.map(\.title))
            if let copy = menu.items.first(where: { $0.action == #selector(NSText.copy(_:)) }),
               copy.isEnabled, displayed.contains(copy.title) {
                copyTarget = NSApp.target(forAction: #selector(NSText.copy(_:)), to: copy.target, from: copy) as? NSTextView
            }
            menu.cancelTrackingWithoutAnimation()
        }
    }

    private func verifyPresentedMenus(_ view: NSTextView, in window: NSWindow, selectedPoint: NSPoint, otherPoint: NSPoint,
                                      original: NSRange, next: NSRange) async throws {
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
        defer { window.orderOut(nil) }
        let other = NSWindow(contentRect: window.frame.offsetBy(dx: window.frame.width, dy: 0), styleMask: [.titled],
                             backing: .buffered, defer: false)
        let editor = NSTextView(frame: other.contentView!.bounds)
        editor.string = "A different Copy target"
        other.contentView = editor
        other.makeKeyAndOrderFront(nil)
        other.makeFirstResponder(editor)
        defer { other.orderOut(nil) }
        editor.selectAll(nil)
        // Let LaunchServices finish activation before entering modal menu tracking.
        NSApp.activate()
        for _ in 0..<50 {
            try await Task.sleep(for: .milliseconds(20))
            if NSApp.isActive && other.isKeyWindow { break }
        }
        try expect(NSApp.isActive && !window.isKeyWindow && other.isKeyWindow)
        view.setSelectedRange(original)

        for existing in [true, false] {
            let tracking = MenuTracking()
            NotificationCenter.default.addObserver(tracking, selector: #selector(MenuTracking.began(_:)),
                                                   name: NSMenu.didBeginTrackingNotification, object: nil)
            defer { NotificationCenter.default.removeObserver(tracking) }
            // Drive the app event loop, including its current event and the
            // matching button-up. Nothing is posted to the window server.
            let types: [NSEvent.EventType] = existing ? [.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp]
            for type in types {
                let click = NSEvent.mouseEvent(with: type, location: existing ? selectedPoint : otherPoint,
                    modifierFlags: existing ? [] : .control, timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: -1, clickCount: 1, pressure: type == types[0] ? 1 : 0)!
                NSApp.postEvent(click, atStart: false)
            }
            for _ in 0..<50 where tracking.model.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
            guard tracking.copyTarget === view, view.selectedRange() == (existing ? original : next) else {
                throw CheckFailure(description: "Wrong context selection/Copy target: \(types[0]), \(view.selectedRange()), displayed \(tracking.displayed), model \(tracking.model)")
            }
            let extras = tracking.displayed.subtracting(tracking.model).subtracting([""])
            guard extras.isEmpty else { throw CheckFailure(description: "AppKit added items during native menu tracking: \(extras)") }
            try expect(!tracking.displayed.contains(where: { $0.localizedCaseInsensitiveContains("Siri") }))
            try expect(tracking.displayed.contains("Investigate…") == existing && tracking.displayed.contains("Copy Code") == existing)
        }
    }
}
