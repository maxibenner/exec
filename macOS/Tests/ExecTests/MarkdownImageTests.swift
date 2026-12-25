import AppKit
import CryptoKit
import ExecTranscript
import SwiftUI

private func unwrap<T>(_ value: T?, _ description: String) throws -> T {
    guard let value else { throw CheckFailure(description: description) }
    return value
}

private func expect(_ condition: @autoclosure () -> Bool, _ description: String) throws {
    guard condition() else { throw CheckFailure(description: description) }
}

private actor SuspendedMarkdownImageTransport: AgentTransport {
    private(set) var requests = 0
    private(set) var cancelled = false

    func request(_ method: String, _ path: String, body: Data?) async throws -> Data {
        requests += 1
        do { try await Task.sleep(for: .seconds(5)) }
        catch { cancelled = true; throw error }
        return Data()
    }

    nonisolated func events(_ method: String, _ path: String, body: Data?) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

@MainActor struct MarkdownImageTests {
    func onlinePlaceholdersShowNativeSpinnerOnlyForSlowLoads() async throws {
        _ = NSApplication.shared
        let url = "https://example.invalid/slow.png"
        let source = MarkdownImageSource.https(url)
        let document = MarkdownText.document(MarkdownDocument.parse("![Online](\(url))"))
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        let container = MarkdownTextContainer(size: CGSize(width: 300, height: 250))
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        let bounds = CGRect(x: 0, y: 0, width: 300, height: 250)
        let view = LinkedText.TextView(frame: bounds, textContainer: container)
        let window = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        view.update(document.text)

        func spinners() -> [SmallProgressSpinner] { view.subviews.compactMap { $0 as? SmallProgressSpinner } }
        let now = ProcessInfo.processInfo.systemUptime
        view.updateDirectImages([source: .loading(since: now)], loader: nil)
        try await Task.sleep(for: .milliseconds(30))
        try expect(spinners().isEmpty, "A newly loading image should remain a blank tile")

        view.updateDirectImages([source: .loading(since: now - 2)], loader: nil)
        for _ in 0..<100 where spinners().isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let spinner = try unwrap(spinners().first, "A slow load should mount the sidebar's native spinner")
        try expect(spinners().count == 1 && spinner.style == .spinning && spinner.controlSize == .small,
                   "A slow load should show just one small native spinner")

        view.updateDirectImages([source: .unavailable], loader: nil)
        for _ in 0..<100 where !spinners().isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        try expect(spinners().isEmpty, "A completed request must remove its spinner")
    }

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
        try expect(hit?.source == .asset(landscape.id))
        try expect(cell.reference(at: CGPoint(x: 85, y: 80), in: frame, container: container) == nil, "The inter-image gap is not clickable")
        try expect(view.markdownImage(.asset(landscape.id)) == nil)

        let data = try png(width: 64, height: 32)
        assets.cache[landscape.id] = ImageAttachment(id: landscape.id, name: "Landscape.png", mediaType: "image/png", data: data)
        try await settle(scroll) { view.markdownImage(.asset(landscape.id)) != nil }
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
        try expect(document.imageSources == [.asset(imported.id), .asset(unrelated), .https("https://example.invalid/image.png")])
        try expect(document.text.string.contains("Local"))

        for _ in 0..<100 where store.conversationImages.attachment(imported.id) == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        try expect(store.conversationImages.attachment(imported.id)?.data == bytes)
        let requests = await transport.requests
        try expect(requests.map(\.path) == [path], "Only snapshot-authorized managed bytes may be fetched without displaying the transcript")
        let tool = try unwrap(store.messages.compactMap(\.toolResult).first, "Import result disappeared")
        try expect(tool.call.name == "attach_image" && tool.text == "Image attached.")
        try expect(tool.generatedImage == nil && tool.screenshot == nil, "An import is not a generated image or screenshot card")

        fixture["messages"] = .array([reply])
        try store.apply(AgentJSON.object(fixture).decoded(AgentSnapshot.self))
        try expect(store.conversationImages.attachment(imported.id) == nil, "A retained reply cannot reauthorize a removed asset")
    }

    func directImagesLoadOnVisibleDrawAndUseDecodedWidths() async throws {
        _ = NSApplication.shared
        let workspace = "diagram.png"
        let online = "https://example.invalid/image.png"
        let failed = "https://example.invalid/missing.png"
        let workspaceSource = MarkdownImageSource.workspace(workspace)
        let onlineSource = MarkdownImageSource.https(online)
        let failedSource = MarkdownImageSource.https(failed)
        let transport = FakeAgentTransport()
        let store = ChatStore(provider: AgentAccounts(api: AgentAPI(transport: transport)))
        defer { store.closePresentation() }
        let endpoint = AgentAPI.path(AgentIntegrationTests.conversationID, "/markdown-image")
        let workspaceBytes = try png(width: 96, height: 64)
        let original = try png(width: 1280, height: 640)
        try await transport.reply(endpoint, .object(["base64": .string(workspaceBytes.base64EncodedString())]))
        guard case .object(var fixture) = try AgentIntegrationTests.fixture(state: "completed", result: true) else {
            throw CheckFailure(description: "Expected a conversation fixture")
        }
        fixture["messages"] = .array([.object([
            "id": .string(UUID().uuidString), "role": .string("assistant"),
            "text": .string("![Workspace](\(workspace)) ![Online](\(online)) ![Missing](\(failed))")
        ])])
        try store.apply(AgentJSON.object(fixture).decoded(AgentSnapshot.self))
        let unmountedRequests = await transport.requests
        try expect(unmountedRequests.isEmpty, "Reading history must not load direct Markdown images")

        let state = TranscriptState()
        state.followsLatest = false
        let scroll = TranscriptScrollView(state: state, images: store.conversationImages)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 470, height: 150),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = scroll
        defer { scroll.detach(); window.contentView = nil }
        scroll.update(messages: store.messages, jumpRequest: 0)
        scroll.layoutSubtreeIfNeeded()
        let view = try unwrap(textView(in: scroll), "Missing direct-image text view")
        let layout = try unwrap(view.layoutManager, "Missing native image layout")
        let container = try unwrap(view.textContainer, "Missing native image container")
        let index = (view.string as NSString).range(of: "\u{fffc}").location
        try expect(index != NSNotFound, "Image paragraphs must render as native attachments")
        let attachment = view.textStorage?.attribute(.attachment, at: index, effectiveRange: nil) as? NSTextAttachment
        let cell = try unwrap(attachment?.attachmentCell as? MarkdownImageCell, "Missing image cell")
        func attachmentBounds() -> CGRect {
            layout.ensureLayout(for: container)
            let glyph = layout.glyphIndexForCharacter(at: index)
            return layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
                .offsetBy(dx: view.textContainerOrigin.x, dy: view.textContainerOrigin.y)
        }
        func tiles() -> [(MarkdownImageReference, CGRect)] {
            cell.imageFrames(in: attachmentBounds(), container: container)
        }
        let bitmap = try unwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 640, pixelsHigh: 640,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0), "Missing paint target")
        func paint() {
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            cell.draw(withFrame: attachmentBounds(), in: view, characterIndex: index, layoutManager: layout)
        }
        func requestedSources() async throws -> [String] {
            try await transport.requests.map { request in
                try expect(request.method == "POST" && request.path == endpoint)
                let body = try JSONDecoder().decode(AgentJSON.self, from: unwrap(request.body, "Missing request body"))
                return try unwrap(body["source"].string, "Missing Markdown image source")
            }
        }

        // AppKit may draw a mounted view as soon as the main actor yields, so
        // check the initial placeholder state before allowing a display pass.
        if case .available = view.directImageState(workspaceSource) {} else {
            throw CheckFailure(description: "Measuring history must leave the image ready to load on draw")
        }
        try expect(!view.canActivateMarkdownImage(workspaceSource) && !view.canActivateMarkdownImage(onlineSource),
                   "Unloaded tiles are not click targets")
        let tileHeight: CGFloat = 160
        let rowStep = tileHeight + MarkdownImageLayout.spacing
        let fallbackWidth = tileHeight * MarkdownImageLayout.fallbackAspectRatio
        let fallback = tiles()
        try expect(fallback.map { $0.0.source } == [workspaceSource, onlineSource, failedSource])
        try expect(fallback.allSatisfy { abs($0.1.width - fallbackWidth) < 0.5 && $0.1.height == tileHeight },
                   "Before decoding, all tiles reserve the fallback width at 160 points high")
        try expect(fallback[0].1.intersects(view.visibleRect) && !fallback[1].1.intersects(view.visibleRect) &&
                   !fallback[2].1.intersects(view.visibleRect), "The initial viewport should show only the workspace tile")
        paint()
        paint()
        try await settle(scroll, "The visible workspace tile did not load after drawing") { view.markdownImage(workspaceSource) != nil }
        let workspaceRequests = try await requestedSources()
        try expect(workspaceRequests == [workspace], "Drawing the attachment must skip its clipped tiles; got \(workspaceRequests)")
        try expect(tiles()[0].1.size == CGSize(width: 240, height: tileHeight), "Workspace bytes should widen the tile")
        try expect(view.canActivateMarkdownImage(workspaceSource) && !view.canActivateMarkdownImage(onlineSource))

        try await transport.reply(endpoint, .object(["base64": .string(original.base64EncodedString())]))
        window.setContentSize(NSSize(width: 470, height: 310))
        try await settle(scroll, "The taller viewport should expose the second tile") { tiles()[1].1.intersects(view.visibleRect) }
        try expect(!tiles()[2].1.intersects(view.visibleRect), "The failed tile should still be outside the clip")
        paint()
        paint()
        try await settle(scroll, "The visible HTTPS tile did not load after drawing") { view.markdownImage(onlineSource) != nil }
        let onlineTile = tiles()[1].1
        try expect(onlineTile.size == CGSize(width: 320, height: tileHeight), "HTTPS bytes should widen the tile")
        let hit = try unwrap(cell.reference(at: CGPoint(x: onlineTile.midX, y: onlineTile.midY), in: attachmentBounds(),
                                            container: container), "Missing HTTPS popup target")
        try expect(hit.source == onlineSource && view.canActivateMarkdownImage(hit.source))
        // Fit a 2:1 image into a square tile without cropping.
        let square = CGRect(x: 240, y: 240, width: 160, height: 160)
        let context = try unwrap(NSGraphicsContext(bitmapImageRep: bitmap), "Missing drawing context")
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.cgContext.clear(square)
        MarkdownImageCell([hit]).draw(withFrame: square, in: view, characterIndex: index, layoutManager: layout)
        NSGraphicsContext.restoreGraphicsState()
        try expect(bitmap.colorAt(x: 320, y: 260)?.alphaComponent == 0 &&
                   (bitmap.colorAt(x: 320, y: 320)?.alphaComponent ?? 0) > 0,
                   "Wide images should leave padding instead of cropping the sides")
        view.activateMarkdownImage(hit)
        let popup = try unwrap(state.imagePreview, "Activating the loaded HTTPS image should open the native popup")
        try expect(popup.label == "Online" && popup.data == original, "The popup must retain the original bytes for Download")
        try expect(popup.image.size == NSSize(width: 1024, height: 512), "Display must still use a downsampled thumbnail")

        await transport.failNext(endpoint)
        window.setContentSize(NSSize(width: 640, height: 640))
        try await settle(scroll, "The decoded tiles should share a line in a wider viewport") {
            let wide = tiles()
            return wide[0].1.minY == wide[1].1.minY
        }
        try expect(tiles()[2].1.intersects(view.visibleRect), "The expanded viewport should expose the missing tile")
        paint()
        try await settle(scroll, "The failed HTTPS request should mark the tile unavailable") {
            if case .unavailable = view.directImageState(failedSource) { true } else { false }
        }
        try expect(!view.canActivateMarkdownImage(failedSource), "A failed tile must not act as a load button")

        window.setContentSize(NSSize(width: 320, height: 640))
        try await settle(scroll, "Narrowing the viewport should cap the landscape width") { attachmentBounds().width < onlineTile.width }
        let narrow = tiles()
        try expect(narrow[1].1.width == attachmentBounds().width && narrow[1].1.width < onlineTile.width &&
                   narrow[1].1.height == tileHeight && narrow[1].1.minY - narrow[0].1.minY == rowStep,
                   "A tile wider than the text column must cap its width and wrap without changing tile height")
        paint()
        try await Task.sleep(for: .milliseconds(10))
        let finalRequests = try await requestedSources()
        try expect(finalRequests == [workspace, online, failed], "Redraw and popup activation must not repeat requests")
        let download = try unwrap(ChatMediaDownloadFile(data: popup.data, filename: popup.filename), "Missing download")
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: destination) }
        try download.write(to: destination)
        try expect(try Data(contentsOf: destination) == original)
        try checkOverlayGeometry(popup)
    }

    /// Measure the image and controls in a hosted popup, not just the aspect-fit calculation.
    private func checkOverlayGeometry(_ landscape: ChatImagePreview) throws {
        let enhancedUI = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApp.accessibilityAttributeValue(enhancedUI)
        NSApp.accessibilitySetValue(true, forAttribute: enhancedUI)
        defer { NSApp.accessibilitySetValue(previous, forAttribute: enhancedUI) }

        func frames(_ role: NSAccessibility.Role, in node: AnyObject) -> [CGRect] {
            if node.accessibilityRole?() == role, let frame = node.accessibilityFrame?() { return [frame] }
            return (node.accessibilityChildren?() ?? []).flatMap { frames(role, in: $0 as AnyObject) }
        }
        let state = TranscriptState()
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1200, height: 720), styleMask: .borderless,
                              backing: .buffered, defer: false)
        defer { window.contentView = nil }
        func fixture(width: Int, height: Int) throws -> ChatImagePreview {
            let bytes = try png(width: width, height: height)
            return ChatImagePreview(image: try unwrap(NSImage(data: bytes), "Invalid fixture"), label: "Fixture",
                                    data: bytes, filename: "Fixture.png")
        }
        // Measure the actual card bounds before the presenter centers it in the viewport.
        struct CardProbe: NSViewRepresentable {
            let view = NSView()
            func makeNSView(context: Context) -> NSView { view }
            func updateNSView(_ view: NSView, context: Context) {}
        }
        func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) <= 1 }
        for content in try [landscape, fixture(width: 1, height: 1), fixture(width: 1, height: 64), fixture(width: 64, height: 1)] {
            let preview = ChatMediaPreview(content, owner: state)
            let probe = CardProbe()
            let host = NSHostingView(rootView: GeometryReader { geometry in
                ChatMediaOverlay(preview: preview, availableSize: geometry.size)
                    .background(probe)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            })
            host.sizingOptions = []
            window.contentView = host
            for viewport in [CGSize(width: 1200, height: 720), CGSize(width: 400, height: 480)] {
                window.setContentSize(viewport)
                host.layoutSubtreeIfNeeded()
                let bounds = window.convertToScreen(host.convert(host.bounds, to: nil))
                let card = window.convertToScreen(probe.view.convert(probe.view.bounds, to: nil))
                let inner = card.insetBy(dx: 16, dy: 16)
                let image = try unwrap(frames(.image, in: host).first, "Missing accessible popup image")
                let buttons = frames(.button, in: host).sorted { $0.minX < $1.minX }
                try expect(buttons.count == 2 && buttons.allSatisfy { $0.width >= 44 && $0.height >= 24 && card.contains($0) }
                           && buttons[0].maxX <= buttons[1].minX, "Both controls must fit inside the card: \(buttons)")
                let row = buttons[0].union(buttons[1])
                try expect(near(row.minY, inner.minY) && near(row.maxX, inner.maxX) && near(image.minY - row.maxY, 12),
                           "Expected a trailing button row below the image, with shared padding and a 12-point gap")
                try expect(near(card.midX, bounds.midX) && near(card.midY, bounds.midY) &&
                           near(image.midX, inner.midX) && near(image.maxY, inner.maxY) && near(inner.width, max(image.width, row.width)),
                           "The card must hug the fitted image or its wider controls; got \(card) for \(image) and \(row)")

                let source = content.image.size
                let fitBounds = bounds.insetBy(dx: 24 + 16, dy: 24 + 16)
                let scale = min(fitBounds.width / source.width, (fitBounds.height - 12 - row.height) / source.height)
                try expect(near(image.width, source.width * scale) && near(image.height, source.height * scale),
                           "Expected an aspect fit for \(source) inside the padded window; got \(image.size)")
            }
        }
    }

    func galleryStaysInItsSourceAndUsesTranscriptOrder() throws {
        _ = NSApplication.shared
        let data = try png(width: 64, height: 32)
        func image(_ name: String, id: UUID = UUID()) -> ImageAttachment {
            ImageAttachment(id: id, name: name, mediaType: "image/png", data: data)
        }
        let assets = ConversationImages(), state = TranscriptState()
        let ref = reference(width: 64, height: 32, data: data)
        let asset = image("Shared.png", id: ref.id)
        assets.updateReferences([ref]); assets.cache[ref.id] = asset
        let unsubmitted = image("Private draft.png")
        assets.cache[unsubmitted.id] = unsubmitted
        let user = Message(role: .user, text: "Attachments", images: [image("One.png"), image("Two.png")])
        let otherUser = Message(role: .user, text: "Another message", images: [image("Other message.png")])
        let markdown = "![First](asset:\(asset.id.uuidString)) ![Second](asset:\(asset.id.uuidString))"
        let hidden = "![Unauthorized](asset:\(unsubmitted.id.uuidString))"
        let reply = Message(role: .assistant, text: hidden + "\n\n" + markdown)
        let call = ToolCall(id: "generation", name: "generate_image", arguments: "{}")
        let generated = Message(role: .tool, text: "", toolResult: .init(call: call, text: "", generatedImage: image("Generated.png"), outcome: "completed"))
        let projection = TranscriptProjection([user, reply, otherUser, generated])
        let gallery = try unwrap(TranscriptImageGallery.build(from: projection, state: state, images: assets,
                                                                 rowID: reply.id, origin: .markdown(index: 2)),
                                 "Missing the second occurrence of the same image")
        try expect(gallery.items.count == 3 && gallery.index == 1, "Only transcript images should appear, including both rendered occurrences")
        try expect(state.markdown.renderedText(for: reply.text) == nil, "Collecting offscreen images must not create rendered text")
        let imageView = try unwrap(NSImage(data: data), "Missing fixture pixels")
        let preview = ChatMediaPreview(.init(attachment: asset, image: imageView, label: "Second"), owner: state, gallery: gallery)
        try expect(preview.canGoPrevious && preview.canGoNext, "Expected the selected image in the middle")
        preview.move(-1); preview.move(-1)
        try expect(preview.content?.label == "First" && !preview.canGoPrevious, "Previous stops at the first image")
        preview.move(1); preview.move(1); preview.move(1)
        try expect(preview.content?.filename == "Generated.png" && !preview.canGoNext, "Next reaches the offscreen publication and stops")

        for strip in [user.images, [image("Draft one.png"), image("Draft two.png")]] {
            state.showImage(.init(attachment: strip[1], image: imageView, label: "Selected"), origin: .attachments(strip, index: 1))
            let opened = try unwrap(state.preview, "Missing attachment gallery")
            try expect(opened.hasNavigation && opened.canGoPrevious && !opened.canGoNext, "An attachment strip has its own bounds")
            opened.move(-1)
            try expect(opened.content?.filename == strip[0].name && opened.content?.data == strip[0].data,
                       "The gallery must use the chosen attachment and its original download bytes")
            state.closePreview(restoringFocus: false)
        }
        state.showImage(.init(attachment: otherUser.images[0], image: imageView, label: "Other"),
                        origin: .attachments(otherUser.images, index: 0))
        try expect(state.preview?.hasNavigation == false, "A single attachment has no gallery arrows")
    }

    func galleryOnlyLoadsTheDirectImageItSelects() async throws {
        let data = try png(width: 64, height: 32)
        let assets = ConversationImages(), transport = FakeAgentTransport(), session = UUID()
        let endpoint = AgentAPI.path(session, "/markdown-image")
        try await transport.reply(endpoint, .object(["base64": .string(data.base64EncodedString())]))
        assets.direct.connect(session, transport: transport)
        defer { assets.direct.disconnect() }
        let ref = reference(width: 64, height: 32, data: data)
        let asset = ImageAttachment(id: ref.id, name: "Known.png", mediaType: "image/png", data: data)
        assets.updateReferences([ref]); assets.cache[ref.id] = asset
        let first = Message(role: .assistant, text: "![Known](asset:\(ref.id.uuidString))")
        let direct = Message(role: .assistant, text: "![Offscreen](gallery/offscreen.png) ![Next](https://example.invalid/next.png)")
        let projection = TranscriptProjection([first, direct])
        let scope = TranscriptState(surface: .investigation)
        let privateGallery = TranscriptImageGallery.build(from: projection, state: scope, images: assets,
                                                          rowID: first.id, origin: .markdown(index: 0))
        try expect(privateGallery?.items.count == 1, "Investigation galleries cannot offer unloaded direct images")
        let state = TranscriptState()
        let gallery = TranscriptImageGallery.build(from: projection, state: state, images: assets,
                                                    rowID: first.id, origin: .markdown(index: 0))
        let imageView = try unwrap(NSImage(data: data), "Missing fixture pixels")
        let preview = ChatMediaPreview(.init(attachment: asset, image: imageView, label: "Known"), owner: state, gallery: gallery)
        let before = await transport.requests
        try expect(preview.canGoNext && before.isEmpty, "Opening does not prefetch direct images")
        preview.move(1)
        try await SessionLifecycleTests.wait("selected offscreen gallery image") { preview.content?.label == "Offscreen" }
        let after = await transport.requests
        let request = try unwrap(after.first?.body, "Missing direct image request")
        let payload = try JSONDecoder().decode(AgentJSON.self, from: request)
        try expect(after.count == 1 && payload["source"].string == "gallery/offscreen.png" && preview.content?.data == data,
                   "Only the selected offscreen image should load, and its download should use the original bytes")
        preview.move(-1); preview.move(1)
        let revisited = await transport.requests
        try expect(revisited.count == 1 && preview.content?.label == "Offscreen", "Stepping back and forth reuses the bounded image cache")

        _ = NSApplication.shared
        await transport.failNext(endpoint)
        let next = MarkdownImageSource.https("https://example.invalid/next.png")
        preview.move(1)
        guard case .loading = assets.direct.state(for: next) else {
            throw CheckFailure(description: "The next image should start loading on selection")
        }
        func cardSize() -> CGSize {
            let overlay = ChatMediaOverlay(preview: preview, availableSize: .init(width: 440, height: 600))
            return NSHostingView(rootView: overlay).fittingSize
        }
        // A 360-by-270 placeholder plus padding, gap, and gallery footer.
        let loading = cardSize()
        try expect(abs(loading.width - 392) < 1 && abs(loading.height - 350) < 1 && preview.content == nil,
                   "The 4:3 loading placeholder should fit the gallery and have no download content")
        try await SessionLifecycleTests.wait("selected gallery image unavailable") {
            if case .unavailable = assets.direct.state(for: next) { true } else { false }
        }
        try expect(cardSize() == loading && preview.content == nil,
                   "An unavailable image should keep the placeholder size and have no download content")
    }

    func directImagesCancelInFlightAndDropQueuedDraws() async throws {
        let images = DirectMarkdownImages()
        let transport = SuspendedMarkdownImageTransport()
        let inFlight = MarkdownImageSource.https("https://example.invalid/visible.png")
        let queued = MarkdownImageSource.workspace("diagram.png")
        images.connect(UUID(), transport: transport)
        defer { images.disconnect() }
        images.display(inFlight)
        for _ in 0..<100 where await transport.requests == 0 { try await Task.sleep(for: .milliseconds(10)) }
        let started = await transport.requests
        try expect(started == 1, "A displayed HTTPS image must reach the transport")
        images.display(queued)
        guard case .loading = images.state(for: queued) else {
            throw CheckFailure(description: "The second draw should queue behind the in-flight HTTPS image")
        }
        images.cancelPending()
        for _ in 0..<100 where await !transport.cancelled { try await Task.sleep(for: .milliseconds(10)) }
        let requests = await transport.requests
        let cancelled = await transport.cancelled
        try expect(requests == 1 && cancelled, "Leaving the transcript must cancel the in-flight request without starting queued work")
        for source in [inFlight, queued] {
            guard case .available = images.state(for: source) else {
                throw CheckFailure(description: "Cancelled images must go back to waiting for a draw")
            }
        }
    }

    private func settle(_ scroll: TranscriptScrollView, _ description: @autoclosure () -> String = "Markdown image layout did not settle",
                        until condition: () -> Bool) async throws {
        for _ in 0..<100 {
            scroll.layoutSubtreeIfNeeded()
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        try expect(condition(), description())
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
