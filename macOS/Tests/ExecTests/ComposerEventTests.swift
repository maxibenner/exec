import AppKit
import SwiftUI

/// Run only with --composer-events: NSApplication.run(), not merely the async
/// test runner, must dequeue these events. Direct editor.mouseDown calls miss
/// NSWindow making the editor first responder BEFORE dispatching mouseDown.
@MainActor
struct ComposerEventTests {
    private static let draft = (1...40).map {
        "Line \($0): " + String(repeating: "wrapped composer text ", count: 8)
    }.joined(separator: "\n")

    @MainActor @Observable final class Model {
        var focused = false
        var mounted = true
        var identity = 0
        var focusRequest: Int?
        var panel: ChatPanel
        init(panel: ChatPanel) { self.panel = panel }
    }

    private struct Host: View {
        @Bindable var model: Model
        let presentation: TranscriptState
        var body: some View {
            if model.mounted {
                ConversationView(panel: model.panel, presentation: presentation,
                                 focused: $model.focused, composerFocusRequest: model.focusRequest)
                    .id(model.identity)
            }
        }
    }

    private static func describe(_ object: AnyObject?) -> String {
        guard let object else { return "nil" }
        return "\(type(of: object))@\(ObjectIdentifier(object))"
    }

    private final class EventWindow: NSWindow {
        var postedEventNumbers = Set<Int>()
        var deliveredDowns = 0
        var lastMouseDown = "none"
        var postedMoveNumber: Int?

        override func sendEvent(_ event: NSEvent) {
            guard event.type == .leftMouseDown else {
                super.sendEvent(event)
                if event.type == .mouseMoved, event.eventNumber < 0 { postedMoveNumber = event.eventNumber }
                return
            }
            // Count our queued events, not unrelated desktop clicks received while
            // an asynchronous check is settling. Duplicate fixture events still fail.
            if postedEventNumbers.contains(event.eventNumber) { deliveredDowns += 1 }
            let before = "active=\(NSApp.isActive), key=\(isKeyWindow), responder=\(describe(firstResponder))"
            let hit = describe(contentView?.hitTest(event.locationInWindow))
            super.sendEvent(event)
            lastMouseDown = "#\(deliveredDowns) at \(event.locationInWindow), hit=\(hit); before: \(before); after: active=\(NSApp.isActive), key=\(isKeyWindow), responder=\(describe(firstResponder))"
        }
    }

    @MainActor private struct Position {
        let selection: NSRange
        let origin: NSPoint
        init(_ view: ComposerTextInput.EditorScrollView) {
            selection = view.editor.selectedRange()
            origin = view.contentView.bounds.origin
        }
        func check(_ view: ComposerTextInput.EditorScrollView, _ context: String) throws {
            guard view.editor.selectedRange() == selection, view.contentView.bounds.origin == origin else {
                throw CheckFailure(description: "\(context): expected selection \(selection), scroll \(origin); got \(view.editor.selectedRange()), \(view.contentView.bounds.origin)")
            }
        }
    }

    @MainActor private final class Harness {
        let transport = FakeAgentTransport()
        let suite = "ComposerEventTests.\(UUID().uuidString)"
        let preferences: UserDefaults
        let provider: AgentAccounts
        let library: ChatLibrary
        let model: Model
        let presentation = TranscriptState()
        let host: NSHostingView<Host>
        let window: EventWindow
        let other = NSTextField(string: "Real blur target")
        private var eventNumber = 0

        init(models: [ChatModel] = [], operation: String = "completed") throws {
            preferences = UserDefaults(suiteName: suite)!
            if !models.isEmpty {
                preferences.set(try JSONEncoder().encode(models), forKey: "chat.modelCatalog")
            }
            provider = AgentAccounts(api: AgentAPI(transport: transport))
            library = ChatLibrary(provider: provider, preferences: preferences)
            let panel = ChatPanel(library: library, conversation: library.current)
            try panel.current.apply(AgentIntegrationTests.fixture(state: operation, result: true).decoded(AgentSnapshot.self))
            panel.draft = ComposerEventTests.draft
            model = Model(panel: panel)
            host = NSHostingView(rootView: Host(model: model, presentation: presentation))
            window = EventWindow(contentRect: NSRect(x: 100, y: 100, width: 640, height: 650),
                                 styleMask: [.titled], backing: .buffered, defer: false)
            window.title = "Composer event regression checks"
            let root = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 650))
            host.frame = NSRect(x: 0, y: 0, width: 640, height: 550)
            root.addSubview(host)
            other.frame = NSRect(x: 30, y: 600, width: 250, height: 24)
            root.addSubview(other)
            window.contentView = root
            // AppKit may refuse activation when every window is offscreen.
            // Native-event checks need a real key window, not just a responder.
            window.center()
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }

        func close() {
            window.orderOut(nil)
            window.contentView = nil
            library.current.closePresentation()
            model.panel.current.closePresentation()
            preferences.removePersistentDomain(forName: suite)
        }

        func settle() async throws {
            // Let posted events, SwiftUI binding updates and deferred layout/focus
            // complete on the running application loop (including a second turn).
            for _ in 0..<2 {
                try await Task.sleep(for: .milliseconds(80))
                host.layoutSubtreeIfNeeded()
            }
        }

        func findEditor(_ root: NSView) -> ComposerTextInput.EditorScrollView? {
            findSubview(ComposerTextInput.EditorScrollView.self, in: root)
        }

        private func findSubview<V: NSView>(_ type: V.Type, in root: NSView) -> V? {
            (root as? V) ?? root.subviews.lazy.compactMap { self.findSubview(type, in: $0) }.first
        }

        func diagnostics(_ view: ComposerTextInput.EditorScrollView? = nil) -> String {
            let view = view ?? findEditor(host)
            let editorState = view.map {
                "editor=\(describe($0.editor)), window=\(describe($0.window)), editable=\($0.editor.isEditable), pendingFocus=\($0.pendingFocus), position=\($0.editor.hasEditingPosition), selection=\($0.editor.selectedRange()), viewport=\($0.contentView.bounds), textUTF16=\($0.editor.string.utf16.count), matchesDraft=\($0.editor.string == model.panel.draft)"
            } ?? "editor=nil"
            return "app: running=\(NSApp.isRunning), active=\(NSApp.isActive), policy=\(NSApp.activationPolicy().rawValue), keyWindow=\(describe(NSApp.keyWindow)); fixture: window=\(describe(window)), key=\(window.isKeyWindow), visible=\(window.isVisible), responder=\(describe(window.firstResponder)); \(editorState); model: focused=\(model.focused), mounted=\(model.mounted), identity=\(model.identity), request=\(String(describing: model.focusRequest)), draftUTF16=\(model.panel.draft.utf16.count); last mouseDown: \(window.lastMouseDown)"
        }

        func check(_ condition: Bool, _ context: String, view: ComposerTextInput.EditorScrollView? = nil) throws {
            guard condition else { throw CheckFailure(description: "\(context)\n\(diagnostics(view))") }
        }

        func editor() throws -> ComposerTextInput.EditorScrollView {
            guard let view = findEditor(host) else {
                throw CheckFailure(description: "ConversationView composer not mounted\n\(diagnostics())")
            }
            try check(view.editor.isEditable, "Composer is not editable", view: view)
            return view
        }

        private func requireActiveWindow() async throws {
            guard !NSApp.isActive || !window.isKeyWindow else { return }
            // Posting directly to NSApp bypasses the Window Server's activation
            // click. Another app may have become active during an awaited layout.
            // Restore that precondition, without assigning the editor's responder.
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            for _ in 0..<100 {
                if NSApp.isActive && window.isKeyWindow { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            try check(false, "Fixture did not acquire its active key window")
        }

        func click(_ point: NSPoint, flags: NSEvent.ModifierFlags = []) async throws {
            try await requireActiveWindow()
            let before = window.deliveredDowns
            eventNumber += 1
            // Window Server event numbers are nonnegative; reserve negatives for
            // this harness so real input cannot satisfy the delivery assertion.
            window.postedEventNumbers.insert(-eventNumber)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: -eventNumber, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)
                else { throw CheckFailure(description: "Could not construct mouse event\n\(diagnostics())") }
                NSApp.postEvent(event, atStart: false)
            }
            try await settle()
            try check(window.deliveredDowns == before + 1,
                      "Click #\(eventNumber) at \(point): expected one delivered mouseDown, got \(window.deliveredDowns - before)")
        }

        func clickEditor(_ view: ComposerTextInput.EditorScrollView, flags: NSEvent.ModifierFlags = []) async throws {
            let point = view.contentView.convert(NSPoint(x: 75, y: view.contentView.bounds.minY + 30), to: nil)
            // Verify the actual hit target, not only that our window saw an event.
            let hit = window.contentView?.hitTest(point)
            try check(hit === view.editor, "Editor click hit \(describe(hit)) at \(point)", view: view)
            let before = diagnostics(view)
            try await click(point, flags: flags)
            try check(window.firstResponder === view.editor,
                      "Editor click #\(eventNumber) did not focus editor; before click: \(before)", view: view)
            try check(model.focused, "Editor click #\(eventNumber) did not update focus binding", view: view)
        }

        func drag(from start: NSPoint, to end: NSPoint) async throws {
            try await requireActiveWindow()
            eventNumber += 1
            let before = window.deliveredDowns
            window.postedEventNumbers.insert(-eventNumber)
            for (type, point) in [(NSEvent.EventType.leftMouseDown, start), (.leftMouseDragged, end), (.leftMouseUp, end)] {
                let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: -eventNumber, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)!
                NSApp.postEvent(event, atStart: false)
            }
            try await settle()
            try check(window.deliveredDowns == before + 1, "Drag did not deliver exactly one mouseDown")
        }

        func type(_ character: String, keyCode: UInt16, inPicker: Bool = false,
                  flags: NSEvent.ModifierFlags = []) async throws {
            if inPicker { try requireOpenPicker() }
            else { try await requireActiveWindow() }
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, characters: character, charactersIgnoringModifiers: character,
                    isARepeat: false, keyCode: keyCode)!
                NSApp.postEvent(event, atStart: false)
            }
            try await settle()
        }

        func composerFrames(for view: ComposerTextInput.EditorScrollView) -> (editor: CGRect, footer: CGRect, rowY: CGFloat) {
            let editor = view.convert(view.bounds, to: nil)
            let font = NSFont.preferredFont(forTextStyle: .caption1)
            let lineHeight = ceil(font.ascender - font.descender + font.leading)
            // The labels follow the 8 pt editor padding and the 10 pt gap. The
            // footer starts 3 pt above the labels and includes 12 pt outer padding.
            let rowTop = editor.minY - 18
            let footer = CGRect(x: editor.minX - 12, y: rowTop - lineHeight - 12,
                                width: editor.width + 24, height: lineHeight + 15)
            return (editor, footer, rowTop - lineHeight / 2)
        }

        var footerBounds: CGRect? { findEditor(host).map { composerFrames(for: $0).footer } }

        func clickFooter(_ title: String, after preceding: [String] = []) async throws {
            let frames = composerFrames(for: try editor())
            // The fixture is wide enough that none of the caption labels truncate.
            let font = NSFont.preferredFont(forTextStyle: .caption1)
            func width(_ text: String) -> CGFloat { text.size(withAttributes: [.font: font]).width }
            let offset = preceding.reduce(0) { $0 + width($1) + 6 }
            try await click(NSPoint(x: frames.editor.minX + offset + width(title) / 2, y: frames.rowY))
        }

        private func requireOpenPicker() throws {
            let view = try editor()
            try check(NSApp.isActive && window.isKeyWindow && paletteView != nil && window.firstResponder === view.editor,
                      "Expected an open picker in the active editor window (mounted=\(paletteView != nil))", view: view)
        }

        func openFooterPicker(_ title: String, after preceding: [String] = []) async throws {
            try await clickFooter(title, after: preceding)
            try requireOpenPicker()
        }

        private var paletteView: ComposerPalettePointer.TrackingView? {
            guard let view = findSubview(ComposerPalettePointer.TrackingView.self, in: host),
                  view.window != nil, !view.isHiddenOrHasHiddenAncestor else { return nil }
            return view
        }

        var paletteFrame: CGRect? { paletteView.map { $0.convert($0.bounds, to: nil) } }
        var paletteOptionIDs: Set<String> { paletteView.map { Set($0.rows.keys) } ?? [] }

        func palettePoint(_ id: String) throws -> NSPoint {
            guard let view = paletteView, let row = view.rows[id], !row.isEmpty else {
                throw CheckFailure(description: "Expected option \(id) to be visible")
            }
            return view.convert(NSPoint(x: row.midX, y: row.midY), to: nil)
        }

        func movePointer(to point: NSPoint) async throws {
            try await requireActiveWindow()
            window.acceptsMouseMovedEvents = true
            eventNumber += 1
            let event = NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: -eventNumber, clickCount: 0, pressure: 0)!
            // Posted moves exercise row highlighting, not the Window Server's cursor hit test.
            NSApp.postEvent(event, atStart: false)
            try await settle()
            try check(window.postedMoveNumber == event.eventNumber, "Pointer move #\(eventNumber) at \(point) was not delivered")
        }

        func blur() async throws {
            try await click(other.convert(NSPoint(x: 40, y: 12), to: nil))
            try check(other.currentEditor() != nil, "Blur click did not start field editing")
            try check(window.firstResponder === other.currentEditor(), "Blur click did not focus field editor")
            try check(!model.focused, "Blur click did not clear focus binding")
        }

        func scroll(_ view: ComposerTextInput.EditorScrollView, to y: CGFloat) async throws {
            view.contentView.scroll(to: NSPoint(x: 0, y: y))
            view.reflectScrolledClipView(view.contentView)
            try await settle()
        }

        func prepare() async throws -> (ComposerTextInput.EditorScrollView, CGFloat) {
            try await settle()
            let view = try editor()
            try await clickEditor(view)
            view.editor.setSelectedRange(NSRange(location: view.editor.string.utf16.count, length: 0))
            view.editor.scrollRangeToVisible(view.editor.selectedRange())
            try await settle()
            let bottom = view.contentView.bounds.minY
            try expect(bottom > view.contentView.bounds.height * 4)
            return (view, bottom)
        }

        func unmount() async throws {
            model.mounted = false
            try await settle()
            try expect(findEditor(host) == nil)
        }

        func mount(replacing old: ComposerTextInput.EditorScrollView) async throws -> ComposerTextInput.EditorScrollView {
            model.mounted = true
            try await settle()
            let replacement = try editor()
            try expect(replacement !== old && replacement.editor !== old.editor)
            try expect(old.window == nil)
            return replacement
        }

        func checkNoRequests() async throws {
            let requests = await transport.requests
            guard requests.isEmpty else {
                throw CheckFailure(description: "Composer UI made unexpected transport requests: \(requests.map { $0.method + " " + $0.path })")
            }
        }
    }

    private func checkPassiveFooterClicks(in h: Harness) async throws {
        try await h.settle()
        let editor = try h.editor()
        let frames = h.composerFrames(for: editor)
        let footer = frames.footer
        try await h.blur()
        // Cover the gap between controls, the context label, and the padded edges.
        let passivePoints = [NSPoint(x: footer.midX, y: frames.rowY),
                             NSPoint(x: footer.maxX - 42, y: frames.rowY),
                             NSPoint(x: footer.minX + 6, y: frames.rowY),
                             NSPoint(x: footer.midX, y: footer.minY + 4),
                             NSPoint(x: footer.midX, y: footer.maxY - 1)]
        for point in passivePoints {
            try await h.click(point)
            try h.check(!h.model.focused && h.window.firstResponder !== editor.editor,
                        "Passive footer click at \(point) focused the editor", view: editor)
        }

        for point in [NSPoint(x: footer.midX, y: frames.editor.maxY + 16),
                      NSPoint(x: footer.minX + 6, y: frames.editor.midY),
                      NSPoint(x: footer.maxX - 6, y: frames.editor.midY),
                      NSPoint(x: footer.midX, y: frames.editor.minY - 4),
                      NSPoint(x: footer.midX, y: footer.maxY + 2)] {
            try await h.click(point)
            try h.check(h.model.focused && h.window.firstResponder === editor.editor,
                        "Composer background click at \(point) did not focus the editor", view: editor)
            try await h.blur()
        }
        try await h.clickEditor(editor)
        let position = Position(editor)
        try await h.click(passivePoints[0])
        try h.check(h.model.focused && h.window.firstResponder === editor.editor,
                    "Clicking a passive part of the footer interrupted editing", view: editor)
        try position.check(editor, "Passive footer click")
        try await h.checkNoRequests()
    }

    func chooseModelPromptOpensPickerAndPreservesDraft() async throws {
        let model = ChatModel(id: "openai/test", name: "OpenAI Test")
        let h = try Harness(models: [model])
        defer { h.close() }
        let panel = h.model.panel
        let draft = "Keep this unsent draft."
        guard case .object(var snapshot) = try AgentIntegrationTests.fixture(state: "completed", result: true) else {
            throw CheckFailure(description: "Expected a session snapshot")
        }
        snapshot["model"] = .string("exec-unconfigured/")
        try panel.current.apply(AgentJSON.object(snapshot).decoded(AgentSnapshot.self))
        panel.current.didCheckpoint = nil
        panel.draft = draft
        try await h.settle()
        try h.check(panel.modelPickerPrompt == "Connect a provider in settings", "Missing provider should show setup guidance")
        try await h.clickFooter("Connect a provider in settings")
        try h.check(panel.library.settingsTab == .accounts && panel.draft == draft, "Provider shortcut should select Providers without changing the draft")
        try h.check(h.paletteFrame == nil, "Do not open the picker for cached models without a connected provider")

        try await h.transport.reply("/v1/providers", .array([.object([
            "id": .string("openai"), "name": .string("OpenAI"), "connected": .bool(true)
        ])]))
        try await h.provider.refreshConnections()
        let path = AgentAPI.path(AgentIntegrationTests.conversationID)
        snapshot["model"] = .string(model.id)
        try await h.transport.reply(path + "/model", .object(snapshot))
        try await h.transport.reply(path, .object(snapshot))
        try await h.settle()
        try h.check(panel.modelPickerPrompt == "Choose model" && !panel.canSend, "Unconfigured chat should ask for a model")
        try await h.openFooterPicker("Choose model")
        try h.check(h.paletteOptionIDs == [model.id] && panel.current.selectedModel == "exec-unconfigured/" && panel.draft == draft,
                    "Clicking Choose model should open the model picker without changing the model or draft")
        try await h.click(h.palettePoint(model.id))
        await panel.current.waitForPendingSave()
        let writes = await h.transport.requests.filter { $0.method == "PUT" && $0.path == path + "/model" }
        try h.check(writes.count == 1 && panel.selectedModel == model.id && panel.canSend &&
                    panel.draft == draft && h.paletteFrame == nil,
                    "Selecting a model should save it, preserve the draft, and close the picker")
    }

    func footerPickersAndSlashCommandsShareMouseAndKeyboardSelection() async throws {
        let efforts = [ChatEffort(id: "low", name: "Low"), ChatEffort(id: "medium", name: "Medium"),
                       ChatEffort(id: "high", name: "High"), ChatEffort(id: "max", name: "Max")]
        let models = (1...8).map { ChatModel(id: "deepseek/test-\($0)", name: "Model \($0)", efforts: efforts, defaultEffort: "medium") }
            + [ChatModel(id: "deepseek/test", name: "Active model", efforts: efforts, defaultEffort: "medium")]
        let h = try Harness(models: models, operation: "running")
        defer { h.close() }
        try await checkPassiveFooterClicks(in: h)
        try await h.transport.reply("/v1/providers", .array([.object(["id": .string("deepseek"),
            "name": .string("Synthetic provider"), "connected": .bool(true)])]))
        try await h.provider.refreshConnections()
        let panel = h.model.panel
        let draft = "Keep my draft\nExactly as written."
        panel.draft = draft
        try await h.settle()

        // Auto uses the mode mutation directly, without touching the draft or opening a page.
        let snapshot = try AgentIntegrationTests.fixture(state: "running", result: true)
        guard case .object(var enabled) = snapshot, case .object(var config) = enabled["configuration"],
              case .object(var settings) = config["settings"] else { throw CheckFailure(description: "Expected fixture settings") }
        settings["autoApprove"] = .bool(true)
        config["settings"] = .object(settings)
        enabled["configuration"] = .object(config)
        let path = AgentAPI.path(AgentIntegrationTests.conversationID)
        try await h.blur()
        let footerBounds = h.footerBounds
        try await h.transport.reply(path, .object(enabled))
        try await h.clickFooter("Auto off", after: ["Active model", "Medium"])
        await panel.current.waitForPendingSave()
        try h.check(panel.autoApproveTools && panel.draft == draft && !h.model.focused && h.paletteFrame == nil,
                    "Auto should turn on without opening the palette or replacing the draft")
        try h.check(h.footerBounds == footerBounds, "The system-arrow region must not change when Auto turns on")
        try await h.transport.reply(path, snapshot)
        try await h.clickFooter("Auto on", after: ["Active model", "Medium"])
        await panel.current.waitForPendingSave()
        try h.check(!panel.autoApproveTools && panel.draft == draft && h.paletteFrame == nil, "Auto should toggle back off")
        try h.check(h.footerBounds == footerBounds, "The system-arrow region must not change when Auto turns off")

        // Open from a genuinely unfocused editor and press Return on the active model, which starts offscreen.
        try await h.openFooterPicker("Active model")
        let modelIDs = h.paletteOptionIDs
        try h.check(modelIDs == Set(models.map(\.id)), "Expected only catalog models, got \(modelIDs.sorted())")
        try await h.type("\r", keyCode: 36, inPicker: true)
        try h.check(h.paletteFrame == nil && panel.selectedModel == "deepseek/test" && panel.draft == draft && h.model.focused,
                    "The picker must start on the active model and preserve the draft")
        try await h.openFooterPicker("Active model")
        try await h.click(NSPoint(x: 4, y: h.palettePoint("deepseek/test").y))
        try h.check(h.paletteFrame == nil && panel.selectedModel == "deepseek/test" && panel.draft == draft && h.model.focused,
                    "Clicking outside should close the palette without selecting an option or blurring the editor")
        try await h.openFooterPicker("Active model")
        try await h.click(h.palettePoint("deepseek/test-8"))
        try h.check(h.paletteFrame == nil && panel.selectedModel == "deepseek/test-8" && panel.draft == draft,
                    "A mouse click must select the scrolled option, close the palette, and preserve the draft")

        try await h.openFooterPicker("Medium", after: ["Model 8"])
        try h.check(h.paletteOptionIDs == Set(efforts.map(\.id)), "Live reasoning choices must not expose a generic Default")
        try await h.type("\r", keyCode: 36, inPicker: true)
        try h.check(h.paletteFrame == nil && panel.selectedEffort == "medium" && panel.draft == draft,
                    "The model's concrete default should be highlighted when there is no override")

        // Up from Max selects High, distinct from the initial selection (Medium),
        // hover alone (Max), and Up without the hover (Low).
        try await h.openFooterPicker("Medium", after: ["Model 8"])
        let maxRow = try h.palettePoint("max")
        try await h.movePointer(to: maxRow)
        try await h.movePointer(to: NSPoint(x: 4, y: maxRow.y))
        try await h.type(String(UnicodeScalar(NSUpArrowFunctionKey)!), keyCode: 126,
                         inPicker: true, flags: [.function, .numericPad])
        try h.check(panel.draft == draft, "Navigating picker rows must not edit the draft")
        try await h.type("\r", keyCode: 36, inPicker: true)
        try h.check(h.paletteFrame == nil && panel.selectedEffort == "high" && panel.draft == draft,
                    "Up should resume from the last hovered row even after the pointer leaves; got \(panel.selectedEffort ?? "nil")")

        panel.draft = "/reasoning"
        try await h.settle()
        try await h.type("\r", keyCode: 36, inPicker: true)
        try h.check(panel.selectedEffort == "high" && panel.draft.isEmpty,
                    "A typed command should start on the active effort and consume the command")

        panel.draft = "/reasoning"
        try await h.settle()
        try await h.click(h.palettePoint("medium"))
        try h.check(h.paletteFrame == nil && panel.selectedEffort == "medium" && panel.draft.isEmpty,
                    "A slash-menu option should remain clickable with pointer tracking active")

        guard let transcript = h.presentation.scrollView,
              transcript.cursorExclusionsInWindow.count == 1,
              let compact = transcript.cursorExclusionsInWindow.first else {
            throw CheckFailure(description: "Expected a cursor exclusion for the composer only")
        }
        panel.draft = "First line\nSecond line\nThird line\nFourth line"
        try await h.settle()
        guard transcript.cursorExclusionsInWindow.count == 1,
              let grown = transcript.cursorExclusionsInWindow.first else {
            throw CheckFailure(description: "Expected a cursor exclusion for the expanded composer")
        }
        try h.check(abs(grown.minY - compact.minY) < 1 && grown.maxY > compact.maxY + 30,
                    "The composer cursor exclusion should grow upward with multiline text")

        let unmatched = "/reasoning no matching fixture effort"
        panel.draft = unmatched
        try await h.settle()
        guard let menu = h.paletteFrame, h.paletteOptionIDs.isEmpty else {
            throw CheckFailure(description: "Expected a menu with no matching rows")
        }
        let menuPoint = NSPoint(x: menu.midX, y: menu.midY)
        try h.check(transcript.cursorExclusionsInWindow.count == 2 &&
                    transcript.cursorExclusionsInWindow.contains { $0.contains(menuPoint) },
                    "Opening the menu should exclude transcript cursors beneath it without a mouse move")
        let responder = h.window.firstResponder
        for y in [menu.midY, menu.maxY - 3] {
            try await h.click(NSPoint(x: menu.midX, y: y))
            try h.check(h.paletteFrame == menu && h.model.focused && h.window.firstResponder === responder && panel.draft == unmatched,
                        "Blank menu space must not click through, dismiss, or change the draft")
        }
        try await h.type("\u{1B}", keyCode: 53, inPicker: true)
        try h.check(h.paletteFrame == nil && transcript.cursorExclusionsInWindow == [compact],
                    "Closing the menu by keyboard should restore the transcript's cursor region without a mouse move")
    }

    func survivingEditorResumesAfterTemporaryReplacement() async throws {
        for updateBeforeDetach in [false, true] {
            let h = try Harness()
            defer { h.close() }
            let (view, _) = try await h.prepare()
            let session = ObjectIdentifier(h.model.panel.current)
            let state = h.presentation.composerEditingState
            let draft = ComposerDraft(h.model.panel.draft)
            // Navigation can disable the current editor while SwiftUI briefly mounts
            // another representable for the same presentation, then keeps the first.
            view.update(draft: draft, session: session, request: nil, enabled: false,
                        focused: true, editingState: state)
            let temporary = ComposerTextInput.EditorScrollView()
            temporary.update(draft: draft, session: session, request: nil, enabled: false,
                             focused: false, editingState: state)
            if updateBeforeDetach {
                h.model.focusRequest = 1
                try await h.settle()
            }
            ComposerTextInput.dismantleNSView(temporary, coordinator: ())
            if !updateBeforeDetach { h.model.focusRequest = 1 }
            try await h.settle()
            // A highlighted border and first-responder identity alone are not proof
            // of an editable native text view. Click and deliver actual key events.
            try await h.clickEditor(view)
            try h.check(view.editor.isEditable && view.editor.isSelectable && view.editor.shouldDrawInsertionPoint,
                        "Surviving composer remained disabled after its replacement was dismantled (updateBeforeDetach=\(updateBeforeDetach))", view: view)
            let before = h.model.panel.draft
            try await h.type("a", keyCode: 0)
            try h.check(h.model.panel.draft.utf16.count == before.utf16.count + 1,
                        "Surviving composer did not accept native keyboard input", view: view)
            try await h.checkNoRequests()
        }
    }

    func realBlurAndRefocusPreserveSelectionAndViewport() async throws {
        let h = try Harness()
        defer { h.close() }
        let (view, bottom) = try await h.prepare()
        let end = view.editor.string.utf16.count
        for (name, y, selection) in [
            ("bottom/caret elsewhere", bottom, NSRange(location: 12, length: 0)),
            ("manual-mid/caret elsewhere", bottom / 2, NSRange(location: end - 6, length: 0)),
            ("manual-mid/nonempty selection", bottom / 2, NSRange(location: end - 30, length: 9))
        ] {
            view.editor.setSelectedRange(selection)
            try await h.scroll(view, to: y)
            let saved = Position(view)
            try await h.blur()
            try saved.check(view, "\(name) blur")
            try await h.clickEditor(view)
            try saved.check(view, "\(name) first refocus click")
            try expect(try h.editor() === view)
            // The suppression must be consumed by precisely that first event.
            try await h.clickEditor(view)
            try expect(view.editor.selectedRange().length == 0)
            try expect(view.editor.selectedRange() != saved.selection)
        }

        // Shift-click on refocus must extend the selection, not resume it.
        view.editor.setSelectedRange(NSRange(location: end - 6, length: 0))
        try await h.scroll(view, to: bottom / 2)
        try await h.blur()
        try await h.clickEditor(view, flags: [.shift])
        let extended = view.editor.selectedRange()
        try expect(extended.length > 0 && NSMaxRange(extended) == end - 6)

        // Explicit background focus and the keyboard-command focus request path
        // must preserve position too, without leaving a stale mouse suppression.
        for background in [true, false] {
            view.editor.setSelectedRange(NSRange(location: end - 25, length: 7))
            try await h.scroll(view, to: bottom / 2)
            let saved = Position(view)
            try await h.blur()
            if background {
                try await h.click(view.convert(NSPoint(x: -8, y: 30), to: nil))
            } else {
                h.model.focusRequest = (h.model.focusRequest ?? 0) + 1
                try await h.settle()
            }
            try h.check(h.window.firstResponder === view.editor && h.model.focused,
                        background ? "Composer background click did not focus editor" : "Composer focus request did not focus editor",
                        view: view)
            try saved.check(view, background ? "background focus" : "keyboard focus request")
            try await h.clickEditor(view)
            try expect(view.editor.selectedRange().length == 0 && view.editor.selectedRange() != saved.selection)
        }
        try await h.checkNoRequests()
    }

    func firstRefocusDragSelectsAndReplacesText() async throws {
        let h = try Harness()
        defer { h.close() }
        let (view, _) = try await h.prepare()
        try await h.blur()
        let start = NSPoint(x: 30, y: view.contentView.bounds.minY + 8)
        let end = NSPoint(x: 190, y: start.y)
        let startInWindow = view.editor.convert(start, to: nil)
        let endInWindow = view.editor.convert(end, to: nil)
        try h.check(h.window.contentView?.hitTest(startInWindow) === view.editor &&
                    h.window.contentView?.hitTest(endInWindow) === view.editor,
                    "Drag endpoints must hit the visible native editor", view: view)
        let first = view.editor.characterIndexForInsertion(at: start)
        let last = view.editor.characterIndexForInsertion(at: end)
        let selection = NSRange(location: first, length: last - first)
        try expect(selection.length > 5)
        let before = h.model.panel.draft
        try await h.drag(from: startInWindow, to: endInWindow)
        try h.check(view.editor.selectedRange() == selection,
                    "First-refocus drag was swallowed: expected \(selection), got \(view.editor.selectedRange())", view: view)
        try await h.type("x", keyCode: 7)
        try h.check(h.model.panel.draft == (before as NSString).replacingCharacters(in: selection, with: "x"),
                    "Typing did not replace the first-refocus drag selection", view: view)
        try await h.checkNoRequests()
    }

    func remountRestoresSelectionAndViewportAfterLayout() async throws {
        let h = try Harness()
        defer { h.close() }
        var (view, bottom) = try await h.prepare()
        for (y, selection) in [
            (bottom, NSRange(location: 12, length: 0)),
            (bottom / 2, NSRange(location: view.editor.string.utf16.count - 30, length: 9))
        ] {
            view.editor.setSelectedRange(selection)
            try await h.scroll(view, to: y)
            let saved = Position(view)
            try await h.blur()
            try await h.unmount()
            view = try await h.mount(replacing: view)
            try expect(view.editor.string == Self.draft)
            try saved.check(view, "same-session same-width remount before focus")
            try await h.clickEditor(view)
            try saved.check(view, "same-session remount refocus")
        }

        // An identity replacement may mount the new editor before dismantling
        // the old one. Position must already be captured, not only saved on exit.
        let active = Position(view)
        h.model.identity += 1
        try await h.settle()
        let replacement = try h.editor()
        try expect(replacement !== view)
        try active.check(replacement, "focused atomic identity replacement")
        let retired = view
        view = replacement
        view.editor.setSelectedRange(NSRange(location: 25, length: 4))
        try await h.scroll(view, to: (bottom / 3).rounded(.down))
        let latest = Position(view)
        // Late callbacks from an outgoing editor must not replace the new
        // editor's snapshot, even though its draft and session still match.
        retired.editor.setSelectedRange(NSRange(location: 0, length: 0))
        retired.contentView.scroll(to: .zero)
        retired.capturePosition()
        h.model.identity += 1
        try await h.settle()
        view = try h.editor()
        try latest.check(view, "late retired-editor callbacks")

        // Width changes must restore the top *text*, not the old pixel offset or
        // the offscreen selection. Record the top line's character and its inset.
        let anchor = view.editor.characterIndexForInsertion(at: NSPoint(x: 0, y: view.contentView.bounds.minY + 1))
        let offset = try characterTop(anchor, in: view) - view.contentView.bounds.minY
        let saved = Position(view)
        try await h.blur()
        try await h.unmount()
        h.host.frame.size.width = 480
        view = try await h.mount(replacing: view)
        try expect(view.editor.string == Self.draft && view.editor.selectedRange() == saved.selection)
        let restoredOffset = try characterTop(anchor, in: view) - view.contentView.bounds.minY
        try expect(abs(restoredOffset - offset) <= 1)
        try expect(abs(view.contentView.bounds.minY - saved.origin.y) > 20)
        let resized = Position(view)
        try await h.clickEditor(view)
        try resized.check(view, "width-changing remount refocus")
        try await h.checkNoRequests()
    }

    private func characterTop(_ character: Int, in view: ComposerTextInput.EditorScrollView) throws -> CGFloat {
        guard let layout = view.editor.layoutManager, let container = view.editor.textContainer else {
            throw CheckFailure(description: "Composer has no text layout")
        }
        layout.ensureLayout(for: container)
        let glyph = layout.glyphIndexForCharacter(at: character)
        return layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY + view.editor.textContainerOrigin.y
    }

    func changedDraftAndSessionDoNotReuseSnapshot() async throws {
        let h = try Harness()
        defer { h.close() }
        var (view, bottom) = try await h.prepare()
        // Same-length replacement catches snapshots validated only by length.
        for replacement in ["", Self.draft.replacingOccurrences(of: "composer", with: "replaced")] {
            h.model.panel.draft = Self.draft
            try await h.settle()
            try await h.clickEditor(view)
            view.editor.setSelectedRange(NSRange(location: 100, length: 11))
            try await h.scroll(view, to: bottom / 2)
            try await h.blur()
            try await h.unmount()
            h.model.panel.draft = replacement
            view = try await h.mount(replacing: view)
            try expect(view.editor.string == replacement)
            try expect(view.editor.selectedRange() == NSRange(location: 0, length: 0))
            try expect(view.contentView.bounds.origin == .zero)
            if !replacement.isEmpty { try await h.clickEditor(view) }
        }

        h.model.panel.draft = Self.draft
        try await h.settle()
        view.editor.setSelectedRange(NSRange(location: 100, length: 11))
        try await h.scroll(view, to: bottom / 2)
        try await h.blur()
        try await h.unmount()
        // Reuse even the presentation state, but with a different conversation
        // and identical draft. Session identity must prevent a snapshot leak.
        let otherLibrary = ChatLibrary(provider: AgentAccounts(api: AgentAPI(transport: h.transport)), preferences: h.preferences)
        defer { otherLibrary.current.closePresentation() }
        guard case .object(var fixture) = try AgentIntegrationTests.fixture(state: "completed", result: true) else {
            throw CheckFailure(description: "Expected object fixture")
        }
        fixture["id"] = .string(UUID().uuidString)
        try otherLibrary.current.apply(AgentJSON.object(fixture).decoded(AgentSnapshot.self))
        let otherPanel = ChatPanel(library: otherLibrary, conversation: otherLibrary.current)
        otherPanel.draft = Self.draft
        h.model.panel = otherPanel
        view = try await h.mount(replacing: view)
        try expect(view.editor.string == Self.draft)
        try expect(view.editor.selectedRange() == NSRange(location: 0, length: 0))
        try expect(view.contentView.bounds.origin == .zero)
        try await h.checkNoRequests()
    }
}
