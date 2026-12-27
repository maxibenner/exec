import XCTest

/// All launches use the fake in-memory transport. Attachments are XCTest
/// artifacts, not a claim of physical-device or live-service visual validation.
@MainActor final class TranscriptUITests: XCTestCase {
    private func wait(_ predicate: NSPredicate, on element: XCUIElement, timeout: TimeInterval = 12) {
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: timeout), .completed)
    }
    private func launch(_ arguments: [String] = [], sessionID: String = "fixture-1") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--transcript-fixture"] + arguments
        app.launch()
        let session = app.buttons["session-\(sessionID)"]
        XCTAssertTrue(session.waitForExistence(timeout: 10))
        wait(NSPredicate(format: "enabled == true"), on: app.buttons["New Session"])
        session.tap()
        XCTAssertTrue(app.tables["native-transcript"].waitForExistence(timeout: 5))
        return app
    }
    private func capture(_ name: String, app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways
        add(attachment)
    }
    private func lightboxFixture() -> (XCUIApplication, XCUIElement) {
        let app = launch(["--transcript-lightbox"], sessionID: "00000000-0000-4000-8000-000000000001")
        let tile = app.cells["transcript-message-photo"].descendants(matching: .any)["transcript-image-tile"]
        wait(NSPredicate(format: "value == %@", "Download image"), on: tile)
        tile.tap() // Download first; only the second tap should open the lightbox.
        wait(NSPredicate(format: "exists == true AND (value == nil OR value == '')"), on: tile)
        return (app, tile)
    }

    func testImageLightboxControlsToggleWithoutChangingZoom() {
        let (app, tile) = lightboxFixture()
        tile.tap()
        let canvas = app.images["transcript-lightbox-image"]
        let close = app.buttons["transcript-lightbox-close"], share = app.buttons["transcript-lightbox-share"]
        XCTAssertTrue(canvas.waitForExistence(timeout: 5))
        XCTAssertFalse(close.exists)
        XCTAssertFalse(share.exists)
        let fit = canvas.value as? String
        canvas.doubleTap()
        wait(NSPredicate { _, _ in canvas.value as? String != fit }, on: canvas)
        let zoomed = canvas.value as? String
        XCTAssertFalse(close.exists, "A double tap must zoom without toggling controls")
        let center = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        center.tap()
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        XCTAssertTrue(share.isHittable)
        share.tap()
        let activity = app.otherElements["ActivityListView"]
        let stagedImage = activity.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Image-'")).firstMatch
        XCTAssertTrue(stagedImage.waitForExistence(timeout: 10), "Share the staged original rather than a screenshot")
        if app.otherElements["PopoverDismissRegion"].exists {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.95)).tap()
        } else {
            activity.swipeDown()
        }
        wait(NSPredicate(format: "exists == false"), on: activity)
        center.tap()
        wait(NSPredicate(format: "exists == false"), on: close)
        XCTAssertFalse(share.exists)
        XCTAssertEqual(canvas.value as? String, zoomed)
        center.tap()
        close.tap() // Programmatic zoom-out transition from the current magnification.
        wait(NSPredicate(format: "exists == true AND hittable == true"), on: tile)
    }

    func testImageLightboxZoomAndSwipeBackToThumbnail() {
        let (app, tile) = lightboxFixture()
        let table = app.tables["native-transcript"]
        let message = table.cells["transcript-message-photo"]
        let center = CGVector(dx: 0.5, dy: 0.5)

        func checkPreview(tapping image: XCUIElement, exerciseGestures: Bool = false) {
            wait(NSPredicate(format: "exists == true AND hittable == true"), on: image)
            image.coordinate(withNormalizedOffset: center).tap()
            let preview = app.descendants(matching: .any)["transcript-lightbox"]
            XCTAssertTrue(preview.waitForExistence(timeout: 10), "Expected image lightbox")
            XCTAssertEqual(preview.frame.height, app.frame.height, accuracy: 1)
            let canvas = preview.images["transcript-lightbox-image"]
            XCTAssertTrue(canvas.waitForExistence(timeout: 5))
            if exerciseGestures {
                let start = preview.coordinate(withNormalizedOffset: center)
                start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 28)),
                            withVelocity: .slow, thenHoldForDuration: 0.25)
                XCTAssertTrue(canvas.isHittable, "Releasing a short drag should keep the lightbox open")
                let fit = canvas.value as? String
                preview.pinch(withScale: 3, velocity: 2)
                wait(NSPredicate { _, _ in canvas.value as? String != fit }, on: canvas)
                let zoomedY = canvas.frame.minY
                preview.swipeDown() // While zoomed, this should pan rather than dismiss.
                XCTAssertTrue(canvas.isHittable)
                XCTAssertGreaterThan(canvas.frame.minY, zoomedY + 1)
                start.doubleTap() // Return to fit before initiating a dismissal.
                wait(NSPredicate { _, _ in canvas.value as? String == fit }, on: canvas)
            }
            preview.swipeDown()
            wait(NSPredicate(format: "exists == false"), on: preview)
            wait(NSPredicate(format: "exists == true AND hittable == true"), on: image)
            XCTAssertEqual(message.textViews.firstMatch.value as? String, "Lightbox fixture")
        }

        tile.press(forDuration: 0.8)
        XCTAssertTrue(app.buttons["Save Image to Photos"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Save Image to Files"].exists)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.1)).tap() // Dismiss without writing to Photos.
        checkPreview(tapping: tile, exerciseGestures: true)
    }

    func testSentAndQueuedPasteBadgesOpenOriginalText() {
        let app = launch(["--transcript-paste-badges"])
        let sent = app.cells["transcript-message-sent-paste"].textViews.firstMatch
        let queued = app.textViews["queued-message-queued-paste"]
        XCTAssertTrue(sent.waitForExistence(timeout: 5))
        XCTAssertTrue(queued.waitForExistence(timeout: 5))
        for (bubble, source) in [(sent, "Original sent paste\nSecond sent line"),
                                 (queued, "Original queued paste\nSecond queued line")] {
            XCTAssertEqual(bubble.value as? String, source)
            XCTAssertLessThan(bubble.frame.height, 45, "A compact paste should fit on one body line.")
            // The attachment starts at the bubble's 12 pt inset; tap inside the badge, not the trailing empty space.
            bubble.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 45, dy: bubble.frame.height / 2)).tap()
            let done = app.navigationBars.buttons["Done"]
            XCTAssertTrue(done.waitForExistence(timeout: 3))
            XCTAssertTrue(app.textViews.matching(NSPredicate(format: "value == %@", source)).firstMatch.exists)
            done.tap()
        }
    }

    func testActiveQueueStacksAboveKeyboardToNavigationBar() {
        let app = launch(["--transcript-queue-viewport"])
        let oldest = app.textViews["queued-message-10000000-0000-4000-8000-000000000001"]
        let newest = app.textViews["queued-message-10000000-0000-4000-8000-000000000002"]
        let cancelNewest = app.buttons["cancel-queued-message-10000000-0000-4000-8000-000000000002"]
        XCTAssertTrue(newest.waitForExistence(timeout: 5))
        app.descendants(matching: .any).matching(identifier: "message-composer").firstMatch.tap()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))

        let composer = app.descendants(matching: .any).matching(identifier: "chat-composer-controls").firstMatch
        let navigationBar = app.navigationBars["Session 1"]
        wait(NSPredicate { _, _ in cancelNewest.isHittable && composer.frame.maxY < keyboard.frame.minY }, on: cancelNewest)
        XCTAssertGreaterThan(composer.frame.minY - cancelNewest.frame.minY, 180,
                             "The newest bubble's cancel button must be visible above the former queue cap.")
        XCTAssertGreaterThanOrEqual(cancelNewest.frame.minY, navigationBar.frame.maxY)
        XCTAssertTrue(oldest.exists)
        XCTAssertLessThanOrEqual(oldest.frame.minY, navigationBar.frame.maxY + 3,
                                 "Only the top of the session viewport should occlude the oldest bubble.")
        XCTAssertEqual(oldest.frame.maxY + 8, newest.frame.minY, accuracy: 3)
        XCTAssertEqual(newest.frame.maxY + 10, composer.frame.minY, accuracy: 3)
        XCTAssertTrue(navigationBar.buttons.firstMatch.isHittable)
    }

    func testMarkdownUsesOneMultilineCodeSurfaceAndFullSizeScrollableTable() {
        let app = launch(["--transcript-markdown"])
        print("Markdown accessibility hierarchy before horizontal scrolling:\n\(app.debugDescription)")
        let transcript = app.tables["native-transcript"]
        // UIKit flattens the non-element block/scroll wrappers in accessibility.
        // Count the selectable region, not TextKit's individual line children.
        let codeRegions = app.textViews.matching(identifier: "markdown-code-text")
        XCTAssertTrue(codeRegions.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(codeRegions.count, 1, "One fence must use one continuous selectable multiline region.")
        let code = codeRegions.firstMatch
        XCTAssertTrue((code.value as? String)?.contains("let first = 1\nlet second = 2\nprint(") == true)
        XCTAssertGreaterThan(code.frame.height, 35)
        XCTAssertEqual(transcript.cells.count, 2, "Block views stay inside one virtualized assistant message cell.")
        let user = transcript.cells["transcript-message-markdown-user"].textViews.firstMatch
        XCTAssertEqual(user.value as? String, "**Literal user text** and `inline code`")

        let first = app.textViews["markdown-table-cell-1-0"]
        let last = app.textViews["markdown-table-cell-0-4"]
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        XCTAssertTrue(last.exists, "The offscreen column must remain an accessible text region.")
        XCTAssertTrue(first.isHittable)
        // Offscreen UITextView frames can fall back to the message cell's frame;
        // TextKit's text children retain their actual glyph bounds after clipping.
        let firstText = first.textViews.firstMatch, lastText = last.textViews.firstMatch
        let firstFrame = firstText.frame, lastFrame = lastText.frame, userY = user.frame.minY
        let top = app.textViews["markdown-table-cell-0-0"].textViews.firstMatch
        let bottom = app.textViews["markdown-table-cell-2-0"].textViews.firstMatch
        let y = top.frame.minY, tableTextHeight = bottom.frame.maxY - y
        let bodyFrame = transcript.cells["transcript-message-markdown-answer"].textViews
            .matching(NSPredicate(format: "value == %@", "Between native blocks.")).firstMatch.frame
        XCTAssertGreaterThan(lastFrame.minX, bodyFrame.maxX, "The fixture must require horizontal scrolling.")
        // Use the visible row's screen position; the wide text frames extend
        // offscreen and the horizontal UIScrollView is not an AX scroll element.
        let origin = transcript.coordinate(withNormalizedOffset: .zero)
        let rowY = firstFrame.midY - transcript.frame.minY
        let leftX = bodyFrame.minX - transcript.frame.minX, inset = bodyFrame.width * 0.1
        let right = origin.withOffset(CGVector(dx: leftX + bodyFrame.width - inset, dy: rowY))
        let left = origin.withOffset(CGVector(dx: leftX + inset, dy: rowY))
        for _ in 0..<16 {
            // Offscreen TextKit hittability can throw instead of returning false.
            if lastText.frame.maxX <= bodyFrame.maxX { break }
            right.press(forDuration: 0.05, thenDragTo: left, withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        print("Markdown accessibility hierarchy after horizontal scrolling:\n\(app.debugDescription)")
        guard lastText.frame.minX >= bodyFrame.minX, lastText.frame.maxX <= bodyFrame.maxX else {
            XCTFail("Horizontal dragging must fully reveal the final header/column, not clip it.")
            return
        }
        XCTAssertTrue(last.isHittable)
        XCTAssertLessThan(firstText.frame.minX, firstFrame.minX - 30)
        XCTAssertEqual(firstText.frame.width, firstFrame.width, accuracy: 0.5)
        XCTAssertEqual(firstText.frame.height, firstFrame.height, accuracy: 0.5, "Dragging must not scale down table text.")
        XCTAssertEqual(lastText.frame.width, lastFrame.width, accuracy: 0.5)
        XCTAssertEqual(lastText.frame.height, lastFrame.height, accuracy: 0.5)
        XCTAssertEqual(bottom.frame.maxY - top.frame.minY, tableTextHeight, accuracy: 0.5)
        XCTAssertEqual(top.frame.minY, y, accuracy: 2, "A horizontal block drag must not move the table vertically.")
        XCTAssertEqual(user.frame.minY, userY, accuracy: 2, "A horizontal block drag must not move the transcript's reading anchor.")
        XCTAssertEqual(last.value as? String, "Rightmost")
        capture("native-markdown-blocks-last-column", app: app)
    }

    func testShellRowExpandsIndependentlyAndRestoresWithinItsConversation() {
        let app = launch(["--transcript-tools", "--transcript-tool-reply"])
        let table = app.tables["native-transcript"]
        let shell = table.cells["transcript-tool:result-first"]
        let disclosure = shell.buttons.firstMatch
        let read = table.cells["transcript-tool:result-second"]
        let reply = table.cells["transcript-message-reply"]
        let group = table.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Ran 4 tools")).firstMatch
        let failure = table.cells["transcript-tool:result-inspect"]
        let last = table.cells["transcript-tool:result-active"]
        XCTAssertTrue(group.waitForExistence(timeout: 5))
        XCTAssertEqual(group.value as? String, "Collapsed")
        XCTAssertEqual(group.label, "Ran 4 tools")
        XCTAssertFalse(shell.exists)
        XCTAssertFalse(failure.exists)
        XCTAssertFalse(last.exists)
        XCTAssertLessThan(group.frame.midY, reply.frame.midY)
        group.tap()
        XCTAssertTrue(shell.waitForExistence(timeout: 5))
        XCTAssertTrue(last.exists)
        let cards = [shell, read, failure, last].map { $0.buttons.firstMatch }
        for (upper, lower) in zip(cards, cards.dropFirst()) {
            XCTAssertEqual(upper.frame.maxY, lower.frame.minY, accuracy: 2, "Adjacent cards should meet without a gap")
        }
        XCTAssertTrue(last.buttons.firstMatch.label.contains("Print active"))
        XCTAssertFalse(last.buttons.firstMatch.label.contains("printf"))
        XCTAssertFalse(table.cells["transcript-tool:result-quiet"].exists)
        XCTAssertEqual(disclosure.value as? String, "Collapsed")
        XCTAssertTrue(disclosure.label.contains("Run shell command"))
        XCTAssertFalse(disclosure.label.contains("pwd"))
        let command = shell.staticTexts["pwd\nprintf 'first'"]
        let output = shell.staticTexts["Isolated first output"]
        XCTAssertFalse(command.exists)
        XCTAssertFalse(output.exists)
        disclosure.tap()
        XCTAssertTrue(output.waitForExistence(timeout: 5))
        XCTAssertTrue(command.exists)
        XCTAssertEqual(disclosure.value as? String, "Expanded")
        XCTAssertEqual(read.buttons.firstMatch.value as? String, "Collapsed")

        // The two sessions share fixture row IDs but not disclosure state.
        app.navigationBars.buttons.firstMatch.tap()
        app.buttons["session-fixture-2"].tap()
        XCTAssertTrue(group.waitForExistence(timeout: 5))
        XCTAssertEqual(group.value as? String, "Collapsed")
        XCTAssertFalse(shell.exists)
        app.navigationBars.buttons.firstMatch.tap()
        app.buttons["session-fixture-1"].tap()
        XCTAssertTrue(output.waitForExistence(timeout: 5))
        group.tap()
        wait(NSPredicate(format: "exists == false"), on: shell)
        XCTAssertEqual(group.value as? String, "Collapsed")
        XCTAssertFalse(failure.exists)
        XCTAssertFalse(last.exists)
        XCTAssertTrue(reply.exists)
    }

    func testResumeShowsCachedToolFooterUntilReplySnapshot() {
        let app = launch(["--transcript-tools", "--resume-tool-fixture"])
        let table = app.tables["native-transcript"]
        let activity = table.staticTexts["Print active"]
        let reply = table.cells["transcript-message-reply"]
        XCTAssertTrue(activity.waitForExistence(timeout: 5))

        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 3) || app.state == .runningBackgroundSuspended)
        app.activate()

        XCTAssertTrue(app.navigationBars["Session 1"].exists)
        XCTAssertTrue(activity.waitForExistence(timeout: 3), "Show the cached tool name during reconnect.")
        XCTAssertFalse(reply.exists)
        XCTAssertTrue(reply.waitForExistence(timeout: 25), "The reconnected host must deliver the reply snapshot.")
        XCTAssertFalse(activity.exists)
        XCTAssertFalse(table.staticTexts["Reasoning"].exists)
    }

    func testLiveBadgeShowsFinalizedToolsAboveCurrentActivity() {
        let app = launch(["--transcript-tools"])
        let table = app.tables["native-transcript"]
        let group = table.buttons["Ran 2 tools"]
        let activity = app.staticTexts["Print active"]
        XCTAssertTrue(group.waitForExistence(timeout: 5))
        XCTAssertEqual(group.value as? String, "Collapsed")
        XCTAssertTrue(activity.waitForExistence(timeout: 5))
        XCTAssertLessThanOrEqual(group.frame.maxY, activity.frame.minY)
        group.tap()
        let last = table.cells["transcript-tool:result-second"]
        XCTAssertTrue(last.waitForExistence(timeout: 5))
        XCTAssertLessThanOrEqual(last.frame.maxY, activity.frame.minY)
        XCTAssertFalse(table.cells["transcript-tool:result-quiet"].exists)
        let reasoning = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Reasoning"))
        XCTAssertEqual(reasoning.count, 0, "The dots beside a tool label are decorative")

        app.navigationBars.buttons.firstMatch.tap()
        app.buttons["session-fixture-2"].tap()
        XCTAssertTrue(table.cells["transcript-message-tool-calls"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Reasoning"].waitForExistence(timeout: 5))
        XCTAssertEqual(reasoning.count, 1, "Expose the visible reasoning label only once")
        XCTAssertFalse(app.staticTexts["Print active"].exists, "Proposed calls have no tool activity label")
    }

    func testSendReservesResponseSpaceAndManualReadingSurvivesStreaming() {
        let app = launch()
        let table = app.tables["native-transcript"]
        let composer = app.descendants(matching: .any).matching(identifier: "message-composer").firstMatch
        composer.tap()
        composer.typeText("A smooth synthetic turn")
        app.buttons["Send"].tap()
        let sent = table.cells.matching(NSPredicate(format: "identifier BEGINSWITH %@", "transcript-message-local-")).firstMatch
        XCTAssertTrue(sent.waitForExistence(timeout: 5))
        let expectedTop = app.navigationBars.firstMatch.frame.maxY + 8
        wait(NSPredicate { _, _ in abs(sent.textViews.firstMatch.frame.minY - expectedTop) < 4 }, on: sent)
        let pinnedY = sent.frame.minY
        let answer = app.textViews.matching(NSPredicate(format: "value CONTAINS %@", "Response paragraph 1.")).firstMatch
        XCTAssertTrue(answer.waitForExistence(timeout: 5))
        wait(NSPredicate(format: "value CONTAINS %@", "Response paragraph 5."), on: answer)
        XCTAssertEqual(sent.frame.minY, pinnedY, accuracy: 2, "Response growth must consume blank space, not push the sent turn upward per layout.")
        XCTAssertLessThan(composer.frame.maxY, app.keyboards.firstMatch.frame.minY)
        capture("sent-turn-top-reservation", app: app)

        XCTAssertTrue(app.buttons["Stop"].exists, "The fixture must still be streaming when manual reading begins.")
        table.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
            .press(forDuration: 0.1, thenDragTo: table.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75)),
                   withVelocity: .slow, thenHoldForDuration: 0.4)
        let reading = table.cells["transcript-message-history-24"]
        XCTAssertTrue(reading.waitForExistence(timeout: 5))
        let readingY = reading.frame.minY
        wait(NSPredicate(format: "exists == false"), on: app.buttons["Stop"], timeout: 25)
        XCTAssertEqual(reading.frame.minY, readingY, accuracy: 3, "Finishing a response must not re-enable following while reading history.")
        capture("manual-reading-after-stream", app: app)

        app.navigationBars.buttons.firstMatch.tap()
        app.buttons["session-fixture-2"].tap()
        XCTAssertTrue(app.textViews.matching(NSPredicate(format: "value CONTAINS %@", "fixture-2 reading marker 24")).firstMatch.waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()
        app.buttons["session-fixture-1"].tap()
        let restored = app.tables["native-transcript"].cells["transcript-message-history-24"]
        XCTAssertTrue(restored.waitForExistence(timeout: 5))
        XCTAssertEqual(restored.frame.minY, readingY, accuracy: 3,
                       "Reopening must preserve the reader's position, not scroll to the response's end.")
    }

    func testCachedReadingPositionRestoresAcrossSessions() throws {
        let app = launch()
        let table = app.tables["native-transcript"]
        table.swipeDown(velocity: .slow)
        let top = app.navigationBars.firstMatch.frame.maxY
        let anchor = try XCTUnwrap(table.cells.allElementsBoundByIndex.first { cell in
            let frame = cell.frame
            return cell.identifier.hasPrefix("transcript-message-history-")
                && frame.minY > top + 12 && frame.maxY < table.frame.maxY - 100
        })
        let identifier = anchor.identifier, y = anchor.frame.minY
        capture("cached-reading-before-navigation", app: app)
        app.navigationBars.buttons.firstMatch.tap()
        app.buttons["session-fixture-2"].tap()
        XCTAssertTrue(app.textViews.matching(NSPredicate(format: "value CONTAINS %@", "fixture-2 reading marker 24")).firstMatch.waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()
        app.buttons["session-fixture-1"].tap()
        let restored = app.tables["native-transcript"].cells[identifier]
        XCTAssertTrue(restored.waitForExistence(timeout: 5))
        wait(NSPredicate { _, _ in restored.isHittable }, on: restored)
        XCTAssertEqual(restored.frame.minY, y, accuracy: 3)
        capture("cached-reading-after-navigation", app: app)
    }

    func testReducedMotionSendStillReservesResponseSpace() {
        let app = launch(["--transcript-reduce-motion"])
        let table = app.tables["native-transcript"]
        let composer = app.descendants(matching: .any).matching(identifier: "message-composer").firstMatch
        composer.tap(); composer.typeText("Reduced motion question")
        app.buttons["Send"].tap()
        let sent = table.cells.matching(NSPredicate(format: "identifier BEGINSWITH %@", "transcript-message-local-")).firstMatch
        let expectedTop = app.navigationBars.firstMatch.frame.maxY + 8
        wait(NSPredicate { _, _ in abs(sent.textViews.firstMatch.frame.minY - expectedTop) < 4 }, on: sent)
    }

    func testStreamingFollowCoalescesAndOnlyResumesAfterScrollingDown() {
        let app = launch(["--transcript-follow"])
        let table = app.tables["native-transcript"]
        let answer = table.cells["transcript-message-streaming-answer"]
        let text = app.textViews.matching(NSPredicate(format: "value CONTAINS %@", "Response paragraph 1.")).firstMatch
        XCTAssertTrue(answer.waitForExistence(timeout: 5))
        let bottom = answer.frame.maxY
        wait(NSPredicate(format: "value CONTAINS %@", "Response paragraph 25."), on: text)
        wait(NSPredicate { _, _ in abs(answer.frame.maxY - bottom) < 3 }, on: answer)
        table.swipeDown()
        let readingY = answer.frame.minY
        wait(NSPredicate(format: "value CONTAINS %@", "Response paragraph 40."), on: text)
        XCTAssertEqual(answer.frame.minY, readingY, accuracy: 3)
        // The response keeps growing during each gesture. Scroll until the
        // gesture actually reaches the bottom instead of assuming five swipes.
        for _ in 0..<12 {
            if answer.frame.maxY <= bottom + 3 { break }
            table.swipeUp(velocity: .fast)
        }
        XCTAssertLessThanOrEqual(answer.frame.maxY, bottom + 3, "An explicit gesture must reach the bottom before following can resume.")
        wait(NSPredicate { _, _ in abs(answer.frame.maxY - bottom) < 3 }, on: answer)
        wait(NSPredicate(format: "value CONTAINS %@", "Response paragraph 60."), on: text, timeout: 20)
        wait(NSPredicate { _, _ in abs(answer.frame.maxY - bottom) < 3 }, on: answer)
        capture("stream-follow-after-explicit-bottom-scroll", app: app)
    }

    private func reachHistoryTop(_ app: XCUIApplication) {
        // Native scroll-to-top is programmatic: it must never request a page.
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 180, dy: 10)).tap()
        let first = app.tables["native-transcript"].cells["transcript-message-history-33"]
        let top = app.navigationBars.firstMatch.frame.maxY
        wait(NSPredicate { _, _ in first.exists && abs(first.frame.minY - top) < 5 }, on: first)
    }

    private func pullEarlier(_ table: XCUIElement) {
        table.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
            .press(forDuration: 0.1, thenDragTo: table.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)),
                   withVelocity: .slow, thenHoldForDuration: 0.1)
    }

    func testPagingRequiresPullAndPreservesTheVisibleMessageAndPixelOffset() {
        let app = launch(["--transcript-paging"])
        let table = app.tables["native-transcript"]
        reachHistoryTop(app)
        let anchor = table.cells["transcript-message-history-33"]
        let y = anchor.frame.minY
        let earlier = table.cells["transcript-message-history-32"]
        XCTAssertFalse(earlier.waitForExistence(timeout: 5), "Reaching absolute top must not load older history")
        pullEarlier(table)
        // XCTest waits for the native pull animation to settle before returning
        // from the gesture. Native tests assert the active spinner directly.
        XCTAssertTrue(earlier.waitForExistence(timeout: 10))
        wait(NSPredicate { _, _ in abs(anchor.frame.minY - y) < 3 }, on: anchor)
        XCTAssertEqual(anchor.frame.minY, y, accuracy: 3)
        capture("pull-paging-preserved-reading-anchor", app: app)
    }

    func testFailedHistoryPullCanBeRetriedByAnotherPull() {
        let app = launch(["--transcript-paging", "--transcript-paging-fail-once"])
        let table = app.tables["native-transcript"]
        reachHistoryTop(app)
        pullEarlier(table)
        let earlier = table.cells["transcript-message-history-32"]
        XCTAssertFalse(earlier.waitForExistence(timeout: 6), "The first fixture page intentionally fails")
        // No automatic retry on failure; a separate user gesture retries it.
        pullEarlier(table)
        XCTAssertTrue(earlier.waitForExistence(timeout: 10))
    }
}
