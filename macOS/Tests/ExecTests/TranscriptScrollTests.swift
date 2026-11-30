import SwiftUI

@MainActor struct TranscriptScrollTests {
    func growthCoalescesWithoutMovingLogicalGeometry() throws {
        let layer = CALayer()
        let motion = TranscriptGrowthMotion()
        motion.layer = layer
        let frame = layer.frame
        motion.add(growth: 19)
        motion.add(growth: 29)
        try expect(motion.pendingOffset == 48)
        try expect(layer.animationKeys() == nil && layer.frame == frame)
        motion.commit()
        let animation = layer.animation(forKey: TranscriptGrowthMotion.animationKey) as! CABasicAnimation
        try expect(animation.fromValue as? CGFloat == 48 && animation.toValue as? CGFloat == 0)
        try expect(animation.duration == 0.18 && layer.transform.m42 == 0)
        motion.commit() // No new measurement: do not restart.
        try expect((layer.animation(forKey: TranscriptGrowthMotion.animationKey) as! CABasicAnimation).fromValue as? CGFloat == 48)
        motion.cancel()
        motion.add(growth: 1000)
        try expect(motion.pendingOffset == 72)
        motion.cancel()
        motion.commit()
        try expect(layer.animationKeys() == nil && motion.pendingOffset == nil)
    }

    func completionPreservesOnlyIdenticalRendering() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let state = TranscriptState()
        let view = TranscriptScrollView(state: state)
        window.contentView = view
        defer { view.detach(); window.contentView = nil }
        var messages = [Message(role: .assistant, text: String(repeating: "Paragraph.\n\n", count: 30) + "```swift\nlet code = 1\n```\n\nTail.", status: .streaming)]
        func update() {
            view.update(messages: messages, jumpRequest: state.jumpRequest)
            view.layoutSubtreeIfNeeded(); view.viewWillDraw()
        }
        func seedMotion() {
            // Policy-independent test of cancellation, not live presentation.
            let animation = CABasicAnimation(keyPath: "transform.translation.y")
            animation.fromValue = 48; animation.toValue = 0; animation.duration = 0.18
            view.documentView!.layer!.add(animation, forKey: TranscriptGrowthMotion.animationKey)
        }
        func active() -> Bool { view.documentView!.layer!.animation(forKey: TranscriptGrowthMotion.animationKey) != nil }
        update()
        seedMotion()
        _ = view.hitTest(NSPoint(x: 50, y: 50))
        _ = view.hitTest(NSPoint(x: -50, y: -50))
        try expect(active()) // Both accepted and rejected passive queries are inert.
        messages[0].status = .complete
        update()
        try expect(active() == !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        // Same source can change rendering on completion: an empty provisional
        // code block disappears. It must settle immediately, not finish the FLIP.
        messages[0].text += "\n\n```swift"
        messages[0].status = .streaming
        update()
        let streamingHeight = state.layout.totalHeight
        seedMotion()
        messages[0].status = .complete
        update()
        try expect(!active() && state.layout.totalHeight != streamingHeight)
        // Restyling, replacements and removals must not inherit old motion.
        for change in 0..<3 {
            seedMotion()
            if change == 0 { messages[0].text = "**Replacement**" }
            if change == 1 { messages = [Message(role: .assistant, text: messages[0].text)] }
            if change == 2 { messages = [] }
            update()
            try expect(!active())
        }
    }

    func pinsEveryMeasuredPassAndRespectsManualOptOut() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let state = TranscriptState()
        let view = TranscriptScrollView(state: state)
        window.contentView = view
        defer { view.detach(); window.contentView = nil }
        var messages = [Message(role: .assistant, text: String(repeating: "Answer paragraph.\n\n", count: 30),
                                status: .streaming)]
        func assertPinned() throws {
            try expect(state.followsLatest && !view.isAnimatingScroll)
            try expect(view.contentView.bounds.maxY == view.documentView!.bounds.height)
            for row in view.documentView!.subviews {
                try expect(abs(row.frame.height - ceil(row.fittingSize.height)) < 1)
            }
        }
        func update(inset: CGFloat = 0) throws {
            view.update(messages: messages, jumpRequest: state.jumpRequest, bottomInset: inset)
            try assertPinned() // No timer, Task sleep, or additional refresh allowed.
            view.layoutSubtreeIfNeeded()
            try assertPinned()
            view.viewWillDraw()
            try assertPinned()
        }
        try update()
        for count in [1, 10, 300] {
            messages[0].text += String(repeating: "More answer.\n\n", count: count)
            try update()
        }
        // A burst of initially estimated rows must be measured/mounted before
        // returning to paint, not just pinned to an old document-height estimate.
        messages += (0..<40).map { Message(role: .assistant, text: "Row \($0) with `code`", status: .streaming) }
        try update()
        for inset: CGFloat in [100, 20, 180, 0] { try update(inset: inset) }
        view.updateHeaderInset(52)
        try update(inset: 80)
        for width: CGFloat in [430, 820, 700] {
            view.frame.size.width = width
            try update()
        }
        // A keyboard/scrollbar movement of only two pixels must not be swallowed
        // by the old 40pt tolerance, even after no-op bounds notifications.
        view.withReaderScroll { view.contentView.scroll(to: NSPoint(x: 0, y: view.contentView.bounds.minY - 2)) }
        try expect(!state.followsLatest)
        NotificationCenter.default.post(name: NSView.boundsDidChangeNotification, object: view.contentView)
        let readingY = view.contentView.bounds.minY
        messages[0].text += String(repeating: "While reading.\n\n", count: 50)
        view.update(messages: messages, jumpRequest: state.jumpRequest)
        view.layoutSubtreeIfNeeded(); view.viewWillDraw()
        try expect(view.contentView.bounds.minY == readingY && !state.followsLatest)
        state.jumpToLatest()
        try update()
        messages[0].status = .complete
        try update()
        let sent = Message(role: .user, text: "Next question")
        messages.append(sent)
        view.update(messages: messages, jumpRequest: state.jumpRequest, immediateSendID: sent.id)
        try expect(!state.followsLatest)
        try expect(view.isAnimatingScroll == !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        state.jumpToLatest()
        try update()
        // Native wheel delivery is local, not posted to the system.
        let wheel = NSEvent(cgEvent: CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                            wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0)!)!
        view.scrollWheel(with: wheel)
        try expect(!state.followsLatest && !view.isAnimatingScroll)
    }

    func bottomFollowSurvivesNativeGeometryAndBounce() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let state = TranscriptState()
        let view = TranscriptScrollView(state: state)
        window.contentView = view
        defer { view.detach(); window.contentView = nil }
        var reply = Message(role: .assistant, text: "Short", status: .streaming)
        func update() throws {
            view.update(messages: [reply], jumpRequest: state.jumpRequest)
            view.layoutSubtreeIfNeeded(); view.viewWillDraw()
            try expect(state.followsLatest && !view.isAnimatingScroll)
            try expect(view.contentView.bounds.maxY == view.documentView!.bounds.height)
        }
        try update()
        try expect(view.contentView.bounds.minY == 0)
        for count in [2, 20, 40] {
            reply.text += String(repeating: "Growing paragraph.\n\n", count: count)
            try update()
        }
        let bottom = view.contentView.bounds.minY
        try expect(bottom > 100)
        // A delayed native layout/selection correction outside refresh used to
        // opt out on just two pixels of upward bounds movement.
        view.contentView.scroll(to: NSPoint(x: 0, y: bottom - 2))
        NotificationCenter.default.post(name: NSView.boundsDidChangeNotification, object: view.contentView)
        try expect(state.followsLatest)
        try update()
        // AppKit rubber-bands, then springs back without new reader input.
        for y in [bottom + 12, bottom + 6, bottom] {
            view.contentView.setBoundsOrigin(NSPoint(x: 0, y: y))
            view.refresh()
            try expect(state.followsLatest)
        }
        reply.text += "After bouncing.\n\n"
        try update()
        // Actual upward wheel intent opts out even at the edge. A native
        // rebound back to bottom cannot opt in on that reader's behalf.
        view.scrollWheel(with: wheel(1))
        try expect(!state.followsLatest)
        let newBottom = view.documentView!.bounds.height - view.contentView.bounds.height
        view.contentView.setBoundsOrigin(NSPoint(x: 0, y: newBottom))
        NotificationCenter.default.post(name: NSView.boundsDidChangeNotification, object: view.contentView)
        try expect(!state.followsLatest)
        // Scrollbar/keyboard tracking resumes within a fractional point margin,
        // not only when it happens to land less than one point from the edge.
        let target = ScrollerTarget(view: view)
        let scroller = view.verticalScroller!
        scroller.target = target
        scroller.action = #selector(ScrollerTarget.scroll)
        view.tile() // Reattach reader tracking around the native control's action.
        target.y = newBottom - 10
        try expect(scroller.sendAction(scroller.action, to: scroller.target))
        try expect(!state.followsLatest)
        target.y = newBottom - 1.5
        try expect(scroller.sendAction(scroller.action, to: scroller.target))
        try expect(state.followsLatest)
        reply.text += "Following again.\n\n"
        try update()
    }

    func measuredToolGroupIsMountedBeforePublishingFooter() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let state = TranscriptState()
        state.followsLatest = false
        let view = TranscriptScrollView(state: state)
        window.contentView = view
        defer { view.detach(); window.contentView = nil }
        let tools = (0..<5).map { index in
            let call = ToolCall(id: "call-\(index)", name: "list_files", arguments: #"{"path":"."}"#)
            return Message(role: .tool, text: "File.swift", toolResult: ToolResult(call: call, text: "File.swift"))
        }
        // Last-known heights survive a remount. Each formerly tall card's
        // correction exposes the next, then the two final cards and the footer.
        state.layout.update(messages: tools, width: 660)
        state.layout.measure(tools.prefix(3).map { ($0.id, 1_000) })
        view.update(messages: tools, jumpRequest: 0, bottomInset: 120, showsThinkingIndicator: true)
        guard let footer = view.thinkingIndicatorFrame, view.contentView.bounds.contains(footer) else {
            throw CheckFailure(description: "Expected the tool group and footer in the first viewport")
        }
        let cards = view.documentView!.subviews.filter { $0.frame.width == state.layout.width }
            .sorted { $0.frame.minY < $1.frame.minY }
        guard cards.count == tools.count else {
            throw CheckFailure(description: "Only \(cards.count) of \(tools.count) tool headers mounted above the visible footer")
        }
        for (card, next) in zip(cards, cards.dropFirst()) { try expect(card.frame.maxY == next.frame.minY) }
        try expect(cards.allSatisfy { $0.frame.height == ceil($0.fittingSize.height) })
        try expect(footer.minY == cards.last!.frame.maxY + TranscriptLayout.spacing)
    }

    @Observable fileprivate final class ToolRows { var messages: [Message] = [] }

    private struct StationaryTranscript: View {
        let rows: ToolRows
        let state: TranscriptState
        var body: some View {
            TranscriptView(messages: rows.messages, state: state, showsThinkingIndicator: true)
        }
    }

    func reusedToolHeaderDrawsOnFirstDisplay() async throws {
        _ = NSApplication.shared
        let state = TranscriptState()
        state.followsLatest = false
        let rows = ToolRows()
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 700, height: 500),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        let root = NSHostingView(rootView: StationaryTranscript(rows: rows, state: state))
        window.contentView = root
        defer { window.contentView = nil }
        func show(_ messages: [Message]) {
            // Exercise SwiftUI's updateNSView, not a direct scroll-view update.
            rows.messages = messages
            root.layoutSubtreeIfNeeded()
            window.display()
        }
        func tool(_ id: String) -> Message {
            let call = ToolCall(id: id, name: "list_files", arguments: #"{"path":"."}"#)
            return Message(role: .tool, text: "File.swift", toolResult: ToolResult(call: call, text: "File.swift"))
        }
        func checkTail(_ expected: Message) throws {
            guard state.layout.ids.last == expected.id, let scroll = state.scrollView,
                  let footer = scroll.thinkingIndicatorFrame, let doc = scroll.documentView,
                  let y = state.layout.offsets.last, let height = state.layout.heights.last else {
                throw CheckFailure(description: "Missing last tool row or thinking footer")
            }
            try expect(footer.minY == y + scroll.topInset + height + TranscriptLayout.spacing)
            // Sample only the header interior, not its outline or the neighboring card.
            let rect = CGRect(x: (doc.bounds.width - state.layout.width) / 2 + 12,
                              y: y + scroll.topInset + 8, width: 140, height: height - 16)
            guard let bitmap = doc.bitmapImageRepForCachingDisplay(in: rect) else {
                throw CheckFailure(description: "Could not draw the synthetic tool header")
            }
            doc.cacheDisplay(in: rect, to: bitmap)
            for y in 0..<bitmap.pixelsHigh { for x in 0..<bitmap.pixelsWide {
                if let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                   color.alphaComponent > 0.5, color.redComponent < 0.5 { return }
            } }
            throw CheckFailure(description: "Tool header has a frame above the footer but painted no glyphs")
        }
        let first = tool("first"), old = tool("old"), replacement = tool("replacement")
        let question = Message(role: .user, text: "Question")
        show([question, first, old]); try checkTail(old)
        show([question, first])
        // Let SwiftUI process the detached host's empty root before reusing it.
        try await Task.sleep(for: .milliseconds(80))
        show([question, first, replacement]); try checkTail(replacement)
    }

    func elasticScrollKeepsVisibleToolCardsWithThinkingFooter() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let state = TranscriptState()
        let view = TranscriptScrollView(state: state)
        window.contentView = view
        defer { view.detach(); window.contentView = nil }
        let document = view.documentView!
        let clip = ElasticClip(frame: view.contentView.frame)
        view.documentView = nil
        view.contentView = clip
        view.documentView = document

        let history = (0..<50).map { Message(role: .user, text: "Fixture message \($0)") }
        func tool(_ id: String) -> Message {
            let call = ToolCall(id: id, name: "list_files", arguments: #"{"path":"."}"#)
            return Message(role: .tool, text: "Fixture.swift", toolResult: ToolResult(call: call, text: "Fixture.swift"))
        }
        let first = tool("first")
        let second = tool("second")
        func update(_ tools: [Message], thinking: Bool = true) {
            view.update(messages: history + tools, jumpRequest: 0, bottomInset: 120, showsThinkingIndicator: thinking)
        }
        func lastToolRow() -> NSView? {
            guard let y = state.layout.offsets.last else { return nil }
            return document.subviews.first { $0.frame.minY == y + view.topInset && $0.frame.width == state.layout.width }
        }
        update([])
        view.layoutSubtreeIfNeeded()
        state.followsLatest = false
        clip.scroll(to: .zero)
        view.refresh()
        update([first])
        try expect(lastToolRow() == nil) // The result arrives while the tail is outside overscan.
        let height = document.bounds.height
        let bottom = height - clip.bounds.height
        clip.overflow = 8
        clip.scroll(to: NSPoint(x: 0, y: bottom + 8))
        view.refresh()
        guard let footer = view.thinkingIndicatorFrame, clip.bounds.contains(footer),
              let row = lastToolRow(), let hosted = row.subviews.first else {
            throw CheckFailure(description: "Expected a visible tool card and thinking footer during bounce")
        }
        try expect(!hosted.visibleRect.isEmpty && hosted.frame.height >= 30)
        // The bounce holds the scroll extent, not an 80pt estimate for a 40pt header.
        try expect(footer.minY == row.frame.minY + ceil(row.fittingSize.height) + TranscriptLayout.spacing)
        try expect(clip.bounds.minY == bottom + 8 && document.bounds.height == height)

        // Commit new content and the footer together, not while elastic geometry is held.
        update([first, second], thinking: false)
        try expect(view.thinkingIndicatorFrame == footer && state.layout.ids.last == first.id)
        // AppKit can round the edge to a device pixel. That must not strand pending layout.
        let edgeOffset = 1 / window.backingScaleFactor
        clip.overflow = edgeOffset
        clip.scroll(to: NSPoint(x: 0, y: bottom + edgeOffset))
        try expect(clip.bounds.maxY == height + edgeOffset)
        view.refresh()
        try expect(view.thinkingIndicatorFrame == nil && state.layout.ids.last == second.id)
        clip.overflow = nil
        clip.scroll(to: NSPoint(x: 0, y: document.bounds.height - clip.bounds.height))
        update([first, second])
        try expect(!state.followsLatest)
        guard let row = lastToolRow(), let footer = view.thinkingIndicatorFrame else {
            throw CheckFailure(description: "Missing settled tool card or thinking footer")
        }
        try expect(footer.minY == row.frame.maxY + TranscriptLayout.spacing)
    }

    // Hold the native elastic position without relying on a trackpad or scroll timing.
    private final class ElasticClip: NSClipView {
        var overflow: CGFloat?
        override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
            var bounds = super.constrainBoundsRect(proposedBounds)
            if let overflow, let documentView {
                bounds.origin.y = documentView.bounds.height - bounds.height + overflow
            }
            return bounds
        }
    }

    func boundaryWheelResumesShortReservedTurn() throws {
        _ = NSApplication.shared
        let state = TranscriptState()
        let view = TranscriptScrollView(state: state)
        defer { view.detach() }
        view.frame.size = NSSize(width: 700, height: 500)
        view.update(messages: [], jumpRequest: 0)
        let sent = Message(role: .user, text: "Question")
        var reply = Message(role: .assistant, text: "Short answer", status: .streaming)
        view.update(messages: [sent, reply], jumpRequest: 0, immediateSendID: sent.id)
        view.layoutSubtreeIfNeeded(); view.viewWillDraw()
        let y = view.contentView.bounds.minY
        try expect(view.contentView.bounds.maxY == view.documentView!.bounds.height)
        try expect(!state.followsLatest && state.sentMessageID == sent.id)
        // Merely filling reserved space or delivering a delayed bounds event is
        // not permission to abandon the new-turn top anchor.
        reply.text += " More of the short answer."
        view.update(messages: [sent, reply], jumpRequest: 0)
        NotificationCenter.default.post(name: NSView.boundsDidChangeNotification, object: view.contentView)
        try expect(!state.followsLatest && state.sentMessageID == sent.id)
        view.scrollWheel(with: wheel(-1)) // Down at the boundary: no bounds movement required.
        try expect(view.contentView.bounds.minY == y)
        try expect(state.followsLatest && state.sentMessageID == nil)
        reply.text += String(repeating: "Now beyond the fold.\n\n", count: 40)
        view.update(messages: [sent, reply], jumpRequest: 0)
        view.layoutSubtreeIfNeeded(); view.viewWillDraw()
        try expect(state.followsLatest && view.contentView.bounds.maxY == view.documentView!.bounds.height)
    }

    @MainActor private final class ScrollerTarget: NSObject {
        let view: TranscriptScrollView
        var y: CGFloat = 0
        init(view: TranscriptScrollView) { self.view = view }
        @objc func scroll() { view.contentView.scroll(to: NSPoint(x: 0, y: y)) }
    }

    private func wheel(_ delta: Int32) -> NSEvent {
        NSEvent(cgEvent: CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                wheelCount: 1, wheel1: delta, wheel2: 0, wheel3: 0)!)!
    }

    func headerUnderlapPreservesGeometryAndAnchors() throws {
        _ = NSApplication.shared
        let state = TranscriptState()
        let view = TranscriptScrollView(state: state)
        defer { view.detach() }
        let messages = (0..<8).map { Message(role: .user, text: "Message \($0)") }
        func settle(header: CGFloat, height: CGFloat = 300, width: CGFloat = 700) {
            view.frame.size = NSSize(width: width, height: height + header)
            view.updateHeaderInset(header)
            view.update(messages: messages, jumpRequest: state.jumpRequest, bottomInset: 100)
            for _ in 0..<8 { view.layoutSubtreeIfNeeded(); view.refresh() }
        }
        settle(header: 0)
        // Measure the whole fixture before comparing geometry; otherwise a
        // larger overscan region can legitimately replace more estimates.
        for _ in messages { view.navigateSentMessage(.previous); settle(header: 0) }
        state.jumpToLatest()
        settle(header: 0)
        let heights = state.layout.heights
        let width = state.layout.width
        let maximum = view.documentView!.frame.height - view.contentView.bounds.height
        try expect(maximum > 40)
        for header: CGFloat in [52, 0, 78] {
            settle(header: header)
            try expect(state.layout.width == width && state.layout.heights == heights)
            try expect(abs(view.contentView.bounds.minY - maximum) < 1)
            try expect(state.followsLatest)
        }
        // Keep a manually chosen reading position while the header changes.
        view.withReaderScroll { view.contentView.scroll(to: NSPoint(x: 0, y: 50)) }
        view.reflectScrolledClipView(view.contentView)
        view.refresh()
        try expect(!state.followsLatest)
        // Rows are actually mounted in the header-covered portion of the clip
        // view, not merely moved out of sight at the safe-area boundary.
        try expect(view.documentView!.subviews.contains {
            $0.frame.minY < view.contentView.bounds.minY + view.topInset &&
            $0.frame.maxY > view.contentView.bounds.minY
        })
        let anchor = state.anchor!
        for header: CGFloat in [0, 52, 78] {
            settle(header: header)
            try expect(state.anchor?.id == anchor.id)
            try expect(abs(state.anchor!.offset - anchor.offset) < 1)
            try expect(state.layout.heights == heights)
        }
        view.navigateSentMessage(.previous)
        let target = state.anchor!
        settle(header: 52)
        try expect(state.anchor?.id == target.id && abs(state.anchor!.offset - target.offset) < 1)
        // Reflow still preserves a message anchor, and jump-to-latest stays at
        // the natural bottom with both header and composer space included.
        settle(header: 52, height: 360, width: 540)
        state.jumpToLatest()
        settle(header: 52, height: 360, width: 540)
        try expect(abs(view.contentView.bounds.maxY - view.documentView!.frame.height) < 1)
        try expect(state.followsLatest)
        view.update(messages: [messages[0]], jumpRequest: state.jumpRequest, bottomInset: 100)
        for _ in 0..<8 { view.layoutSubtreeIfNeeded(); view.refresh() }
        try expect(view.contentView.bounds.minY == 0)
        try expect(view.documentView!.frame.height == view.contentSize.height)
        try expect(view.documentView!.subviews.allSatisfy { $0.frame.minY >= view.topInset })
    }

    func routesVerticalGesturesWithoutStealingOtherScrolling() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        window.contentView = root
        let transcript = ScrollRecorder(frame: NSRect(x: 0, y: 0, width: 600, height: 500))
        root.addSubview(transcript)
        let document = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 1_000))
        transcript.documentView = document
        let table = LinkedText.TextView(frame: NSRect(x: 30, y: 30, width: 300, height: 100))
        table.isEditable = false
        table.update(MarkdownText.render(MarkdownDocument.parse("| A | B |\n| --- | --- |\n| one | two |")))
        document.addSubview(table)
        let horizontal = HorizontalContentScrollView(frame: NSRect(x: 30, y: 200, width: 300, height: 100))
        horizontal.hasHorizontalScroller = true
        horizontal.documentView = NSView(frame: NSRect(x: 0, y: 0, width: 1_000, height: 100))
        document.addSubview(horizontal)
        root.layoutSubtreeIfNeeded()
        defer { window.contentView = nil }
        let point = table.convert(NSPoint(x: 15, y: 15), to: nil)
        let selection = NSRange(location: 0, length: 1)
        table.setSelectedRange(selection)
        // Full-height text passes every original event onward, without choosing
        // or retaining an axis, including zero-delta end and momentum events.
        for (x, y, phase, momentum) in [
            (1.0, -20.0, NSEvent.Phase.began, NSEvent.Phase()),
            (20.0, -1.0, .changed, []),
            (0.0, 0.0, .ended, []),
            (0.0, -5.0, [], .began),
            (0.0, 0.0, [], .ended)
        ] {
            let event = WheelEvent(window: window, point: point, x: x, y: y,
                                   phase: phase, momentum: momentum)
            table.scrollWheel(with: event)
            try expect(transcript.lastEvent === event)
        }
        try expect(transcript.events == 5)
        try expect(table.selectedRange() == selection && table.isSelectable)

        // The same behavior applies inside a horizontal-only content surface.
        let text = LinkedText.TextView(frame: NSRect(x: 0, y: 0, width: 1_000, height: 100))
        text.isEditable = false
        text.isSelectable = true
        horizontal.documentView = text
        let vertical = WheelEvent(window: window, point: point, x: 0, y: -20)
        text.scrollWheel(with: vertical)
        try expect(transcript.events == 6 && transcript.lastEvent === vertical)
        let sideways = NSEvent(cgEvent: CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                               wheelCount: 2, wheel1: 0, wheel2: -20, wheel3: 0)!)!
        text.scrollWheel(with: sideways)
        try expect(transcript.events == 6)

        // A vertical gesture stays with the transcript even when later deltas
        // become predominantly horizontal, including its momentum tail.
        for (x, y, phase, momentum) in [
            (1.0, -20.0, NSEvent.Phase.began, NSEvent.Phase()),
            (20.0, -1.0, .changed, []),
            (0.0, 0.0, .ended, []),
            (10.0, -1.0, [], .began),
            (0.0, 0.0, [], .ended)
        ] {
            let event = WheelEvent(window: window, point: point, x: x, y: y,
                                   phase: phase, momentum: momentum)
            text.scrollWheel(with: event)
            try expect(transcript.lastEvent === event)
        }
        try expect(transcript.events == 11)
        try gestureAxisStaysLocked()
        try selectionScrollingStaysOnItsSurface(window: window)
    }

    private func selectionScrollingStaysOnItsSurface(window: NSWindow) throws {
        let outer = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 500))
        let clip = AutoscrollRecorder(frame: outer.bounds)
        outer.contentView = clip
        let document = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 1_000))
        outer.documentView = document
        window.contentView = outer
        let horizontal = HorizontalContentScrollView(frame: NSRect(x: 50, y: 100, width: 300, height: 100))
        document.addSubview(horizontal)
        let text = LinkedText.TextView(frame: NSRect(x: 0, y: 0, width: 1_000, height: 150))
        text.isEditable = false
        horizontal.documentView = text
        outer.layoutSubtreeIfNeeded()

        // Even a temporarily oversized document cannot scroll vertically. Its
        // horizontal offset remains available to selection and wheel scrolling.
        horizontal.contentView.scroll(to: NSPoint(x: 80, y: 20))
        try expect(horizontal.contentView.bounds.minY == 0)
        try expect(horizontal.contentView.bounds.minX == 80)
        let rightEdge = horizontal.contentView.convert(NSPoint(
            x: horizontal.contentView.bounds.maxX + 10,
            y: horizontal.contentView.bounds.midY), to: nil)
        _ = text.autoscroll(with: WheelEvent(window: window, point: rightEdge, x: 0, y: 0))
        try expect(horizontal.contentView.bounds.minX > 80)
        try expect(clip.events == 0)

        // Leaving the diff vertically while still inside the transcript must not
        // start the transcript's repeated selection autoscroll.
        let inside = clip.convert(NSPoint(x: clip.bounds.midX, y: clip.bounds.midY), to: nil)
        let event = WheelEvent(window: window, point: inside, x: 0, y: 0)
        _ = text.autoscroll(with: event)
        try expect(clip.events == 0)
        try expect(horizontal.contentView.bounds.minY == 0)

        for y in [clip.bounds.minY - 10, clip.bounds.maxY + 10] {
            let outside = clip.convert(NSPoint(x: clip.bounds.midX, y: y), to: nil)
            _ = text.autoscroll(with: WheelEvent(window: window, point: outside, x: 0, y: 0))
        }
        try expect(clip.events == 2)

        clip.scroll(to: NSPoint(x: 0, y: 200))
        clip.useNativeAutoscroll = true
        let previousY = clip.bounds.minY
        let outside = clip.convert(NSPoint(x: clip.bounds.midX, y: clip.bounds.minY - 20), to: nil)
        _ = text.autoscroll(with: WheelEvent(window: window, point: outside, x: 0, y: 0))
        try expect(clip.bounds.minY != previousY)
        try expect(horizontal.contentView.bounds.minY == 0)
    }

    private final class AutoscrollRecorder: NSClipView {
        var events = 0
        var useNativeAutoscroll = false
        override func autoscroll(with event: NSEvent) -> Bool {
            events += 1
            return useNativeAutoscroll ? super.autoscroll(with: event) : true
        }
    }

    private func gestureAxisStaysLocked() throws {
        var routing = ScrollGestureAxis()
        try expect(routing.route(x: 0, y: 0, phase: .began, momentum: []) == nil)
        try expect(routing.route(x: 20, y: 1, phase: .changed, momentum: []) == .horizontal)
        try expect(routing.route(x: 1, y: 20, phase: .changed, momentum: []) == .horizontal)
        try expect(routing.route(x: 0, y: 0, phase: .ended, momentum: []) == .horizontal)
        try expect(routing.route(x: 1, y: 20, phase: [], momentum: .began) == .horizontal)
        try expect(routing.route(x: 0, y: 0, phase: [], momentum: .ended) == .horizontal)
        try expect(routing.route(x: 1, y: 20, phase: .began, momentum: []) == .vertical)
        try expect(routing.route(x: 20, y: 1, phase: .changed, momentum: []) == .vertical)
        try expect(routing.route(x: 0, y: 0, phase: .cancelled, momentum: []) == .vertical)
        try expect(routing.route(x: 20, y: 1, phase: .began, momentum: []) == .horizontal)
        // A fresh touch also interrupts a previous gesture without momentum.
        try expect(routing.route(x: 0, y: 0, phase: .ended, momentum: []) == .horizontal)
        try expect(routing.route(x: 1, y: 20, phase: .began, momentum: []) == .vertical)
        // Ordinary mouse wheels have no gesture phases and must not get stuck.
        try expect(routing.route(x: 20, y: 0, phase: [], momentum: []) == .horizontal)
        try expect(routing.route(x: 0, y: 20, phase: [], momentum: []) == .vertical)
    }

    private final class ScrollRecorder: NSScrollView {
        var events = 0
        var lastEvent: NSEvent?
        override func scrollWheel(with event: NSEvent) { events += 1; lastEvent = event }
    }

    private final class WheelEvent: NSEvent {
        private let targetWindow: NSWindow
        private let point: NSPoint
        private let x: CGFloat
        private let y: CGFloat
        private let eventPhase: NSEvent.Phase
        private let momentum: NSEvent.Phase

        init(window: NSWindow, point: NSPoint, x: CGFloat, y: CGFloat,
             phase: NSEvent.Phase = [], momentum: NSEvent.Phase = []) {
            targetWindow = window; self.point = point; self.x = x; self.y = y
            eventPhase = phase; self.momentum = momentum
            super.init()
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override var window: NSWindow? { targetWindow }
        override var locationInWindow: NSPoint { point }
        override var scrollingDeltaX: CGFloat { x }
        override var scrollingDeltaY: CGFloat { y }
        override var phase: NSEvent.Phase { eventPhase }
        override var momentumPhase: NSEvent.Phase { momentum }
    }
}
