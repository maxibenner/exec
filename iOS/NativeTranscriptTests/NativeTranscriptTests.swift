import CryptoKit
import Photos
import XCTest
import UIKit
import SwiftUI
import WebKit
import ExecRemote
import ExecTranscript

@MainActor private func webView(in view: UIView) -> WKWebView? {
    if let web = view as? WKWebView { return web }
    for child in view.subviews { if let web = webView(in: child) { return web } }
    return nil
}

/// Logic-test runner only: this target compiles the transcript, not the app,
/// RemoteStore or DeviceStore. No account, network, user defaults or screenshots.
@MainActor final class NativeTranscriptTests: XCTestCase {
    private let toolID = "tool:result-second"
    private func snapshot(lines: Int = 50) -> RemoteJSON {
        let history: [RemoteJSON] = (1...20).map { index in
            .object(["id": .string("history-\(index)"), "role": .string("user"), "text": .string("History \(index)")])
        }
        let calls: [RemoteJSON] = ["first", "second"].map {
            .object(["id": .string($0), "name": .string("shell"), "arguments": .object(["command": .string("echo \($0)")])])
        }
        let results: [RemoteJSON] = ["first", "second"].map {
            .object(["id": .string("result-\($0)"), "role": .string("tool"), "callID": .string($0),
                     "outcome": .string("completed"), "text": .string((1...lines).map { "Output line \($0)" }.joined(separator: "\n"))])
        }
        return .object(["id": .string("fixture"), "messages": .array(history + [
            .object(["id": .string("calls"), "role": .string("assistant"), "calls": .array(calls)])
        ] + results)])
    }

    private func mount() -> (UIWindow, TranscriptTableView, NativeTranscript.Coordinator) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let controller = UIViewController()
        let table = TranscriptTableView(frame: window.bounds, style: .plain)
        table.rowHeight = UITableView.automaticDimension
        table.estimatedRowHeight = 120
        table.selfSizingInvalidation = .enabledIncludingConstraints
        controller.view = table
        window.rootViewController = controller
        let coordinator = NativeTranscript.Coordinator()
        coordinator.attach(table, saveViewState: { _, _ in })
        window.makeKeyAndVisible()
        return (window, table, coordinator)
    }
    private func update(_ coordinator: NativeTranscript.Coordinator, _ table: TranscriptTableView, lines: Int = 50, thinking: Bool = false) {
        coordinator.update(conversationID: "fixture", snapshot: snapshot(lines: lines),
                           showsThinkingIndicator: thinking,
                           viewState: TranscriptViewState(generation: 0), table: table)
    }
    private func settle(_ table: TranscriptTableView) async throws {
        // Flush diffable, SwiftUI measurement and the 0.2s follow animator.
        for _ in 0..<12 { table.layoutIfNeeded(); try await Task.sleep(for: .milliseconds(50)) }
    }
    func testLiveFooterUpdatesBeforeCoalescedRowsAndKeepsItsHost() async throws {
        let (window, table, coordinator) = mount()
        defer { coordinator.detach(table); window.isHidden = true }
        func publish(_ tool: String?, visible: Bool) {
            let snapshot: RemoteJSON = .object(["id": .string("fixture"), "messages": .array([]),
                "operation": .object(["id": .string("op"), "state": .string("running")]),
                "activeToolCallID": .optional(tool), "activeToolName": .optional(tool)])
            coordinator.update(conversationID: "fixture", snapshot: snapshot, showsThinkingIndicator: visible,
                               viewState: TranscriptViewState(generation: 0), table: table)
        }
        func footer() -> UIView? {
            table.tableFooterView?.subviews.first { $0.accessibilityIdentifier == "transcript-thinking" }
        }
        publish(nil, visible: false)
        try await settle(table)
        // No yields between these updates. Row coalescing must not swallow a
        // footer entrance, restart it on a handoff, or postpone a local Stop.
        publish("list_files", visible: true)
        let list = try XCTUnwrap(footer())
        publish("inspect_file", visible: true)
        XCTAssertTrue(footer() === list)
        publish("inspect_file", visible: false)
        XCTAssertNil(footer())
    }

    func testThinkingFooterReservesTenPercentOfViewportWidth() async throws {
        let (window, table, coordinator) = mount()
        defer { coordinator.detach(table); window.isHidden = true }
        let label = String(repeating: "A long tool description ", count: 10)
        table.setThinkingIndicator(true, label: label)
        try await settle(table)
        let footer = try XCTUnwrap(table.tableFooterView?.subviews.first { $0.accessibilityIdentifier == "transcript-thinking" })
        XCTAssertEqual(footer.frame.maxX, table.bounds.width * 0.9, accuracy: 0.5)
        let height = footer.frame.height
        table.frame.size.width = 280
        try await settle(table)
        XCTAssertEqual(table.bounds.width, 280, accuracy: 0.5)
        XCTAssertEqual(footer.frame.maxX, table.bounds.width * 0.9, accuracy: 0.5)
        XCTAssertEqual(footer.frame.height, height, accuracy: 0.5, "A long status must remain on one line")
    }

    func testTallHTMLIllustrationFillsTranscriptRowWithoutNestedScrolling() async throws {
        let (window, table, coordinator) = mount()
        defer { coordinator.detach(table); window.isHidden = true }
        let height = 6000
        let html = "<!doctype html><body style='margin:0'><main style='height:\(height)px'>Tall illustration</main></body>"
        let revision = SHA256.hash(data: Data(html.utf8)).map { String(format: "%02x", $0) }.joined()
        let args: RemoteJSON = .object(["path": .string("tall.html"), "revision": .string(revision),
                                        "title": .string("Tall illustration"), "summary": .string("Full height")])
        let call: RemoteJSON = .object(["id": .string("show"), "name": .string("show_file"), "arguments": args])
        let details: RemoteJSON = .object(["type": .string("html"), "version": .number(1), "name": .string("tall.html"),
                                           "revision": .string(revision), "source": .string(html)])
        let messages: [RemoteJSON] = [
            .object(["id": .string("plan"), "role": .string("assistant"), "calls": .array([call])]),
            .object(["id": .string("result"), "role": .string("tool"), "callID": .string("show"),
                     "outcome": .string("completed"), "text": .string("Full height"), "details": details])
        ]
        coordinator.update(conversationID: "fixture", snapshot: .object(["id": .string("fixture"), "messages": .array(messages)]),
                           showsThinkingIndicator: false, viewState: TranscriptViewState(generation: 0), table: table)

        // WebKit measures asynchronously; the table then has to remeasure its hosted row.
        let path = IndexPath(row: 0, section: 0), expected = CGFloat(height)
        let deadline = ContinuousClock.now + .seconds(10)
        repeat {
            table.layoutIfNeeded()
            if let cell = table.cellForRow(at: path), let web = webView(in: cell),
               web.bounds.height >= expected, table.rectForRow(at: path).height >= expected { break }
            try await Task.sleep(for: .milliseconds(50))
        } while ContinuousClock.now < deadline
        let cell = try XCTUnwrap(table.cellForRow(at: path))
        let web = try XCTUnwrap(webView(in: cell), "Expected a rendered show_file publication")
        XCTAssertEqual(web.bounds.height, expected, accuracy: 1)
        let frame = web.convert(web.bounds, to: table), row = table.rectForRow(at: path)
        XCTAssertGreaterThanOrEqual(frame.minY, row.minY - 1)
        XCTAssertLessThanOrEqual(frame.maxY, row.maxY + 1, "The transcript must allocate room for the entire illustration")

        XCTAssertFalse(web.scrollView.isScrollEnabled)
        var ancestor = web.superview
        while let view = ancestor, view !== table {
            if let scroll = view as? UIScrollView { XCTAssertFalse(scroll.isScrollEnabled, "Only the transcript should scroll") }
            ancestor = view.superview
        }
        XCTAssertTrue(ancestor === table && table.isScrollEnabled)
    }

    func testLargeVideoAttachmentOnlyShowsFilenameWithoutDownload() async throws {
        let (window, table, coordinator) = mount()
        defer { coordinator.detach(table); window.isHidden = true }
        let video: RemoteJSON = .object(["id": .string(UUID().uuidString), "name": .string("Clip.MOV"),
                                         "byteCount": .number(5_000_000_000)])
        let message: RemoteJSON = .object(["id": .string("input"), "role": .string("user"), "text": .string(""),
                                           "files": .array([video])])
        coordinator.imageData = { _, _, _, _ in XCTFail("Video files must not request image data"); return nil }
        coordinator.imageRatio = { _, _, _ in XCTFail("Video files must not request image metadata"); return nil }
        coordinator.update(conversationID: "fixture", snapshot: .object(["id": .string("fixture"), "messages": .array([message])]),
                           showsThinkingIndicator: false, viewState: TranscriptViewState(generation: 0), table: table)
        try await settle(table)
        func descendants(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(descendants) }
        let views = descendants(try XCTUnwrap(table.visibleCells.first))
        XCTAssertEqual(views.compactMap { ($0 as? MessagePasteTextView)?.text }.first, "📎 Clip.MOV")
        XCTAssertFalse(views.contains { $0 is TranscriptImageTile })
    }

    func testOutgoingPhotoRendersWithoutDownloadAndKeepsTileWhenUploadSuppliesAssetID() async throws {
        let (window, table, coordinator) = mount()
        defer { coordinator.detach(table); window.isHidden = true }
        let draft = UUID(), uploaded = UUID(), uncached = UUID()
        func png(width: CGFloat, height: CGFloat) -> Data {
            let size = CGSize(width: width, height: height)
            return UIGraphicsImageRenderer(size: size).pngData { context in
                UIColor.systemRed.setFill(); context.fill(CGRect(origin: .zero, size: size))
            }
        }
        let original = png(width: 150, height: 75), thumbnail = png(width: 30, height: 15)
        coordinator.localImage = { cid, rowID, asset in
            guard cid == "fixture", rowID == "local-photo", asset == draft || asset == uploaded else { return nil }
            return (draft, original, "image/png", thumbnail)
        }
        coordinator.imageData = { _, _, source, cacheOnly in
            XCTAssertEqual(source, .asset(uncached), "A local photo should use its existing bytes")
            XCTAssertTrue(cacheOnly, "Mounting a tile must not download")
            return nil
        }
        func message(_ id: String, _ asset: UUID, provisional: Bool = false) -> RemoteJSON {
            .object(["id": .string(id), "role": .string("user"), "text": .string(""),
                     "images": .array([.object(["id": .string(asset.uuidString), "name": .string("Photo"),
                                               "width": .number(2), "height": .number(1)])]),
                     "provisionalImages": .bool(provisional)])
        }
        func publish(_ asset: UUID, provisional: Bool) {
            let snapshot: RemoteJSON = .object(["id": .string("fixture"), "messages": .array([
                message("remote-photo", uncached), message("local-photo", asset, provisional: provisional)
            ])])
            coordinator.update(conversationID: "fixture", snapshot: snapshot, showsThinkingIndicator: false,
                               viewState: TranscriptViewState(generation: 0), table: table)
        }
        func tile(for rowID: String) throws -> TranscriptImageTile {
            func findTile(_ view: UIView) -> TranscriptImageTile? {
                if let tile = view as? TranscriptImageTile { return tile }
                return view.subviews.lazy.compactMap(findTile).first
            }
            let row = try XCTUnwrap(table.visibleCells.first { $0.accessibilityIdentifier == "transcript-message-\(rowID)" })
            return try XCTUnwrap(findTile(row))
        }

        publish(draft, provisional: true)
        try await settle(table)
        let local = try tile(for: "local-photo"), generation = local.generation
        XCTAssertNil(local.accessibilityValue)
        XCTAssertNotNil(local.subviews.compactMap { ($0 as? UIImageView)?.image }.first)
        XCTAssertEqual(try tile(for: "remote-photo").accessibilityValue, "Download image")

        publish(uploaded, provisional: false)
        try await settle(table)
        let reconciled = try tile(for: "local-photo")
        XCTAssertTrue(reconciled === local)
        XCTAssertEqual(reconciled.generation, generation, "The same bytes should not remount as a download tile")
        XCTAssertNil(reconciled.accessibilityValue)
    }

    func testManagedMarkdownTilesWrapAndRemeasureWhenDimensionsArrive() async throws {
        let (window, table, coordinator) = mount()
        defer { coordinator.detach(table); window.isHidden = true }
        let imported = "00000000-0000-4000-8000-00000000001a"
        let unknown = "00000000-0000-4000-8000-00000000001b"
        let source = """
        Before ![inline](asset:\(imported)).

        ![Portrait](asset:\(imported)) ![](asset:\(unknown))

        ![Unsupported](http://example.invalid/image.png)
        """
        func publish(imageHeight: Double) {
            let call: RemoteJSON = .object(["id": .string("attach"), "name": .string("attach_image"), "arguments": .object([:])])
            let details: RemoteJSON = .object(["type": .string("image"), "origin": .string("imported"), "image": .object([
                "id": .string(imported.uppercased()), "width": .number(120), "height": .number(imageHeight)
            ])])
            let messages: [RemoteJSON] = [
                .object(["id": .string("calls"), "role": .string("assistant"), "calls": .array([call])]),
                .object(["id": .string("import"), "role": .string("tool"), "callID": .string("attach"),
                         "outcome": .string("completed"), "text": .string("Imported a portrait"), "details": details]),
                .object(["id": .string("reply"), "role": .string("assistant"), "text": .string(source)])
            ]
            coordinator.update(conversationID: "fixture", snapshot: .object(["id": .string("fixture"), "messages": .array(messages)]),
                               showsThinkingIndicator: false,
                               viewState: TranscriptViewState(generation: 0), table: table)
        }
        func descendants(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap { descendants($0) } }
        func mountedReply() throws -> (cell: UITableViewCell, body: UIKitMarkdownView) {
            let cell = try XCTUnwrap(table.visibleCells.first { $0.accessibilityIdentifier == "transcript-message-reply" })
            return (cell, try XCTUnwrap(descendants(cell).compactMap { $0 as? UIKitMarkdownView }.first))
        }
        func previews(_ body: UIKitMarkdownView) throws -> (first: UIView, second: UIView) {
            let views = descendants(body).compactMap { $0 as? TranscriptImageTile }
            XCTAssertEqual(views.count, 2, "Inline and unsupported references should not have tiles")
            return (try XCTUnwrap(views.first), try XCTUnwrap(views.dropFirst().first))
        }

        publish(imageHeight: 0) // Invalid dimensions and an absent asset both use fallback width.
        try await settle(table)
        let initial = try mountedReply()
        let originalRowHeight = initial.cell.bounds.height
        let before = try previews(initial.body)
        let rowHeight = MarkdownImageLayout.previewHeight, gap = MarkdownImageLayout.spacing
        let fallbackWidth = rowHeight * MarkdownImageLayout.fallbackAspectRatio
        XCTAssertEqual(before.first.frame.width, fallbackWidth, accuracy: 0.5)
        XCTAssertEqual(before.second.frame.minY - before.first.frame.minY, rowHeight + gap, accuracy: 0.5)
        XCTAssertEqual(before.first.accessibilityLabel, "Portrait")
        XCTAssertEqual(before.second.accessibilityLabel, "Image")
        for view in [before.first, before.second] {
            XCTAssertEqual(view.frame.height, 160, accuracy: 0.5)
            XCTAssertTrue(view.isAccessibilityElement)
            XCTAssertTrue(view.accessibilityTraits.contains(.button))
            XCTAssertTrue(view.accessibilityTraits.contains(.image))
        }
        let text = descendants(initial.body).compactMap { ($0 as? UITextView)?.text }.joined(separator: "\n")
        XCTAssertTrue(text.contains("Before inline."))
        XCTAssertTrue(text.contains("Unsupported"))

        publish(imageHeight: 160) // Reply text unchanged; the portrait now fits alongside the fallback.
        try await settle(table)
        let updated = try mountedReply()
        let after = try previews(updated.body)
        XCTAssertEqual(after.first.frame.width, 120, accuracy: 0.5)
        XCTAssertEqual(after.second.frame.width, fallbackWidth, accuracy: 0.5)
        XCTAssertEqual(after.first.frame.minY, after.second.frame.minY, accuracy: 0.5)
        XCTAssertEqual(after.second.frame.minX - after.first.frame.maxX, gap, accuracy: 0.5)
        XCTAssertEqual(originalRowHeight - updated.cell.bounds.height, rowHeight + gap, accuracy: 1)

        updated.body.setLayoutWidth(250)
        XCTAssertEqual(after.second.frame.minY - after.first.frame.minY, rowHeight + gap, accuracy: 0.5)
        updated.body.setLayoutWidth(updated.body.bounds.width)
    }

    private func outgoingBubble(containing tile: TranscriptImageTile) throws -> UIView {
        var ancestor = tile.superview
        while let view = ancestor, view.backgroundColor != AppColors.nativeBlue { ancestor = view.superview }
        let bubble = try XCTUnwrap(ancestor, "Even the undownloaded tile must be inside the blue surface")
        XCTAssertGreaterThan(bubble.layer.cornerRadius, 0)
        XCTAssertTrue(bubble.bounds.contains(tile.convert(tile.bounds, to: bubble)))
        return bubble
    }

    func testOutgoingBubbleContainsCaptionAndDeferredTilesThroughDownload() async throws {
        let (window, table, coordinator) = mount()
        defer { coordinator.detach(table); window.isHidden = true }
        let portrait = UUID(), panorama = UUID()
        let message: RemoteJSON = .object(["id": .string("input"), "role": .string("user"), "text": .string("**Screenshot**"),
            "images": .array([.object(["id": .string(portrait.uuidString), "width": .number(100), "height": .number(400)]),
                              .object(["id": .string(panorama.uuidString), "width": .number(400), "height": .number(100)])])])
        let png = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 80)).pngData { $0.fill(CGRect(x: 0, y: 0, width: 20, height: 80)) }
        var downloads: [MarkdownImageSource] = []
        coordinator.imageData = { _, _, source, cacheOnly in
            if cacheOnly { return nil }
            downloads.append(source); return (png, "image/png")
        }
        coordinator.update(conversationID: "fixture", snapshot: .object(["id": .string("fixture"), "messages": .array([message])]),
                           showsThinkingIndicator: false, viewState: TranscriptViewState(generation: 0), table: table)
        try await settle(table)
        let cell = try XCTUnwrap(table.visibleCells.first)
        func descendants(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(descendants) }
        let tiles = descendants(cell).compactMap { $0 as? TranscriptImageTile }
        XCTAssertEqual(tiles.count, 2)
        let first = try XCTUnwrap(tiles.first), bubble = try outgoingBubble(containing: first)
        let caption = try XCTUnwrap(descendants(bubble).compactMap { $0 as? MessagePasteTextView }.first)
        XCTAssertEqual(caption.text, "**Screenshot**")
        XCTAssertLessThan(caption.convert(caption.bounds, to: bubble).maxY, first.convert(first.bounds, to: bubble).minY)
        XCTAssertEqual(bubble.convert(bubble.bounds, to: cell).maxX, cell.bounds.width - TranscriptMessageStyle.rowInset, accuracy: 1)
        for tile in tiles {
            XCTAssertTrue(try outgoingBubble(containing: tile) === bubble)
            XCTAssertEqual(tile.accessibilityValue, "Download image")
        }
        XCTAssertGreaterThan(first.bounds.height, MarkdownImageLayout.previewHeight)
        XCTAssertLessThan(first.bounds.height, table.bounds.height / 2)
        XCTAssertEqual(first.bounds.width / first.bounds.height, 0.25, accuracy: 0.01)
        XCTAssertTrue(downloads.isEmpty)
        let center = first.convert(CGPoint(x: first.bounds.midX, y: first.bounds.midY), to: cell)
        XCTAssertTrue(cell.hitTest(center, with: nil) is UIButton)
        // The hostless runner cannot dispatch UIControl actions; activate the same load path directly.
        XCTAssertTrue(first.accessibilityActivate())
        try await settle(table)
        XCTAssertEqual(downloads, [.asset(portrait)])
        let menu = try XCTUnwrap(first.interactions.compactMap { $0 as? UIContextMenuInteraction }.first)
        XCTAssertNotNil(first.contextMenuInteraction(menu, configurationForMenuAtLocation: .zero))
        XCTAssertEqual(first.accessibilityCustomActions?.map(\.name), ["Save Image to Files", "Save Image to Photos"])
        XCTAssertTrue(try outgoingBubble(containing: first) === bubble)
    }

    func testPhotosActionUsesDisplayedOriginalAndRechecksGenerationAfterAuthorization() async throws {
        let (window, table, coordinator) = mount()
        defer { coordinator.detach(table); window.isHidden = true }
        let id = UUID(), size = CGSize(width: 1400, height: 100)
        let png = UIGraphicsImageRenderer(size: size).pngData { $0.fill(CGRect(origin: .zero, size: size)) }
        let message: RemoteJSON = .object(["id": .string("input"), "role": .string("user"),
            "images": .array([.object(["id": .string(id.uuidString)])])])
        let snapshot: RemoteJSON = .object(["id": .string("fixture"), "messages": .array([message])])
        var reads = 0, writes: [Data] = []
        var permission: CheckedContinuation<PHAuthorizationStatus, Never>?
        coordinator.imageData = { _, _, _, cacheOnly in
            XCTAssertTrue(cacheOnly); reads += 1; return (png, "image/png")
        }
        coordinator.photoSaver = TranscriptPhotoSaver(authorization: {
            await withCheckedContinuation { permission = $0 }
        }, addPhoto: { writes.append($0) })
        func publish(generation: Int) {
            coordinator.update(conversationID: "fixture", snapshot: snapshot, showsThinkingIndicator: false,
                               viewState: TranscriptViewState(generation: generation), table: table)
        }
        publish(generation: 0)
        try await settle(table)
        func findTile(_ view: UIView) -> TranscriptImageTile? {
            if let tile = view as? TranscriptImageTile { return tile }
            return view.subviews.compactMap(findTile).first
        }
        let tile = try XCTUnwrap(findTile(table))
        let action = try XCTUnwrap(tile.accessibilityCustomActions?.first { $0.name == "Save Image to Photos" })
        XCTAssertNil(permission, "Displaying a cached image must not prompt")
        func startSave() async throws -> CheckedContinuation<PHAuthorizationStatus, Never> {
            XCTAssertEqual(action.actionHandler?(action), true)
            try await settle(table)
            defer { permission = nil }
            return try XCTUnwrap(permission)
        }
        try await startSave().resume(returning: .authorized)
        try await settle(table)
        XCTAssertEqual(writes, [png]); XCTAssertEqual(reads, 1)

        let delayed = try await startSave()
        publish(generation: 1) // Same row and source, but no longer the same owner.
        delayed.resume(returning: .authorized)
        try await settle(table)
        XCTAssertEqual(writes, [png]); XCTAssertEqual(action.actionHandler?(action), false)
    }

    func testPhotoSaveErrorsOfferFilesWithoutRequiringLibraryReadAccess() async {
        for status in [PHAuthorizationStatus.denied, .restricted, .authorized] {
            let saver = TranscriptPhotoSaver(authorization: { status }, addPhoto: { _ in
                XCTAssertEqual(status, .authorized, "Do not attempt a write without permission")
                throw RemoteFailure("Library unavailable.")
            })
            do {
                try await saver.save(Data([1]), isCurrent: { true })
                XCTFail("Expected an actionable failure")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("Save Image to Files"))
                if status == .denied { XCTAssertTrue(error.localizedDescription.contains("Settings")) }
                if status == .authorized { XCTAssertTrue(error.localizedDescription.contains("Library unavailable")) }
            }
        }
    }

    func testImageRowsUseLocalCacheAndScopedMetadataUntilActivated() async throws {
        let (window, table, coordinator) = mount()
        defer { coordinator.detach(table); window.isHidden = true }
        let id = UUID(), asset = MarkdownImageSource.asset(id)
        let workspace = MarkdownImageSource.workspace("docs/chart.png")
        let messages: [RemoteJSON] = [
            .object(["id": .string("input"), "role": .string("user"), "images": .array([.object([
                "id": .string(id.uuidString), "name": .string("Upload"), "width": .number(120), "height": .number(160)
            ])])]),
            .object(["id": .string("reply"), "role": .string("assistant"), "text": .string(
                "![Echo](asset:\(id.uuidString)) ![Chart](docs/chart.png)")])
        ]
        var cacheChecks: [String: Set<MarkdownImageSource>] = [:]
        var downloads: [MarkdownImageSource] = [], metadata: [MarkdownImageSource] = []
        var cancelled = false
        coordinator.imageData = { cid, message, source, cacheOnly in
            XCTAssertEqual(cid, "fixture")
            if cacheOnly { cacheChecks[message, default: []].insert(source); return nil }
            XCTAssertEqual(message, "reply"); downloads.append(source)
            defer { cancelled = Task.isCancelled }
            try await Task.sleep(for: .seconds(30))
            return nil
        }
        coordinator.imageRatio = { cid, message, source in
            XCTAssertEqual(cid, "fixture"); XCTAssertEqual(message, "reply")
            metadata.append(source); return 0.5
        }
        coordinator.update(conversationID: "fixture", snapshot: .object(["id": .string("fixture"), "messages": .array(messages)]),
                           showsThinkingIndicator: false, viewState: TranscriptViewState(generation: 0), table: table)
        try await settle(table)
        func tiles(_ view: UIView) -> [TranscriptImageTile] {
            if let tile = view as? TranscriptImageTile { return [tile] }
            return view.subviews.flatMap(tiles)
        }
        let input = try XCTUnwrap(table.visibleCells.first { $0.accessibilityIdentifier == "transcript-message-input" })
        let reply = try XCTUnwrap(table.visibleCells.first { $0.accessibilityIdentifier == "transcript-message-reply" })
        let imageOnly = try XCTUnwrap(tiles(input).first), bubble = try outgoingBubble(containing: imageOnly)
        let insets = TranscriptMessageStyle.outgoingInsets
        XCTAssertEqual(bubble.bounds.width, imageOnly.bounds.width + insets.left + insets.right, accuracy: 1)
        XCTAssertEqual(bubble.bounds.height, imageOnly.bounds.height + insets.top + insets.bottom, accuracy: 1,
                       "An image-only bubble has no empty caption or inter-item gap")
        XCTAssertEqual(tiles(reply).map(\.frame.width), [120, 80], "The markdown asset has no duplicate footer tile")
        XCTAssertEqual(cacheChecks, ["input": [asset], "reply": [asset, workspace]])
        XCTAssertEqual(Set(metadata), [workspace]); XCTAssertTrue(downloads.isEmpty)
        let oldTile = try XCTUnwrap(tiles(reply).last)
        XCTAssertTrue(oldTile.accessibilityActivate())
        try await settle(table)
        XCTAssertEqual(downloads, [workspace])

        // The same message and source in a new generation must not inherit the pending load.
        coordinator.update(conversationID: "fixture", snapshot: .object(["id": .string("fixture"), "messages": .array(messages)]),
                           showsThinkingIndicator: false, viewState: TranscriptViewState(generation: 1), table: table)
        try await settle(table)
        XCTAssertTrue(cancelled)
        XCTAssertFalse(oldTile.accessibilityActivate())
        XCTAssertEqual(downloads, [workspace])
    }

    func testWorkspaceAndHTTPSMarkdownShowFallbackPlaceholders() {
        let source = "![Workspace screenshot](docs/screen%20shot.png) ![Remote screenshot](https://example.invalid/image.png)"
        let body = UIKitMarkdownView()
        body.update(MarkdownDocument.parse(source), source: source, width: 320)
        let previews = body.subviews.flatMap(\.subviews).filter { $0.accessibilityIdentifier == "markdown-image-placeholder" }
        XCTAssertEqual(previews.map(\.accessibilityLabel), ["Workspace screenshot", "Remote screenshot"])
        for preview in previews {
            XCTAssertEqual(preview.frame.width, MarkdownImageLayout.previewHeight * MarkdownImageLayout.fallbackAspectRatio, accuracy: 0.5)
            XCTAssertEqual(preview.accessibilityValue, "Preview unavailable")
        }
    }

    func testEarlierHistoryRequiresNativeRefreshAndRearmsAfterFailure() async throws {
        let (window, table, coordinator) = mount()
        defer { coordinator.detach(table); window.isHidden = true }
        update(coordinator, table)
        try await settle(table)
        var requests = 0
        func configure(hasEarlier: Bool = true) {
            table.configureEarlierHistory(conversationID: "fixture", hasEarlier: hasEarlier,
                                          loadEarlier: { requests += 1 })
        }
        configure()
        let refresh = try XCTUnwrap(table.refreshControl)
        table.beginReaderScroll()
        table.setContentOffset(CGPoint(x: 0, y: -table.adjustedContentInset.top), animated: false)
        table.readerDidScroll()
        table.endReaderScroll()
        try await settle(table)
        XCTAssertEqual(requests, 0, "Reaching the top or laying out must not request history")
        refresh.beginRefreshing()
        XCTAssertEqual(requests, 0, "Programmatic spinner changes must not request history")
        // Drive the target directly: the hostless runner cannot dispatch UIControl actions.
        table.pulledEarlierHistory()
        table.pulledEarlierHistory()
        try await settle(table) // An immediate failure can finish before SwiftUI renders anything.
        XCTAssertEqual(requests, 1, "One request per pull, even before the async task starts")
        XCTAssertFalse(refresh.isRefreshing)
        refresh.beginRefreshing()
        table.pulledEarlierHistory()
        try await settle(table)
        XCTAssertEqual(requests, 2, "A new deliberate pull may retry after failure")
        configure(hasEarlier: false)
        XCTAssertNil(table.refreshControl)
        refresh.beginRefreshing()
        table.pulledEarlierHistory()
        XCTAssertEqual(requests, 2, "Exhaustion must not request another page")
        XCTAssertFalse(refresh.isRefreshing)

        table.configureEarlierHistory(conversationID: "fixture", hasEarlier: true) {
            requests += 1
            try? await Task.sleep(for: .seconds(30))
        }
        refresh.beginRefreshing()
        table.pulledEarlierHistory()
        try await settle(table)
        XCTAssertTrue(refresh.isRefreshing)
        table.configureEarlierHistory(conversationID: "other", hasEarlier: true, loadEarlier: { requests += 1 })
        XCTAssertFalse(refresh.isRefreshing, "Switching conversations must end the old spinner")
        refresh.beginRefreshing()
        table.pulledEarlierHistory()
        try await settle(table)
        XCTAssertEqual(requests, 4, "A new conversation must not inherit the old request latch")
        XCTAssertFalse(refresh.isRefreshing)
    }

    func testEarlierPrependPreservesTopRowAfterSpinnerCompletion() async throws {
        let (window, table, coordinator) = mount()
        defer { coordinator.detach(table); window.isHidden = true }
        update(coordinator, table)
        try await settle(table)
        let (response, completeResponse) = AsyncStream<Void>.makeStream()
        defer { completeResponse.finish() }
        table.configureEarlierHistory(conversationID: "fixture", hasEarlier: true) {
            for await _ in response { }
        }
        table.beginReaderScroll()
        table.setContentOffset(CGPoint(x: 0, y: -table.adjustedContentInset.top), animated: false)
        table.endReaderScroll()
        try await settle(table)
        let before = try XCTUnwrap(table.rowTop?("history-1")) - table.contentOffset.y
        let refresh = try XCTUnwrap(table.refreshControl)
        refresh.beginRefreshing()
        table.pulledEarlierHistory()
        let older: RemoteJSON = .object(["id": .string("older"), "role": .string("user"),
                                        "text": .string(String(repeating: "Earlier history\n", count: 20))])
        let prepended: RemoteJSON = .object(["id": .string("fixture"),
                                            "messages": .array([older] + snapshot()["messages"].array)])
        table.configureEarlierHistory(conversationID: "fixture", hasEarlier: false, loadEarlier: {})
        coordinator.update(conversationID: "fixture", snapshot: prepended,
                           showsThinkingIndicator: false,
                           viewState: TranscriptViewState(generation: 0), table: table)
        try await settle(table)
        XCTAssertTrue(refresh.isRefreshing, "Keep the spinner attached even for the final page")
        XCTAssertNil(table.rowTop?("older"), "Do not move rows while the refresh inset is active")
        completeResponse.finish()
        try await settle(table)
        XCTAssertFalse(refresh.isRefreshing)
        XCTAssertNil(table.refreshControl)
        XCTAssertNotNil(table.rowTop?("older"))
        XCTAssertEqual(table.scrollState.intent, .reading)
        XCTAssertEqual(try XCTUnwrap(table.rowTop?("history-1")) - table.contentOffset.y, before, accuracy: 1)
    }

    func testLayoutAtBottomIsNotReaderReentryButExplicitScrollIs() async throws {
        let (window, table, coordinator) = mount()
        defer { coordinator.detach(table); window.isHidden = true }
        update(coordinator, table)
        try await settle(table)
        XCTAssertNotNil(table.rowTop?("tool-run:result-first"))
        XCTAssertNil(table.rowTop?(toolID))
        try await settle(table)
        table.beginReaderScroll()
        let bottom = TranscriptScrollGeometry.bottom(contentHeight: table.contentSize.height, viewportHeight: table.bounds.height,
                                                       topInset: table.adjustedContentInset.top, bottomInset: table.adjustedContentInset.bottom)
        table.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
        table.readerDidScroll() // UIKit bounds/layout callback, not a finger movement.
        table.endReaderScroll()
        XCTAssertEqual(table.scrollState.intent, .reading)
        // The state receives explicit bottom reentry only after the native gesture gate.
        table.scrollState.readerScrolled(towardLatest: true, atBottom: true)
        table.scheduleAlignment()
        try await settle(table)
        let end = table.contentSize.height - table.contentOffset.y
        update(coordinator, table, lines: 90)
        try await settle(table)
        XCTAssertEqual(table.scrollState.intent, .latest)
        XCTAssertEqual(table.contentSize.height - table.contentOffset.y, end, accuracy: 1)
    }

    func testQueuedPromotionKeepsReadingOffsetOrFollowsTheBottom() async throws {
        for reading in [true, false] {
            let (window, table, coordinator) = mount()
            defer { coordinator.detach(table); window.isHidden = true }
            let history = snapshot()["messages"].array
            let queuedID = "local-queued"
            let queued: RemoteJSON = .object(["id": .string(queuedID), "role": .string("user"), "text": .string("Queued input")])
            let reply: RemoteJSON = .object(["id": .string("reply"), "role": .string("assistant"), "text": .string("First chunk")])
            func publish(messages: [RemoteJSON], pending: [RemoteJSON], clearance: CGFloat) {
                table.contentInset.bottom = clearance
                coordinator.update(conversationID: "fixture", snapshot: .object([
                    "id": .string("fixture"), "messages": .array(messages), "pendingInput": .array(pending)
                ]), showsThinkingIndicator: false,
                   viewState: TranscriptViewState(generation: 0), table: table)
            }
            publish(messages: history, pending: [queued], clearance: 170)
            try await settle(table)
            XCTAssertNil(table.rowTop?(queuedID))
            let before: TranscriptViewportAnchor?
            if reading {
                table.beginReaderScroll()
                table.scrollToRow(at: IndexPath(row: 7, section: 0), at: .top, animated: false)
                table.layoutIfNeeded()
                table.setContentOffset(CGPoint(x: 0, y: table.contentOffset.y + 12), animated: false)
                table.layoutIfNeeded()
                table.endReaderScroll()
                try await settle(table)
                before = try XCTUnwrap(table.readingPosition?())
            } else { before = nil }
            publish(messages: history + [queued, reply], pending: [], clearance: 90)
            try await settle(table)

            XCTAssertNotNil(table.rowTop?(queuedID))
            XCTAssertNil(table.scrollState.reservedTurnID)
            if let before {
                XCTAssertEqual(table.scrollState.intent, .reading)
                let after = try XCTUnwrap(table.readingPosition?())
                XCTAssertEqual(after.rowID, before.rowID)
                XCTAssertEqual(after.offset, before.offset, accuracy: 1)
            } else {
                XCTAssertEqual(table.scrollState.intent, .latest)
                let bottom = TranscriptScrollGeometry.bottom(contentHeight: table.contentSize.height, viewportHeight: table.bounds.height,
                                                              topInset: table.adjustedContentInset.top, bottomInset: table.adjustedContentInset.bottom)
                XCTAssertEqual(table.contentOffset.y, bottom, accuracy: 1)
            }
        }
    }

    func testThinkingLayersStayExactBlueAcrossTintAndAppearanceChanges() async throws {
        let (window, table, coordinator) = mount()
        defer { coordinator.detach(table); window.isHidden = true }
        update(coordinator, table, thinking: true)
        try await settle(table)
        func dots(_ view: UIView) -> [CALayer] {
            (view.layer.sublayers ?? []).filter { $0.bounds.width == 2.5 && $0.bounds.height == 2.5 }
                + view.subviews.flatMap { dots($0) }
        }
        let blue = UIColor(red: 0, green: 122.0 / 255, blue: 1, alpha: 1).cgColor
        for style in [UIUserInterfaceStyle.light, .dark] {
            table.overrideUserInterfaceStyle = style
            table.tintColor = .systemRed
            try await settle(table)
            let layers = dots(try XCTUnwrap(table.tableFooterView))
            XCTAssertEqual(layers.count, 30)
            XCTAssertEqual(layers.filter { $0.backgroundColor == blue }.count, 15)
        }
        update(coordinator, table, thinking: false)
        try await settle(table)
        XCTAssertTrue(table.tableFooterView.map { dots($0).isEmpty } ?? true)
    }
}

@MainActor final class MobileIllustrationTests: XCTestCase {
    private let pixel = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGPgEpEDAABoAD1UCKP3AAAAAElFTkSuQmCC"

    // Hostless UIWindow has no UIWindowScene; drive scene transitions explicitly.
    private struct TestScene: View {
        var board: MobileIllustration
        var phase: ScenePhase = .active
        var body: some View { board.environment(\.scenePhase, phase) }
    }

    private func mount(_ source: String, names: [String] = [], phase: ScenePhase = .active,
                       load: @escaping IllustrationImageLoader = { _, _ in nil }) throws -> UIWindow {
        try mount(MobileIllustration(source: source, imageNames: names, loadImage: load), phase: phase)
    }

    private func mount(_ board: MobileIllustration, phase: ScenePhase = .active) throws -> UIWindow {
        guard #available(iOS 18.4, *) else { throw XCTSkip("Earlier iOS versions use the read-only preview") }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: TestScene(board: board, phase: phase))
        window.makeKeyAndVisible()
        return window
    }

    private func waitForText(_ text: String, in window: UIWindow) async throws -> WKWebView {
        var observed = "No loaded WebKit view"
        let deadline = ContinuousClock.now + .seconds(10)
        repeat {
            window.layoutIfNeeded()
            if let web = webView(in: window), !web.isLoading, let url = web.url {
                guard web.configuration.defaultWebpagePreferences.allowsContentJavaScript else {
                    observed = "Renderer selected the read-only preview at \(url)"
                    break
                }
                // Find searches the rendered guest without same-origin access or a native bridge.
                if try await web.find(text, configuration: WKFindConfiguration()).matchFound { return web }
                observed = "No match in \(url)"
            }
            try await Task.sleep(for: .milliseconds(50))
        } while ContinuousClock.now < deadline
        return try XCTUnwrap(nil as WKWebView?, "Expected '\(text)'; \(observed)")
    }

    func testOpenDataAcceptsOnlyPublishedOrDeliveredValidatedRasterBytes() async throws {
        let expected = try XCTUnwrap(Data(base64Encoded: String(pixel.dropFirst("data:image/png;base64,".count))))
        let embedded = await IllustrationRaster.openData(pixel, source: "<img src='\(pixel)'>", delivered: [:])
        let delivered = await IllustrationRaster.openData(pixel, source: "<img>", delivered: ["tile": pixel])
        let unknown = await IllustrationRaster.openData(pixel, source: "<img>", delivered: [:])
        let spoof = pixel.replacingOccurrences(of: "image/png", with: "image/jpeg")
        let invalid = await IllustrationRaster.openData(spoof, source: spoof, delivered: [:])
        XCTAssertEqual(embedded, expected)
        XCTAssertEqual(delivered, expected)
        XCTAssertNil(unknown)
        XCTAssertNil(invalid)
    }

    func testSyntheticImageTapCannotOpenOrCauseAnotherRead() async throws {
        let opened = expectation(description: "Guest cannot open the native viewer")
        opened.isInverted = true
        var reads: [Bool] = []
        let window = try mount(MobileIllustration(source: """
            <!doctype html><img data-exec-source="tile" width="40" height="40"><output></output><script>
              const img = document.querySelector('img');
              img.onload = () => {
                const rect = img.getBoundingClientRect();
                img.dispatchEvent(new MouseEvent('click', {bubbles:true, detail:1, button:0, clientX:rect.x+1, clientY:rect.y+1}));
                if (!window.webkit?.messageHandlers?.openImage) document.querySelector('output').textContent = 'Attempted tap';
              };
            </script>
            """, imageNames: ["tile"], loadImage: { [pixel] _, cacheOnly in
                reads.append(cacheOnly); return pixel
            }, onOpenImage: { _, _, _, _ in opened.fulfill() }))
        defer { window.isHidden = true }
        _ = try await waitForText("Attempted tap", in: window)
        await fulfillment(of: [opened], timeout: 0.3)
        XCTAssertEqual(reads, [true])
    }

    func testAuditBoardDeliversCacheHitsAndAutomaticallyFetchesOnlyTheMissOnce() async throws {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1))
        let jpeg = "data:image/jpeg;base64," + renderer.jpegData(withCompressionQuality: 1) { context in
            UIColor.black.setFill(); context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        }.base64EncodedString()
        var calls: [String] = []
        let window = try mount("""
            <!doctype html><label>Group <select><option>Cached</option><option>Requested</option></select></label>
            <img id="legend" src="\(pixel)"><img id="tile" data-exec-source="requested">
            <canvas width="1" height="1"></canvas><output>Board ready</output>
            <script>
              const groups = {}, counts = {}, picker = document.querySelector('select');
              const ctx = document.querySelector('canvas').getContext('2d');
              function draw() {
                const key = picker.value.toLowerCase(), image = groups[key];
                if (!image || !legend.naturalWidth || (key === 'requested' && !tile.naturalWidth)) return;
                ctx.drawImage(key === 'requested' ? tile : image, 0, 0);
                document.querySelector('output').textContent = [key, counts[key], ...ctx.getImageData(0,0,1,1).data].join('/');
              }
              tile.onload = draw; picker.onchange = draw;
              addEventListener('load', () => addEventListener('exec-source', ({detail:{name,kind,value}}) => {
                if (kind !== 'image' || !value) return;
                counts[name] = (counts[name] || 0) + 1;
                const img = new Image(); img.onload = () => { groups[name] = img; draw() }; img.src = value;
              }));
              addEventListener('message', e => {
                if (e.data === 'select requested') { picker.selectedIndex = 1; picker.dispatchEvent(new Event('change')) }
              });
            </script>
            """, names: ["requested", "cached"]) { [pixel] name, cacheOnly in
                calls.append("\(name):\(cacheOnly)")
                return name == "cached" ? pixel : (cacheOnly ? nil : jpeg)
            }
        defer { window.isHidden = true }
        let web = try await waitForText("cached/1/10/20/30/255", in: window)
        _ = try await web.evaluateJavaScript("frames[0].postMessage('select requested', '*'); true")
        _ = try await waitForText("requested/1/0/0/0/255", in: window)
        XCTAssertEqual(calls, ["requested:true", "cached:true", "requested:false"])
    }

    func testInvalidSourcesDeliverNullAndRemoveThePlaceholderOnAutomaticLoad() async throws {
        let values = ["network": "https://example.invalid/image.png", "mismatch": pixel.replacingOccurrences(of: "image/png", with: "image/jpeg"),
                      "invalid": "data:image/png;base64,bm90LWFuLWltYWdl", "oversized": "data:image/png;base64," + String(repeating: "A", count: 2_800_000)]
        let window = try mount("""
            <!doctype html><img data-exec-source="invalid" src="\(pixel)"><output>Empty</output><script>
              const failed = new Set();
              addEventListener('exec-source', ({detail}) => {
                if (detail.kind === 'image' && detail.value === null) failed.add(detail.name);
                if (failed.size === 4 && !document.querySelector('img').hasAttribute('src'))
                  document.querySelector('output').textContent = 'Sources unavailable';
              });
            </script>
            """, names: values.keys.sorted()) { name, cacheOnly in cacheOnly ? nil : values[name] }
        defer { window.isHidden = true }
        _ = try await waitForText("Sources unavailable", in: window)
    }

    func testRetainedOffscreenBoardWaitsForVisibilityAndUsesOnlyCache() async throws {
        var calls: [Bool] = []
        let window = try mount("""
            <!doctype html><output>Board ready</output><script>
              let count = 0;
              addEventListener('exec-source', () => document.querySelector('output').textContent = 'Events: ' + ++count);
            </script>
            """, names: ["tile"]) { [pixel] _, cacheOnly in calls.append(cacheOnly); return pixel }
        defer { window.isHidden = true }
        let host = try XCTUnwrap(window.rootViewController)
        let root = UIViewController(), table = UITableView(frame: window.bounds)
        root.view = table; window.rootViewController = root
        root.addChild(host)
        table.tableHeaderView = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 1600))
        host.view.frame = CGRect(x: 0, y: 1100, width: 390, height: 180)
        table.addSubview(host.view); host.didMove(toParent: root)
        _ = try await waitForText("Board ready", in: window)
        XCTAssertEqual(calls, [])
        table.setContentOffset(CGPoint(x: 0, y: 720), animated: false)
        _ = try await waitForText("Events: 1", in: window)
        table.setContentOffset(.zero, animated: false)
        table.setContentOffset(CGPoint(x: 0, y: 720), animated: false)
        _ = try await waitForText("Events: 1", in: window)
        XCTAssertEqual(calls, [true])
    }

    func testInactiveSceneCancelsReadAndDoesNotReplayItOnActivation() async throws {
        let started = expectation(description: "Miss requested"), cancelled = expectation(description: "Read cancelled")
        var pending: CheckedContinuation<String?, Never>?
        var calls: [Bool] = []
        let window = try mount("""
            <!doctype html><output>Ready</output><script>
              let count = 0; addEventListener('exec-source', () => ++count);
              addEventListener('message', () => document.querySelector('output').textContent = 'Delivered: ' + count);
            </script>
            """, names: ["tile"], phase: .inactive) { _, cacheOnly in
                calls.append(cacheOnly)
                if cacheOnly { return nil }
                return await withTaskCancellationHandler {
                    await withCheckedContinuation { pending = $0; started.fulfill() }
                } onCancel: { cancelled.fulfill() }
            }
        defer { window.isHidden = true; pending?.resume(returning: nil) }
        let host = try XCTUnwrap(window.rootViewController as? UIHostingController<TestScene>)
        let web = try await waitForText("Ready", in: window)
        XCTAssertTrue(calls.isEmpty)
        host.rootView.phase = .active
        await fulfillment(of: [started], timeout: 5)
        host.rootView.phase = .inactive
        await fulfillment(of: [cancelled], timeout: 5)
        host.rootView.phase = .active
        try XCTUnwrap(pending).resume(returning: pixel); pending = nil
        _ = try await web.evaluateJavaScript("frames[0].postMessage('report', '*'); true")
        _ = try await waitForText("Delivered: 0", in: window)
        XCTAssertEqual(calls, [true, false])
    }

    func testReplacingPublicationCancelsAnInFlightAutomaticRead() async throws {
        var pending: CheckedContinuation<String?, Never>?
        var cancelled: Bool?
        var requested: [String] = []
        let window = try mount("<!doctype html><p>First publication</p>", names: ["first", "second"]) { name, cacheOnly in
            if cacheOnly { return nil }
            requested.append(name)
            let value = await withCheckedContinuation { pending = $0 }
            cancelled = Task.isCancelled
            return value
        }
        defer { window.isHidden = true; pending?.resume(returning: nil) }
        let deadline = ContinuousClock.now + .seconds(5)
        while pending == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let host = try XCTUnwrap(window.rootViewController as? UIHostingController<TestScene>)
        host.rootView.board = MobileIllustration(source: "<!doctype html><p>Replacement publication</p>")
        _ = try await waitForText("Replacement publication", in: window)
        try XCTUnwrap(pending).resume(returning: pixel); pending = nil
        let resumed = ContinuousClock.now + .seconds(2)
        while cancelled == nil && ContinuousClock.now < resumed { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(cancelled, true)
        XCTAssertEqual(requested, ["first"])
    }

    func testAuthoredScriptUpdatesButtonAndClickChangesItsLabel() async throws {
        let window = try mount("""
            <!doctype html><button style="position:fixed;inset:0">Loading</button>
            <script>
              const button = document.querySelector('button');
              button.textContent = 'Counter ready';
              button.addEventListener('click', () => button.textContent = 'Count is one');
              addEventListener('message', e => { if (e.data === 'press') button.click() });
            </script>
            """)
        defer { window.isHidden = true }
        let web = try await waitForText("Counter ready", in: window)
        // A DOM click alone would pass with UIKit interaction disabled or SwiftUI
        // swallowing touches. The button fills the guest; hit-test at its center.
        let center = web.convert(CGPoint(x: web.bounds.midX, y: web.bounds.midY), to: window)
        let hit = try XCTUnwrap(window.hitTest(center, with: nil))
        XCTAssertTrue(hit.isDescendant(of: web), "Expected WebKit to receive touches over the button")
        _ = try await web.evaluateJavaScript("frames[0].postMessage('press', '*'); true")
        _ = try await waitForText("Count is one", in: window)
    }

    func testGuestIsIsolatedAndRemainsUsableAfterBlockedNavigation() async throws {
        let window = try mount("""
            <!doctype html><output></output><a href="about:blank">Leave</a>
            <script>
              const status = document.querySelector('output');
              const probe = 'https://127.0.0.1:0/offline-test';
              let noParentAccess = false;
              try { void parent.document } catch (e) { noParentAccess = e.name === 'SecurityError' }
              const violation = new Promise(resolve => {
                document.addEventListener('securitypolicyviolation', e => {
                  if (e.effectiveDirective === 'connect-src') resolve();
                });
              });
              Promise.all([violation, fetch(probe).then(() => false, () => true)]).then(([, rejected]) => {
                const noDirectTransport = [typeof RTCPeerConnection, typeof webkitRTCPeerConnection, typeof WebTransport]
                    .every(type => type === 'undefined');
                if (self !== top && self.origin === 'null' && noParentAccess && !window.webkit?.messageHandlers &&
                    noDirectTransport && rejected) status.textContent = 'Isolated and offline';
              });
              addEventListener('message', e => {
                if (e.data === 'navigate') {
                  document.querySelector('a').click();
                  setTimeout(() => status.textContent = 'Still in original guest', 200);
                }
              });
            </script>
            """)
        defer { window.isHidden = true }
        let web = try await waitForText("Isolated and offline", in: window)
        let shell = try XCTUnwrap(web.url)
        _ = try await web.evaluateJavaScript("frames[0].postMessage('navigate', '*'); true")
        let remaining = try await waitForText("Still in original guest", in: window)
        XCTAssertTrue(remaining === web)
        XCTAssertEqual(remaining.url, shell)
    }
}
