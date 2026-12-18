import AppKit
import ServiceManagement

@MainActor struct QuickAssistSessionTests {
    private let image = ImageAttachment(name: "Capture.png", mediaType: "image/png", data: Data([1]))

    func largeScreenshot() throws {
        let config = try ScreenshotCapture.configuration(contentSize: CGSize(width: 1280, height: 720), pointPixelScale: 2)
        try expect(config.width == 2560 && config.height == 1440)
        // High-detail synthetic desktop: its lossless PNG exceeds both 4 and 8 MiB.
        guard let context = CGContext(data: nil, width: config.width, height: config.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue), let pixels = context.data else {
            throw CheckFailure(description: "Missing test pixels")
        }
        arc4random_buf(pixels, context.bytesPerRow * context.height)
        guard let frame = context.makeImage() else { throw CheckFailure(description: "Missing test frame") }
        let draft = try ScreenshotCapture.encode(frame, for: .message)
        try expect(draft.mediaType == "image/png" && draft.data.count > 8 * 1024 * 1024)
        try ImageAttachment.validate([draft])
        let tool = try ScreenshotCapture.encode(frame, for: .tool)
        try expect(tool.mediaType == "image/jpeg" && tool.data.count <= 8 * 1024 * 1024)
        try expect(NSBitmapImageRep(data: tool.data)?.pixelsWide == config.width)
    }

    func helperStartup() throws {
        let launch = QuickAssistReceiver.helperLaunchConfiguration
        guard let config = launch(.enabled, false) else { throw CheckFailure(description: "Missing helper launch") }
        try expect(!config.activates && !config.createsNewApplicationInstance)
        try expect(launch(.enabled, true) == nil)
        try expect(launch(.notRegistered, false) == nil && launch(.requiresApproval, false) == nil)
        try expect(launch(.notFound, false) == nil)
    }

    func continueInExec() async throws {
        let fixture = try await SidebarCreationFixture()
        defer { fixture.close() }
        let windows = fixture.windows, library = fixture.library, original = library.current
        guard let screen = NSScreen.screens.last else { throw CheckFailure(description: "Missing screen") }
        try windows.openQuickAssist(image: image, screen: screen)
        guard let session = library.quickSessions.first, let window = windows.quickWindows[session.id]?.window,
              let button = window.titlebarAccessoryViewControllers.last?.view.subviews.first as? NSButton else {
            throw CheckFailure(description: "Missing Quick Assist window")
        }
        try expect(window.contentLayoutRect.width == 440)
        let proposed = NSSize(width: 320, height: 300)
        try expect(window.delegate?.windowWillResize?(window, to: proposed) == NSSize(width: 440, height: 300))
        try expect(window.isVisible && window.level == .floating && window.screen == screen)
        try expect(library.current === original && session.isTemporary && session.workspace == nil)
        try expect(session.draft.isEmpty && session.draftImages == [image])
        try await fixture.waitForCreation()
        let workspace = await fixture.transport.requestedWorkspace
        let temporary = await fixture.transport.requestedTemporary
        try expect(temporary && workspace == .null)
        let snapshot = SidebarCreationFixture.snapshot(workspace: nil)
        let id = try snapshot.decoded(AgentSnapshot.self).id
        try await fixture.transport.finishCreation(snapshot)
        await session.waitForPendingSave()
        try await fixture.transport.responses.reply(AgentAPI.path(id, "/promote"), snapshot)
        try await fixture.transport.setCatalog(fixture.roots + [snapshot])
        try expect(button.sendAction(button.action, to: button.target))
        await library.waitForNavigation()
        try expect(library.current === session && !session.isTemporary && session.workspace == nil)
        try expect(windows.quickWindows.isEmpty && session.draftImages == [image])
        let requests = await fixture.transport.responses.requests
        try expect(!requests.contains { $0.path.hasSuffix("/turns") || $0.path.hasSuffix("/images") || $0.method == "DELETE" })
    }

    func discard() async throws {
        let fixture = try await SidebarCreationFixture()
        defer { fixture.close() }
        guard let screen = NSScreen.main else { throw CheckFailure(description: "Missing screen") }
        try fixture.windows.openQuickAssist(image: image, screen: screen)
        guard let session = fixture.library.quickSessions.first, let controller = fixture.windows.quickWindows[session.id],
              let window = controller.window else { throw CheckFailure(description: "Missing Quick Assist window") }
        session.draftImages.removeAll { $0.id == image.id }
        try await fixture.waitForCreation()
        try await fixture.transport.finishCreation(SidebarCreationFixture.snapshot(workspace: nil))
        await session.waitForPendingSave()
        guard let id = session.currentSessionID else { throw CheckFailure(description: "Missing temporary ID") }
        try expect(session.draftImages.isEmpty)
        var prompts = 0
        controller.confirmDiscard = { _, _ in prompts += 1; return false }
        session.draftImages = [ImageAttachment(name: image.name, mediaType: image.mediaType, data: image.data)]
        try expect(!controller.windowShouldClose(window))
        try await SessionLifecycleTests.wait("Protect replacement image") { prompts == 1 }
        try expect(window.isVisible)
        session.draftImages = [image]
        try expect(!controller.windowShouldClose(window))
        try await SessionLifecycleTests.wait("Discard initial capture") { fixture.windows.quickWindows.isEmpty }
        let deleted = await fixture.transport.responses.requests.last { $0.method == "DELETE" }?.path
        try expect(prompts == 1 && deleted == AgentAPI.path(id, "/temporary") && fixture.library.quickSessions.isEmpty)
    }
}
