import XCTest
import UIKit
import ExecRemote
import ExecTranscript

/// Logic-test runner only: this target compiles the transcript, not the app,
/// RemoteStore or DeviceStore. No account, network, user defaults or screenshots.
@MainActor final class NativeTranscriptTests: XCTestCase {
    private let toolID = "tool:calls:second"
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
                           showsThinkingIndicator: thinking, descriptiveShellTitles: false,
                           viewState: TranscriptViewState(generation: 0), table: table)
    }
    private func settle(_ table: TranscriptTableView) async throws {
        // Flush diffable, SwiftUI measurement and the 0.2s follow animator.
        for _ in 0..<12 { table.layoutIfNeeded(); try await Task.sleep(for: .milliseconds(50)) }
    }
    private func headerY(_ table: TranscriptTableView) throws -> CGFloat {
        try XCTUnwrap(table.rowTop?(toolID)) - table.contentOffset.y
    }

    func testManagedMarkdownPlaceholdersWrapAndRemeasureWhenDimensionsArrive() async throws {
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
                               showsThinkingIndicator: false, descriptiveShellTitles: false,
                               viewState: TranscriptViewState(generation: 0), table: table)
        }
        func descendants(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap { descendants($0) } }
        func mountedReply() throws -> (cell: UITableViewCell, body: UIKitMarkdownView) {
            let cell = try XCTUnwrap(table.visibleCells.first { $0.accessibilityIdentifier == "transcript-message-reply" })
            return (cell, try XCTUnwrap(descendants(cell).compactMap { $0 as? UIKitMarkdownView }.first))
        }
        func previews(_ body: UIKitMarkdownView) throws -> (first: UIView, second: UIView) {
            let views = descendants(body).filter { $0.accessibilityIdentifier == "markdown-image-placeholder" }
            XCTAssertEqual(views.count, 2, "Inline and unsupported references should not have placeholders")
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
            XCTAssertEqual(view.accessibilityTraits, .image)
            XCTAssertEqual(view.accessibilityValue, "Preview unavailable")
            XCTAssertTrue(view.gestureRecognizers?.isEmpty ?? true)
            let glyph = try XCTUnwrap(view.subviews.first as? UIImageView)
            XCTAssertNotNil(glyph.image)
            XCTAssertEqual(glyph.center.x, view.bounds.midX, accuracy: 0.5)
            XCTAssertEqual(glyph.center.y, view.bounds.midY, accuracy: 0.5)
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
        func configure(_ loading: Bool, hasEarlier: Bool = true) {
            table.configureEarlierHistory(conversationID: "fixture", hasEarlier: hasEarlier,
                                          isLoadingEarlier: loading, loadEarlier: { requests += 1 })
        }
        configure(false)
        let refresh = try XCTUnwrap(table.refreshControl)
        table.beginReaderScroll()
        table.setContentOffset(CGPoint(x: 0, y: -table.adjustedContentInset.top), animated: false)
        table.readerDidScroll()
        table.endReaderScroll()
        try await settle(table)
        XCTAssertEqual(requests, 0, "Reaching the top or laying out must not request history")
        refresh.beginRefreshing()
        XCTAssertEqual(requests, 0, "Programmatic spinner changes must not request history")
        // Drive the native control target directly: this hostless test runner
        // has no UIApplication to dispatch UIControl.sendActions.
        table.pulledEarlierHistory()
        table.pulledEarlierHistory()
        XCTAssertEqual(requests, 1, "Latch before the store publishes its loading flag")
        configure(true)
        table.pulledEarlierHistory()
        XCTAssertEqual(requests, 1)
        XCTAssertTrue(refresh.isRefreshing)
        configure(false) // Failure: unchanged snapshot, still has earlier history.
        XCTAssertFalse(refresh.isRefreshing)
        refresh.beginRefreshing()
        table.pulledEarlierHistory()
        XCTAssertEqual(requests, 2, "A new deliberate pull may retry after failure")
        configure(true)
        configure(false, hasEarlier: false)
        XCTAssertFalse(refresh.isRefreshing)
        XCTAssertNil(table.refreshControl)
        refresh.beginRefreshing()
        table.pulledEarlierHistory()
        XCTAssertEqual(requests, 2, "Exhaustion must not request another page")
        XCTAssertFalse(refresh.isRefreshing)
        configure(false)
        refresh.beginRefreshing()
        table.pulledEarlierHistory()
        configure(true)
        table.configureEarlierHistory(conversationID: "other", hasEarlier: true,
                                      isLoadingEarlier: false, loadEarlier: { requests += 1 })
        XCTAssertFalse(refresh.isRefreshing, "Switching conversations must end the old spinner")
        refresh.beginRefreshing()
        table.pulledEarlierHistory()
        XCTAssertEqual(requests, 4, "A new conversation must not inherit the old request latch")
        table.stopEarlierHistory()
        XCTAssertFalse(refresh.isRefreshing)
        XCTAssertNil(table.refreshControl)
    }

    func testEarlierPrependPreservesTopRowAfterSpinnerCompletion() async throws {
        let (window, table, coordinator) = mount()
        defer { coordinator.detach(table); window.isHidden = true }
        update(coordinator, table)
        try await settle(table)
        table.configureEarlierHistory(conversationID: "fixture", hasEarlier: true,
                                      isLoadingEarlier: false, loadEarlier: {})
        table.beginReaderScroll()
        table.setContentOffset(CGPoint(x: 0, y: -table.adjustedContentInset.top), animated: false)
        table.endReaderScroll()
        try await settle(table)
        let before = try XCTUnwrap(table.rowTop?("history-1")) - table.contentOffset.y
        let refresh = try XCTUnwrap(table.refreshControl)
        refresh.beginRefreshing()
        table.pulledEarlierHistory()
        table.configureEarlierHistory(conversationID: "fixture", hasEarlier: true,
                                      isLoadingEarlier: true, loadEarlier: {})
        let older: RemoteJSON = .object(["id": .string("older"), "role": .string("user"),
                                        "text": .string(String(repeating: "Earlier history\n", count: 20))])
        let prepended: RemoteJSON = .object(["id": .string("fixture"),
                                            "messages": .array([older] + snapshot()["messages"].array)])
        table.configureEarlierHistory(conversationID: "fixture", hasEarlier: false,
                                      isLoadingEarlier: false, loadEarlier: {})
        coordinator.update(conversationID: "fixture", snapshot: prepended,
                           showsThinkingIndicator: false, descriptiveShellTitles: false,
                           viewState: TranscriptViewState(generation: 0), table: table)
        try await settle(table)
        XCTAssertFalse(refresh.isRefreshing)
        XCTAssertEqual(table.scrollState.intent, .reading)
        XCTAssertEqual(try XCTUnwrap(table.rowTop?("history-1")) - table.contentOffset.y, before, accuracy: 1)
    }

    func testGroupedDisclosureAnchorsThroughStreamingInsetsAndCollapse() async throws {
        let (window, table, coordinator) = mount()
        defer { coordinator.detach(table); window.isHidden = true }
        update(coordinator, table)
        try await settle(table)
        XCTAssertEqual(table.scrollState.intent, .latest)
        let y = try headerY(table)
        coordinator.setExpanded(true, rowID: toolID, table: table)
        try await settle(table)
        XCTAssertEqual(table.scrollState.intent, .reading)
        XCTAssertEqual(try headerY(table), y, accuracy: 1)
        XCTAssertGreaterThan(table.contentSize.height - table.contentOffset.y, table.bounds.height + 300)
        update(coordinator, table, lines: 80)
        try await settle(table)
        XCTAssertEqual(try headerY(table), y, accuracy: 1)
        table.contentInset.bottom = 300 // Keyboard/composer clearance.
        try await settle(table)
        XCTAssertEqual(try headerY(table), y, accuracy: 1)
        XCTAssertEqual(table.scrollState.intent, .reading)
        table.contentInset.bottom = 0
        coordinator.setExpanded(false, rowID: toolID, table: table)
        try await settle(table)
        XCTAssertEqual(table.scrollState.intent, .reading)
        coordinator.setExpanded(true, rowID: toolID, table: table)
        try await settle(table)
        XCTAssertEqual(try headerY(table), y, accuracy: 1, "Clamping on collapse must not rearm following")
    }

    func testLayoutAtBottomIsNotReaderReentryButExplicitScrollIs() async throws {
        let (window, table, coordinator) = mount()
        defer { coordinator.detach(table); window.isHidden = true }
        update(coordinator, table)
        try await settle(table)
        coordinator.setExpanded(true, rowID: toolID, table: table)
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
                ]), showsThinkingIndicator: false, descriptiveShellTitles: false,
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

    func testToolResultsPaintThroughTheLastRowAtFirstThinkingFooter() async throws {
        typealias Host = (window: UIWindow, table: TranscriptTableView, coordinator: NativeTranscript.Coordinator)
        let history = snapshot(lines: 1)["messages"].array.filter { $0["role"].string == "user" }
        func publish(_ host: Host, completed: Int, active: String? = nil, thinking: Bool = false) {
            var messages = history
            for (index, id) in ["Amber", "Cobalt", "Violet"].enumerated() where index < completed || id == active {
                let call: RemoteJSON = .object(["id": .string(id), "name": .string("web_search"),
                                                "arguments": .object(["query": .string("Ask \(id)")])])
                messages.append(.object(["id": .string("turn-\(id)"), "role": .string("assistant"), "calls": .array([call])]))
                if index < completed {
                    messages.append(.object(["id": .string("result-\(id)"), "role": .string("tool"), "callID": .string(id),
                                             "outcome": .string("completed"), "text": .string("Found \(id)"),
                                             "details": .object(["type": .string("search"), "result": .object(["query": .string("Found \(id)")])])]))
                }
            }
            let state: RemoteJSON = .object(["id": .string("fixture"), "messages": .array(messages),
                                             "activeToolCallID": active.map(RemoteJSON.string) ?? .null])
            host.coordinator.update(conversationID: "fixture", snapshot: state, showsThinkingIndicator: thinking,
                                    descriptiveShellTitles: false, viewState: TranscriptViewState(generation: 0), table: host.table)
        }
        // Compare the text strip of the mounted cell, excluding the animated spinner.
        // A fresh terminal cell on the same simulator is the reference, not a golden image.
        func titlePixels(_ cell: UITableViewCell) throws -> Data {
            let width = Int(cell.bounds.width), height = Int(cell.bounds.height)
            guard width > 128, height > 16 else { XCTFail("Empty tool group: \(cell.bounds)"); return Data() }
            let ctx = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
            ctx.setFillColor(gray: 1, alpha: 1); ctx.fill(cell.bounds)
            ctx.translateBy(x: 0, y: CGFloat(height)); ctx.scaleBy(x: 1, y: -1)
            cell.layer.render(in: ctx)
            let bytes = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
            // Just inside the group's 16pt sides and 6pt bottom margin: a blank band
            // or a square cutoff would paint all three samples the same color.
            let bottom = bytes.advanced(by: (height - 7) * width)
            XCTAssertGreaterThan(bottom[17], bottom[width / 2]); XCTAssertGreaterThan(bottom[width - 18], bottom[width / 2])
            var strip = Data()
            for y in 0..<height { strip.append(bytes.advanced(by: y * width + 64), count: width - 128) }
            return strip
        }
        func group(_ host: Host) throws -> UITableViewCell {
            try XCTUnwrap(host.table.visibleCells.first { $0.reuseIdentifier == "tool" })
        }
        let live: Host = mount()
        defer { live.coordinator.detach(live.table); live.window.isHidden = true }
        live.window.overrideUserInterfaceStyle = .light
        live.table.separatorStyle = .none
        publish(live, completed: 0, active: "Amber"); try await settle(live.table)
        let pending = try titlePixels(group(live))
        publish(live, completed: 1); try await settle(live.table)
        let result = try titlePixels(group(live))
        XCTAssertEqual(pending.count, result.count)
        XCTAssertNotEqual(pending, result, "The same-sized header must change from Ask Amber to Found Amber")

        publish(live, completed: 1, active: "Cobalt")
        publish(live, completed: 2, active: "Violet")
        publish(live, completed: 3, thinking: true)
        // Check the first sized footer, without waiting for scrolling to settle or requesting another snapshot.
        for _ in 0..<125 {
            if (live.table.tableFooterView?.frame.height ?? 0) > 0 { break }
            try await Task.sleep(for: .milliseconds(8))
        }
        let cell = try group(live), pixels = try titlePixels(cell)
        let footer = try XCTUnwrap(live.table.tableFooterView)
        let dots = try XCTUnwrap(footer.subviews.first { $0.accessibilityIdentifier == "transcript-thinking" })
        XCTAssertEqual(footer.frame.height, 36, accuracy: 0.5)
        XCTAssertEqual(footer.frame.minY, cell.frame.maxY, accuracy: 0.5)
        XCTAssertEqual(dots.frame.minY, 10, accuracy: 0.5)

        let cold: Host = mount()
        defer { cold.coordinator.detach(cold.table); cold.window.isHidden = true }
        cold.window.overrideUserInterfaceStyle = .light
        cold.table.separatorStyle = .none
        publish(cold, completed: 3, thinking: true); try await settle(cold.table)
        XCTAssertEqual(pixels, try titlePixels(group(cold)), "All three result headers must already be painted when thinking appears")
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
