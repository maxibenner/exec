import AppKit
import CryptoKit
import ExecTranscript

private func unwrap<T>(_ value: T?, _ description: String) throws -> T {
    guard let value else { throw CheckFailure(description: description) }
    return value
}

private func expect(_ condition: @autoclosure () -> Bool, _ description: String) throws {
    guard condition() else { throw CheckFailure(description: description) }
}

@MainActor struct MarkdownImageTests {
    func nativeRowsReflowImagesWithoutSplittingText() async throws {
        _ = NSApplication.shared
        let assets = ConversationImages()
        let state = TranscriptState()
        let scroll = TranscriptScrollView(state: state, images: assets)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 470, height: 700),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = scroll
        defer { scroll.detach(); window.contentView = nil }
        let portrait = reference(width: 16, height: 32)
        let landscape = reference(width: 64, height: 32)
        let message = Message(role: .assistant, text: """
            Before [link](https://example.com)

            ```swift
            let answer = 42
            ```

            ![Portrait](asset:\(portrait.id)) ![Landscape](asset:\(landscape.id))

            | A | B |
            | - | - |
            | 1 | 2 |

            After
            """)
        scroll.update(messages: [message], jumpRequest: 0)
        scroll.layoutSubtreeIfNeeded()
        let view = try unwrap(textView(in: scroll), "Image replies should stay in one selectable native text view")
        let text = view.string as NSString
        let placeholder = text.range(of: "\u{fffc}")
        try expect(placeholder.location != NSNotFound && view.isSelectable)
        let selection = NSRange(location: 0, length: text.length)
        view.setSelectedRange(selection)
        try expect(view.string.contains("Before link") && view.string.contains("After"))
        let code = text.range(of: "let answer = 42")
        let table = text.range(of: "B", options: .backwards)
        try expect(code.location != NSNotFound && table.location != NSNotFound)
        try expect(view.textStorage?.attribute(MarkdownText.codeLanguage, at: code.location, effectiveRange: nil) as? String == "swift")
        let tableStyle = view.textStorage?.attribute(.paragraphStyle, at: table.location, effectiveRange: nil) as? NSParagraphStyle
        try expect(tableStyle?.textBlocks.contains(where: { $0 is NSTextTableBlock }) == true)
        let layout = try unwrap(view.layoutManager, "Missing native layout")
        let container = try unwrap(view.textContainer, "Missing native text container")
        func groupSize() -> CGSize {
            layout.ensureLayout(for: container)
            return layout.attachmentSize(forGlyphAt: layout.glyphIndexForCharacter(at: placeholder.location))
        }
        let wrappedHeight = MarkdownImageLayout.previewHeight * 2 + MarkdownImageLayout.spacing
        try expect(groupSize().height == wrappedHeight, "Unknown geometry should use the shared fallback ratio")
        let fallbackRowHeight = state.layout.heights[0]

        // Metadata alone brings the two real widths (80 + 8 + 320) onto one line.
        // It must invalidate both the painted native text and the virtual row height.
        assets.updateReferences([portrait, landscape])
        try await settle(scroll) { groupSize().height == 160 && state.layout.heights[0] < fallbackRowHeight }
        let wideHeight = state.layout.heights[0]
        try expect(wideHeight == fallbackRowHeight - 168 && view.selectedRange() == selection)

        let attachment = try unwrap(view.textStorage?.attribute(.attachment, at: placeholder.location, effectiveRange: nil) as? NSTextAttachment,
                                    "The image-only paragraph must be a native attachment")
        let cell = try unwrap(attachment.attachmentCell as? MarkdownImageCell, "Missing image paragraph cell")
        let frame = CGRect(origin: .zero, size: groupSize())
        let hit = cell.reference(at: CGPoint(x: 390, y: 80), in: frame, container: container)
        try expect(hit?.id == landscape.id)
        try expect(cell.reference(at: CGPoint(x: 85, y: 80), in: frame, container: container) == nil, "The inter-image gap is not clickable")
        try expect(view.markdownImage(landscape.id) == nil)

        let data = try png(width: 64, height: 32)
        assets.cache[landscape.id] = ImageAttachment(id: landscape.id, name: "Landscape.png", mediaType: "image/png", data: data)
        try await settle(scroll) { view.markdownImage(landscape.id) != nil }
        try expect(state.layout.heights[0] == wideHeight && groupSize().height == 160 && view.selectedRange() == selection,
                   "Decoded pixels must not replace attributed text or move the row")
        let glyph = layout.glyphIndexForCharacter(at: placeholder.location)
        let bounds = layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
        let point = view.convert(CGPoint(x: bounds.minX + 200 + view.textContainerOrigin.x,
                                        y: bounds.midY + view.textContainerOrigin.y), to: nil)
        func click(_ type: NSEvent.EventType) throws -> NSEvent {
            try unwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1), "Missing synthetic image click")
        }
        let down = try click(.leftMouseDown)
        NSApp.postEvent(try click(.leftMouseUp), atStart: true)
        view.mouseDown(with: down)
        try expect(state.imagePreview?.label == "Landscape", "Clicking a preview asks the conversation to present it")
        view.setSelectedRange(selection)

        window.setContentSize(NSSize(width: 365, height: 700))
        scroll.layoutSubtreeIfNeeded()
        try await settle(scroll) { groupSize().height == wrappedHeight && state.layout.heights[0] == fallbackRowHeight }
        try expect(textView(in: scroll) === view && view.selectedRange() == selection)
    }

    func imagesLoadOnlyFromSnapshotAndImportsStayOrdinary() async throws {
        let bytes = try png(width: 64, height: 32)
        let imported = reference(width: 64, height: 32, data: bytes)
        let unrelated = UUID()
        let transport = FakeAgentTransport()
        let store = ChatStore(provider: AgentAccounts(api: AgentAPI(transport: transport)))
        defer { store.closePresentation() }
        // An upload may be cached before a turn is accepted. Text alone cannot expose it.
        store.conversationImages.cache[unrelated] = ImageAttachment(id: unrelated, name: "Unsubmitted.png", mediaType: "image/png", data: bytes)
        let path = "/v1/images/\(imported.id.uuidString.lowercased())"
        try await transport.reply(path, .object(["base64": .string(bytes.base64EncodedString())]))
        guard case .object(var fixture) = try AgentIntegrationTests.fixture(state: "completed", result: true) else {
            throw CheckFailure(description: "Expected a conversation fixture")
        }
        let call: AgentJSON = .object(["id": .string("import"), "name": .string("attach_image"),
                                       "arguments": .object(["source": .string("diagram.png")])])
        let plan: AgentJSON = .object(["id": .string(UUID().uuidString), "role": .string("assistant"),
                                       "text": .string(""), "calls": .array([call])])
        let image = try JSONDecoder().decode(AgentJSON.self, from: JSONEncoder().encode(imported))
        let result: AgentJSON = .object(["id": .string(UUID().uuidString), "role": .string("tool"), "callID": .string("import"),
                                         "outcome": .string("succeeded"), "text": .string("Image attached."),
                                         "details": .object(["type": .string("image"), "origin": .string("imported"), "image": image])])
        let reply: AgentJSON = .object(["id": .string(UUID().uuidString), "role": .string("assistant"),
                                        "text": .string("![Diagram](asset:\(imported.id)) ![Unknown](asset:\(unrelated))\n\n![Remote](https://example.invalid/image.png)\n\n![Local](file:///tmp/image.png)")])
        fixture["messages"] = .array([plan, result, reply])
        try store.apply(AgentJSON.object(fixture).decoded(AgentSnapshot.self))
        try expect(store.conversationImages.references[imported.id]?.aspectRatio == 2)
        try expect(store.conversationImages.attachment(imported.id) == nil && store.conversationImages.attachment(unrelated) == nil)
        let document = MarkdownText.document(MarkdownDocument.parse(reply["text"].string ?? ""))
        try expect(document.imageIDs == [imported.id, unrelated])
        try expect(document.text.string.contains("Remote") && document.text.string.contains("Local"))

        for _ in 0..<100 where store.conversationImages.attachment(imported.id) == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        try expect(store.conversationImages.attachment(imported.id)?.data == bytes)
        let requests = await transport.requests
        try expect(requests.map(\.path) == [path], "Only snapshot-authorized managed bytes may be fetched")
        let tool = try unwrap(store.messages.compactMap(\.toolResult).first, "Import result disappeared")
        try expect(tool.call.name == "attach_image" && tool.text == "Image attached.")
        try expect(tool.generatedImage == nil && tool.screenshot == nil, "An import is not a generated image or screenshot card")

        fixture["messages"] = .array([reply])
        try store.apply(AgentJSON.object(fixture).decoded(AgentSnapshot.self))
        try expect(store.conversationImages.attachment(imported.id) == nil, "A retained reply cannot reauthorize a removed asset")
    }

    private func settle(_ scroll: TranscriptScrollView, until condition: () -> Bool) async throws {
        for _ in 0..<100 {
            scroll.layoutSubtreeIfNeeded()
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        try expect(condition(), "Markdown image layout did not settle")
    }

    private func textView(in view: NSView) -> LinkedText.TextView? {
        (view as? LinkedText.TextView) ?? view.subviews.lazy.compactMap { textView(in: $0) }.first
    }

    private func reference(width: Int, height: Int, data: Data = Data()) -> AgentImage {
        AgentImage(id: UUID(), name: "Test.png", mediaType: "image/png", width: width, height: height,
                   byteCount: data.count, sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
    }

    private func png(width: Int, height: Int) throws -> Data {
        let bitmap = try unwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0), "Missing test bitmap")
        bitmap.bitmapData?.initialize(repeating: 180, count: bitmap.bytesPerPlane)
        return try unwrap(bitmap.representation(using: .png, properties: [:]), "Could not encode test PNG")
    }
}
