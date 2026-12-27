import XCTest
import UIKit

@MainActor final class SessionUITests: XCTestCase {
    private func wait(_ predicate: NSPredicate, on element: XCUIElement, timeout: TimeInterval = 10) {
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: timeout), .completed)
    }
    private func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }
    private func connectionBanner(_ app: XCUIApplication) -> XCUIElement {
        element("host-connection-banner", in: app)
    }
    private func dragNotice(_ notice: XCUIElement, by offset: CGVector) {
        // Start on the icon/padding, not a text-selection handle.
        let start = notice.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.3))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(offset))
    }
    private func launch(_ arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture"] + arguments
        app.launch()
        XCTAssertTrue(app.buttons["session-fixture-1"].waitForExistence(timeout: 10))
        if arguments.contains("--offline-actions-fixture") || arguments.contains("--recovering-host-fixture")
            || arguments.contains("--settings-offline") {
            XCTAssertTrue(connectionBanner(app).waitForExistence(timeout: 10))
        } else {
            // Opening New Session is also allowed offline; it is not a readiness signal.
            wait(NSPredicate(format: "exists == false"), on: connectionBanner(app))
        }
        XCTAssertTrue(app.buttons["New Session"].isEnabled)
        return app
    }
    private func descendants(_ snapshot: XCUIElementSnapshot) -> [XCUIElementSnapshot] {
        [snapshot] + snapshot.children.flatMap { descendants($0) }
    }
    private func stableLayout(_ app: XCUIApplication, matching targets: [String: XCUIElement.ElementType]) throws -> [String: XCUIElementSnapshot] {
        var previous: [String: CGRect] = [:]
        var unchangedSince = Date()
        var captured: [String: XCUIElementSnapshot]?
        wait(NSPredicate { _, _ in
            // One accessibility snapshot per sample: never mix pre/post-retry
            // frames by waiting for every element to settle sequentially.
            guard let snapshot = try? app.snapshot() else { return false }
            let elements = self.descendants(snapshot)
            var sample: [String: XCUIElementSnapshot] = [:]
            for (name, type) in targets {
                let candidates = elements.filter { type == .any || $0.elementType == type }
                // The frontmost sheet is last; prefer identifiers over labels.
                guard let element = candidates.last(where: { $0.identifier == name })
                    ?? candidates.last(where: { $0.label == name }), !element.frame.isEmpty else { return false }
                sample[name] = element
            }
            let frames = sample.mapValues(\.frame)
            if frames != previous {
                previous = frames
                unchangedSince = Date()
                return false
            }
            guard Date().timeIntervalSince(unchangedSince) >= 0.5 else { return false }
            captured = sample
            return true
        }, on: app)
        return try XCTUnwrap(captured, "The complete layout must settle in one snapshot.")
    }
    private func frame(_ name: String, in layout: [String: XCUIElementSnapshot]) throws -> CGRect {
        try XCTUnwrap(layout[name], "Missing layout element: \(name)").frame
    }
    @discardableResult
    private func assertOfflineBanner(_ app: XCUIApplication, over content: [String: XCUIElement.ElementType], fixedFrame: CGRect? = nil) throws -> [String: XCUIElementSnapshot] {
        let banner = connectionBanner(app)
        XCTAssertTrue(banner.waitForExistence(timeout: 5))
        XCTAssertEqual(banner.label, "Host connection lost")
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "host-connection-banner").count, 1,
                       "The scene must contain one pill, not one per page or sheet.")
        XCTAssertFalse(app.buttons["Dismiss"].exists, "Connection loss must not have a dismiss action.")
        XCTAssertFalse(element("session-notice", in: app).exists,
                       "Connection loss belongs in the persistent pill, not an action notice.")
        var targets = content
        targets["host-connection-banner"] = .any
        let layout = try stableLayout(app, matching: targets)
        let bannerFrame = try frame("host-connection-banner", in: layout)
        XCTAssertGreaterThan(bannerFrame.height, 0)
        XCTAssertGreaterThan(bannerFrame.minY, app.frame.minY)
        XCTAssertLessThan(bannerFrame.maxY, app.frame.minY + app.frame.height / 4,
                          "The pill stays near the scene's safe top, not its keyboard or bottom inset.")
        if let fixedFrame { assertSameFrame(bannerFrame, fixedFrame) }
        XCTAssertTrue(banner.exists, "Automatic recovery must not precede the offline layout sample.")
        try assertConnectionPill(app, frame: bannerFrame)
        return layout
    }
    private func assertSameFrame(_ actual: CGRect, _ expected: CGRect, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.minX, expected.minX, accuracy: 1, file: file, line: line)
        XCTAssertEqual(actual.minY, expected.minY, accuracy: 1, file: file, line: line)
        XCTAssertEqual(actual.width, expected.width, accuracy: 1, file: file, line: line)
        XCTAssertEqual(actual.height, expected.height, accuracy: 1, file: file, line: line)
    }
    private func assertConnectionPill(_ app: XCUIApplication, frame banner: CGRect) throws {
        let screenshot = app.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = "connection-pill-\(Int(banner.minY))"
        attachment.lifetime = .keepAlways
        add(attachment)
        let image = try XCTUnwrap(screenshot.image.cgImage)
        let screen = app.frame
        let scale = CGFloat(image.width) / screen.width
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        func rgb(x: CGFloat, y: CGFloat) throws -> [Int] {
            let rect = CGRect(x: ((x - screen.minX) * scale).rounded(.down),
                              y: ((y - screen.minY) * scale).rounded(.down), width: 1, height: 1)
            let pixel = try XCTUnwrap(image.cropping(to: rect))
            var bytes = [UInt8](repeating: 0, count: 4)
            try bytes.withUnsafeMutableBytes { buffer in
                let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: 1, height: 1,
                                                     bitsPerComponent: 8, bytesPerRow: 4, space: colorSpace,
                                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            }
            return bytes.prefix(3).map(Int.init)
        }
        func matches(_ lhs: [Int], _ rhs: [Int]) -> Bool {
            zip(lhs, rhs).allSatisfy { abs($0 - $1) <= 3 }
        }
        XCTAssertEqual(banner.width, banner.height, accuracy: 1, "The connection badge must be icon-sized.")
        XCTAssertGreaterThan(banner.midX, screen.midX, "The badge belongs on the trailing side.")
        XCTAssertLessThan(banner.maxX, screen.maxX - 12)
        let fill = try rgb(x: banner.minX + 4, y: banner.midY)
        XCTAssertLessThan(fill.min() ?? 255, 250, "The badge needs its own solid background.")
        XCTAssertGreaterThan(fill[0], fill[1] + 10, "Connection loss should use the error notices' red tint.")
        XCTAssertGreaterThan(fill[0], fill[2] + 10)
        // Sample padding on all four sides, clear of the icon.
        for point in [CGPoint(x: banner.maxX - 4, y: banner.midY),
                      CGPoint(x: banner.midX, y: banner.minY + 4),
                      CGPoint(x: banner.midX, y: banner.maxY - 4)] {
            let actual = try rgb(x: point.x, y: point.y)
            XCTAssertTrue(matches(fill, actual), "The badge must have a uniform solid fill: expected \(fill), got \(actual).")
        }
    }
    private func assertConnectionPillSurroundingsUnchanged(_ app: XCUIApplication, before: XCUIScreenshot, frame banner: CGRect) throws {
        let after = app.screenshot()
        for (name, screenshot) in [("offline", before), ("recovered", after)] {
            let attachment = XCTAttachment(screenshot: screenshot)
            attachment.name = "connection-pill-surroundings-\(name)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        let beforeImage = try XCTUnwrap(before.image.cgImage)
        let afterImage = try XCTUnwrap(after.image.cgImage)
        XCTAssertEqual(beforeImage.width, afterImage.width)
        XCTAssertEqual(beforeImage.height, afterImage.height)
        let screen = app.frame
        let scale = CGFloat(beforeImage.width) / screen.width
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        // Compare the same side regions on the same settled page. A neighboring
        // row cannot predict their colors: native headers and gradients vary.
        let regions = [CGRect(x: screen.minX + 8, y: banner.minY + 4,
                              width: banner.minX - screen.minX - 16, height: banner.height - 8),
                       CGRect(x: banner.maxX + 4, y: banner.minY + 4,
                              width: screen.maxX - banner.maxX - 8, height: banner.height - 8)]
        for region in regions {
            let rect = CGRect(x: (region.minX - screen.minX) * scale, y: (region.minY - screen.minY) * scale,
                              width: region.width * scale, height: region.height * scale).integral
            func pixels(_ image: CGImage) throws -> [UInt8] {
                let crop = try XCTUnwrap(image.cropping(to: rect))
                var bytes = [UInt8](repeating: 0, count: crop.width * crop.height * 4)
                try bytes.withUnsafeMutableBytes { buffer in
                    let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: crop.width, height: crop.height,
                                                         bitsPerComponent: 8, bytesPerRow: crop.width * 4, space: colorSpace,
                                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                    context.draw(crop, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
                }
                return bytes
            }
            let offline = try pixels(beforeImage), recovered = try pixels(afterImage)
            XCTAssertEqual(offline.count, recovered.count)
            var maximumDifference = 0
            for (index, channels) in zip(offline, recovered).enumerated() where index % 4 != 3 {
                maximumDifference = max(maximumDifference, abs(Int(channels.0) - Int(channels.1)))
            }
            XCTAssertLessThanOrEqual(maximumDifference, 3,
                                     "Showing the pill must not paint over the underlying page beside it: \(region).")
        }
    }
    private func scrollToBottom(_ view: XCUIElement) {
        view.swipeUp()
        view.swipeUp()
    }
    private func capture(_ name: String, app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
    func testComposerAttachmentMenuOpensCameraOrShowsUnavailableNotice() {
        let app = launch()
        app.buttons["session-fixture-1"].tap()
        let plus = element("add-attachments", in: app)
        let composer = element("message-composer", in: app)
        XCTAssertTrue(plus.waitForExistence(timeout: 5))
        XCTAssertTrue(composer.exists)
        XCTAssertLessThan(plus.frame.maxX, composer.frame.minX)
        plus.tap()
        XCTAssertTrue(app.buttons["Choose Files"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Photo Library"].exists)
        let camera = app.buttons["Take Photo"]
        XCTAssertTrue(camera.exists)
        camera.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        // Camera support varies by simulator runtime. A native camera view or
        // the in-app unavailable notice both show that the menu action ran.
        let notice = element("session-notice", in: app)
        let cameraMode = element("Camera Mode", in: app)
        if !cameraMode.exists && !notice.exists {
            let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
            let allow = springboard.alerts.buttons["Allow"]
            if allow.exists { allow.tap() }
        }
        XCTAssertTrue(cameraMode.waitForExistence(timeout: 3) || notice.exists)
    }

    func testConnectionPillStaysAtTopWhenKeyboardOpens() throws {
        let app = launch(["--offline-actions-fixture"])
        let root = try assertOfflineBanner(app, over: ["host-picker": .any])
        let pill = try frame("host-connection-banner", in: root)
        let title = hostPicker(app, showing: "UI Fixture")
        XCTAssertEqual(pill.midY, title.frame.midY, accuracy: 2, "Align the badge with the host title menu.")
        XCTAssertLessThan(title.frame.maxX, pill.minX, "The badge must not obscure the host title menu.")
        app.buttons["session-fixture-1"].tap()
        XCTAssertTrue(app.navigationBars["Session 1"].waitForExistence(timeout: 5))
        let composer = element("message-composer", in: app)
        composer.tap(); composer.typeText("Keyboard pill")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        let layout = try assertOfflineBanner(app, over: ["chat-composer-controls": .any, "inputView": .any], fixedFrame: pill)
        let back = app.navigationBars["Session 1"].buttons.firstMatch
        XCTAssertTrue(back.exists)
        let sessionTitle = app.navigationBars["Session 1"].staticTexts["Session 1"]
        XCTAssertTrue(sessionTitle.exists)
        XCTAssertEqual(pill.midY, sessionTitle.frame.midY, accuracy: 2, "Align the badge with the session title.")
        XCTAssertLessThan(sessionTitle.frame.maxX, pill.minX, "The session title must clear the badge.")
        XCTAssertTrue(back.isHittable, "The top overlay must pass navigation touches through.")
        let controls = try frame("chat-composer-controls", in: layout)
        // inputView includes QuickType, unlike the .keyboard AX key-row frame.
        let keyboard = try frame("inputView", in: layout)
        XCTAssertLessThan(pill.maxY, controls.minY)
        XCTAssertLessThanOrEqual(controls.maxY, keyboard.minY + 1)
        // No re-tap: the overlay must never acquire keyboard focus.
        composer.typeText(" still focused")
        XCTAssertEqual(composer.value as? String, "Keyboard pill still focused")
        app.navigationBars["Session 1"].buttons.firstMatch.tap()
        XCTAssertTrue(element("host-picker", in: app).waitForExistence(timeout: 5))
        try assertOfflineBanner(app, over: ["New Session": .button], fixedFrame: pill)
    }

    func testNavigationAndSwipeAppearance() {
        let app = launch()
        capture("sessions-rest", app: app)
        let row = app.buttons["session-fixture-3"]
        print("ROW BEFORE SWIPE", row.frame)
        XCTAssertGreaterThan(row.frame.minX, app.frame.minX + 10)
        XCTAssertLessThan(row.frame.maxX, app.frame.maxX - 10,
                          "Session rows must retain horizontal margins.")
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5))
            .press(forDuration: 0.05, thenDragTo: row.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.5)))
        capture("sessions-swipe", app: app)
        print("ROW AFTER SWIPE", row.frame)
        let deleteAction = app.buttons["Delete"].firstMatch
        XCTAssertTrue(deleteAction.waitForExistence(timeout: 3))
        XCTAssertTrue(deleteAction.isHittable)
        XCTAssertGreaterThanOrEqual(deleteAction.frame.minX, app.frame.minX)
        XCTAssertLessThanOrEqual(deleteAction.frame.maxX, app.frame.maxX)
        print("DELETE ACTION", deleteAction.frame)
        app.buttons["session-fixture-1"].tap()
        // The first tap may close the native swipe action without navigating.
        if !app.tables.firstMatch.waitForExistence(timeout: 2) { app.buttons["session-fixture-1"].tap() }
        XCTAssertTrue(app.tables.firstMatch.waitForExistence(timeout: 5))
        capture("transcript-bottom", app: app)
        print("TRANSCRIPT FRAME", app.tables.firstMatch.frame)
        print("NAVIGATION FRAME", app.navigationBars.firstMatch.frame)
        XCTAssertLessThan(app.tables.firstMatch.frame.minY, app.navigationBars.firstMatch.frame.minY,
                          "The transcript must extend behind the native navigation bar, not stop below it.")
        app.tables.firstMatch.swipeDown()
        capture("transcript-scrolled", app: app)
        let composer = app.descendants(matching: .any).matching(identifier: "message-composer").firstMatch
        composer.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        capture("transcript-keyboard", app: app)
        print("KEYBOARD FRAME", app.keyboards.firstMatch.frame)
        print("COMPOSER FRAME", composer.frame)
        XCTAssertLessThan(composer.frame.maxY, app.keyboards.firstMatch.frame.minY)
    }

    func testFirstAndLastGroupRowsKeepNativeSwipeActions() {
        let app = launch()
        for index in [1, 6] {
            let row = app.buttons["session-fixture-\(index)"]
            row.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5))
                .press(forDuration: 0.05, thenDragTo: row.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.5)))
            let delete = app.buttons["Delete"].firstMatch
            XCTAssertTrue(delete.waitForExistence(timeout: 3))
            XCTAssertTrue(delete.isEnabled)
            capture("group-edge-swipe-\(index)", app: app)
            row.swipeRight()
        }
    }

    func testSwitchingSessionsKeepsTheirIdentity() {
        let app = launch()
        for index in [1, 2, 1, 3, 2] {
            let row = app.buttons["session-fixture-\(index)"]
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            row.tap()
            XCTAssertTrue(app.navigationBars["Session \(index)"].waitForExistence(timeout: 5))
            XCTAssertTrue(app.textViews.matching(NSPredicate(format: "value CONTAINS %@", "fixture-\(index) message 40")).firstMatch.waitForExistence(timeout: 5))
            app.navigationBars.buttons.firstMatch.tap()
            XCTAssertTrue(element("host-picker", in: app).waitForExistence(timeout: 5))
        }
    }

    func testDelayedSessionTitlesAndCachedReopeningKeepTheirIdentity() {
        let app = launch(["--session-title-fixture"])
        // These assertions check pending/settled navigation states, not frames
        // within the native push/pop animation.
        app.buttons["session-fixture-1"].tap()
        XCTAssertTrue(app.navigationBars["Session 1"].waitForExistence(timeout: 2))
        XCTAssertFalse(app.navigationBars["Loaded Session 1"].exists)
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(element("host-picker", in: app).waitForExistence(timeout: 5))

        app.buttons["session-fixture-2"].tap()
        XCTAssertTrue(app.navigationBars["Session 2"].waitForExistence(timeout: 2))
        let spinner = app.activityIndicators["conversation-loading-spinner"]
        XCTAssertTrue(spinner.waitForExistence(timeout: 3))
        XCTAssertEqual(spinner.frame.midX, app.frame.midX, accuracy: 2)
        XCTAssertEqual(spinner.frame.midY, app.frame.midY, accuracy: 40)
        XCTAssertTrue(app.navigationBars["Loaded Session 2"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.navigationBars["Loaded Session 1"].exists)
        XCTAssertFalse(spinner.exists)
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(element("host-picker", in: app).waitForExistence(timeout: 5))

        for index in [2, 1] {
            app.buttons["session-fixture-\(index)"].tap()
            XCTAssertTrue(app.navigationBars["Loaded Session \(index)"].waitForExistence(timeout: 2),
                          "A cached matching snapshot must not revert to the differing catalog title.")
            XCTAssertFalse(spinner.exists, "Cached history must not show a loading spinner.")
            app.navigationBars.buttons.firstMatch.tap()
            XCTAssertTrue(element("host-picker", in: app).waitForExistence(timeout: 5))
        }
    }

    func testSessionControlsAndNavigation() {
        let app = launch()
        _ = hostPicker(app, showing: "UI Fixture")
        XCTAssertFalse(app.toolbars["session-toolbar"].exists)
        let options = app.buttons["home-settings"]
        let newSession = app.buttons["New Session"]
        XCTAssertTrue(options.waitForExistence(timeout: 5))
        XCTAssertLessThan(options.frame.maxX, newSession.frame.minX)
        options.tap()
        XCTAssertFalse(app.buttons["Reconnect"].exists, "Normal connection recovery is automatic.")
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        app.buttons["settings-done"].tap()
        newSession.tap()
        XCTAssertTrue(app.navigationBars["New Session"].waitForExistence(timeout: 5))
        app.buttons["Cancel"].tap()
        app.buttons["session-fixture-1"].tap()
        XCTAssertTrue(app.navigationBars["Session 1"].waitForExistence(timeout: 5))
        XCTAssertFalse(options.exists, "Session controls must not occupy the conversation's composer area.")
        XCTAssertFalse(newSession.exists)
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(options.waitForExistence(timeout: 5))
        XCTAssertTrue(newSession.isHittable)
        capture("floating-session-controls", app: app)
    }

    private func hostPicker(_ app: XCUIApplication, showing name: String) -> XCUIElement {
        let titleButton = app.navigationBars.descendants(matching: .any)
            .matching(identifier: "host-picker").firstMatch
        wait(NSPredicate { _, _ in
            guard titleButton.exists, titleButton.isHittable, titleButton.isEnabled else { return false }
            return titleButton.label.contains(name) || (titleButton.value as? String) == name
        }, on: app, timeout: 5)
        return titleButton
    }

    func testHostPickerSwitchesScopedSessionCatalogs() {
        let app = launch(["--multi-host-fixture"])
        let studio = ["Polish the dashboard layout", "Review keyboard navigation"]
        let travel = ["Add offline reading mode", "Triage flaky sync tests"]

        func assertCatalog(_ expected: [String], hiding inactive: [String]) {
            // Both Macs use the same session identifiers. Match the visible titles too.
            for (index, title) in expected.enumerated() {
                let row = app.buttons.matching(identifier: "session-fixture-\(index + 1)")
                    .matching(NSPredicate(format: "label == %@", title)).firstMatch
                XCTAssertTrue(row.waitForExistence(timeout: 5), "Missing active session: \(title)")
            }
            for title in inactive {
                XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label == %@", title)).firstMatch.exists,
                               "The inactive host's session must not appear: \(title)")
            }
        }

        func switchHost(from current: String, to next: String) {
            hostPicker(app, showing: current).tap()
            let options = app.buttons.matching(NSPredicate(format: "identifier != %@", "host-picker"))
            XCTAssertTrue(options[current].firstMatch.waitForExistence(timeout: 5))
            let destination = options[next].firstMatch
            XCTAssertTrue(destination.waitForExistence(timeout: 5))
            destination.tap()
        }

        assertCatalog(studio, hiding: travel)
        switchHost(from: "Studio Mac", to: "Travel Mac")
        assertCatalog(travel, hiding: studio)
        switchHost(from: "Travel Mac", to: "Studio Mac")
        assertCatalog(studio, hiding: travel)
        hostPicker(app, showing: "Studio Mac").tap()
        let options = app.buttons.matching(NSPredicate(format: "identifier != %@", "host-picker"))
        XCTAssertTrue(options["Studio Mac"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(options["Travel Mac"].firstMatch.exists)
    }

    func testRemoteHostsOffersManualEntryAndCompactCameraWithoutLeavingSettings() throws {
        let app = launch(["--multi-host-fixture", "--travel-mac-fixture"])
        _ = hostPicker(app, showing: "Travel Mac")
        let settings = app.buttons["home-settings"]
        XCTAssertLessThan(settings.frame.maxX, app.buttons["New Session"].frame.minX)
        XCTAssertGreaterThan(settings.frame.minY, app.frame.midY)
        settings.tap()
        app.buttons["settings-link-Remote Hosts"].tap()
        let connect = app.buttons["Connect Host"]
        connect.tap()
        let manual = app.buttons["Set Up Manually"], qr = app.buttons["Pair via QR Code"]
        XCTAssertTrue(qr.exists)
        manual.tap()
        let alert = app.alerts["Set Up Manually"]
        let input = alert.textFields.firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        XCTAssertFalse(alert.buttons["Pair Device"].isEnabled)
        XCTAssertFalse(app.navigationBars["Pair via QR Code"].exists)
        // Type directly, without tapping the field: the native alert should already focus it.
        input.typeText("discard this draft")
        XCTAssertTrue(alert.buttons["Pair Device"].isEnabled)
        alert.buttons["Cancel"].tap()
        XCTAssertTrue(connect.isHittable)
        XCTAssertTrue(app.buttons["Travel Mac"].isSelected)

        connect.tap()
        qr.tap()
        let scanner = app.navigationBars["Pair via QR Code"]
        XCTAssertTrue(scanner.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Camera Unavailable"].exists)
        XCTAssertFalse(element("manual-pairing-code", in: app).exists)
        XCTAssertGreaterThan(scanner.frame.minY, app.frame.height * 0.35)
        XCTAssertLessThan(scanner.frame.minY, app.frame.height * 0.65)
        scanner.buttons["Back"].tap()
        XCTAssertTrue(connect.isHittable)
        XCTAssertTrue(app.buttons["Travel Mac"].isSelected)

        connect.tap()
        manual.tap()
        XCTAssertFalse(alert.buttons["Pair Device"].isEnabled, "Cancel must discard the invitation.")
        input.typeText(try pairingInvitation(expires: Date().timeIntervalSince1970 + 600))
        alert.buttons["Pair Device"].tap()
        _ = hostPicker(app, showing: "Host 3")
    }

    func testOneTopConnectionPillPersistsAcrossNavigationAndOfflineSheets() throws {
        let app = launch(["--offline-actions-fixture"])
        let options = app.buttons["home-settings"]
        let newSession = app.buttons["New Session"]
        let targets: [String: XCUIElement.ElementType] = [
            "host-picker": .any, "session-list": .any, "home-settings": .button, "New Session": .button
        ]
        let root = try assertOfflineBanner(app, over: targets)
        let pill = try frame("host-connection-banner", in: root)
        let banner = connectionBanner(app)
        // A passive indicator has no hittable AX target. Send real coordinates
        // through its frame instead of asking XCTest to tap the label itself.
        let center = banner.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        center.tap()
        center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: 0, dy: 80)))
        XCTAssertTrue(banner.exists, "Connection loss must not be dismissible by tapping or swiping.")
        XCTAssertTrue(options.isEnabled)
        XCTAssertTrue(newSession.isHittable)

        app.buttons["session-fixture-1"].tap()
        XCTAssertTrue(app.navigationBars["Session 1"].waitForExistence(timeout: 5))
        try assertOfflineBanner(app, over: ["Session 1": .navigationBar, "chat-composer-controls": .any], fixedFrame: pill)
        app.navigationBars["Session 1"].buttons.firstMatch.tap()
        XCTAssertTrue(element("host-picker", in: app).waitForExistence(timeout: 5))

        options.tap()
        XCTAssertFalse(app.buttons["Reconnect"].exists, "Recovery must not depend on a menu action, even offline.")
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        try assertOfflineBanner(app, over: ["settings-form": .any, "settings-done": .button], fixedFrame: pill)
        XCTAssertTrue(app.buttons["settings-link-Remote Hosts"].isEnabled)
        let done = app.buttons["settings-done"]
        XCTAssertEqual(done.label, "Close Settings", "A local preference must not dirty the shared prompt.")
        XCTAssertTrue(done.isEnabled)
        done.tap()
        wait(NSPredicate(format: "exists == false"), on: app.navigationBars["Settings"])

        newSession.tap()
        XCTAssertTrue(app.navigationBars["New Session"].waitForExistence(timeout: 5))
        try assertOfflineBanner(app, over: ["new-session-form": .any, "Create": .button, "Cancel": .button], fixedFrame: pill)
        let workspace = app.buttons["new-session-workspace"]
        XCTAssertTrue(workspace.label.contains("Choose workspace"))
        XCTAssertFalse(workspace.isEnabled, "Host folder browsing must use the native disabled state while offline.")
        XCTAssertFalse(app.buttons["Create"].isEnabled, "A cached valid draft still requires a connected host.")
        workspace.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertFalse(app.buttons["Choose"].exists, "A disabled selector must not open an offline picker.")
        XCTAssertFalse(element("session-notice", in: app).exists)
        XCTAssertTrue(app.navigationBars["New Session"].exists)
        app.navigationBars["New Session"].buttons["Cancel"].tap()
        wait(NSPredicate(format: "exists == false"), on: app.navigationBars["New Session"])
        let returned = try assertOfflineBanner(app, over: targets, fixedFrame: pill)
        for name in targets.keys { assertSameFrame(try frame(name, in: returned), try frame(name, in: root)) }
        XCTAssertTrue(options.isHittable)
        XCTAssertTrue(newSession.isHittable)
    }

    func testAlreadyOpenFolderPickerUsesACenteredOfflineMessage() throws {
        let app = launch(["--folder-disconnect-fixture"])
        app.buttons["New Session"].tap()
        let workspace = app.buttons["new-session-workspace"]
        XCTAssertTrue(workspace.waitForExistence(timeout: 5))
        XCTAssertTrue(workspace.isEnabled)
        workspace.tap()
        let folderBar = app.navigationBars["Workspace"]
        XCTAssertTrue(folderBar.waitForExistence(timeout: 5))
        let child = app.buttons["host-folder-/Fixture/Workspace/Sources"]
        XCTAssertTrue(child.waitForExistence(timeout: 5))
        child.tap()
        let childBar = app.navigationBars["Sources"]
        let message = element("host-folder-offline", in: app)
        XCTAssertTrue(message.waitForExistence(timeout: 5))
        XCTAssertEqual(message.label, "Connect to the host first.")
        XCTAssertEqual(message.frame.midX, app.frame.midX, accuracy: 3)
        XCTAssertGreaterThan(message.frame.midY, childBar.frame.maxY + 80)
        XCTAssertLessThan(message.frame.midY, app.frame.maxY - 80)
        XCTAssertFalse(app.buttons["up one level"].exists)
        XCTAssertEqual(element("host-folder-path", in: app).value as? String, "/Fixture/Workspace")
        XCTAssertFalse(app.cells.containing(.any, identifier: "host-folder-offline").firstMatch.exists,
                       "Offline guidance must not appear in a white error row.")
        XCTAssertFalse(app.staticTexts["Fixture folder connection lost."].exists)
        XCTAssertFalse(app.buttons["Cancel"].exists)
        XCTAssertEqual(childBar.buttons["Choose"].value as? String, "/Fixture/Workspace")
        XCTAssertTrue(childBar.buttons["Choose"].isEnabled, "Keep the last valid folder choice available after a failed read.")
        capture("folder-picker-centered-offline-message", app: app)
        childBar.buttons["Choose"].tap()
        XCTAssertTrue(app.navigationBars["New Session"].waitForExistence(timeout: 5))
        XCTAssertTrue(workspace.label.contains("/Fixture/Workspace"))
        XCTAssertFalse(workspace.isEnabled)
    }

    func testOpenFolderPickerReloadsRequestedDirectoryAfterReconnect() {
        let app = launch(["--folder-disconnect-fixture", "--recover-folder-read"])
        app.buttons["New Session"].tap()
        let workspace = app.buttons["new-session-workspace"]
        workspace.tap()
        app.buttons["host-folder-/Fixture/Workspace/Sources"].tap()
        XCTAssertTrue(element("host-folder-offline", in: app).waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["Choose"].value as? String, "/Fixture/Workspace")
        // No retry tap or re-navigation: the host reconnect triggers a fresh read.
        XCTAssertTrue(app.buttons["host-folder-/Fixture/Workspace/Sources/App"].waitForExistence(timeout: 20))
        app.buttons["Choose"].tap()
        XCTAssertTrue(workspace.label.contains("/Fixture/Workspace/Sources"))
    }

    private func queuedBubbles(_ app: XCUIApplication) -> XCUIElementQuery {
        app.textViews.matching(NSPredicate(format: "identifier BEGINSWITH %@", "queued-message-local-"))
    }
    private func localTranscriptBubbles(_ app: XCUIApplication) -> XCUIElementQuery {
        app.tables["native-transcript"].cells.matching(NSPredicate(format: "identifier BEGINSWITH %@", "transcript-message-local-"))
    }
    private func cancelQueuedBubble(_ bubble: XCUIElement, app: XCUIApplication) {
        let cancel = app.buttons["cancel-\(bubble.identifier)"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 2))
        XCTAssertEqual(cancel.label, "Cancel Queued Message")
        XCTAssertTrue(bubble.frame.contains(CGPoint(x: cancel.frame.midX, y: cancel.frame.midY)))
        cancel.tap()
    }
    private func assertBubbleFill(_ app: XCUIApplication, bubble: XCUIElement, queued: Bool) throws {
        let rect = bubble.frame
        let image = try XCTUnwrap(app.screenshot().image.cgImage)
        let scale = CGFloat(image.width) / app.frame.width
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        func rgb(_ point: CGPoint) throws -> [CGFloat] {
            let pixel = try XCTUnwrap(image.cropping(to: CGRect(x: (point.x * scale).rounded(.down),
                                                               y: (point.y * scale).rounded(.down), width: 1, height: 1)))
            var bytes = [UInt8](repeating: 0, count: 4)
            try bytes.withUnsafeMutableBytes { buffer in
                let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: 1, height: 1,
                    bitsPerComponent: 8, bytesPerRow: 4, space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            }
            return bytes.prefix(3).map(CGFloat.init)
        }
        // Sample the bubble's right padding, never a glyph or rounded corner.
        let actual = try rgb(CGPoint(x: rect.maxX - 5, y: rect.midY))
        if queued {
            let background = try rgb(CGPoint(x: rect.minX - 8, y: rect.midY))
            XCTAssertLessThanOrEqual(actual.max()! - actual.min()!, 8, "Queued bubble fill must be neutral gray")
            XCTAssertGreaterThan(abs(actual[0] - background[0]), 8, "The gray fill must remain distinct from the transcript")
        } else {
            // Navigation glass can tint a top-anchored bubble. Verify that its
            // rendered fill is still visibly blue, not the queued neutral gray.
            XCTAssertGreaterThan(actual[2] - actual[0], 24, "Sent bubbles remain blue when composited")
            XCTAssertGreaterThan(actual[1] - actual[0], 12, "Sent bubbles retain their blue tint")
        }
    }

    func testOfflineSendBuffersFollowupsAndCancelRestoresBeforeNewerDraft() throws {
        let app = launch(["--offline-actions-fixture"])
        app.buttons["session-fixture-1"].tap()
        XCTAssertTrue(app.navigationBars["Session 1"].waitForExistence(timeout: 5))
        let composer = app.descendants(matching: .any).matching(identifier: "message-composer").firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        try assertOfflineBanner(app, over: ["Session 1": .navigationBar, "native-transcript": .table, "chat-composer-controls": .any])
        let lastMessage = app.textViews.matching(NSPredicate(format: "value CONTAINS %@", "fixture-1 message 40")).firstMatch
        XCTAssertTrue(lastMessage.waitForExistence(timeout: 5), "Exercise a resident transcript, not an empty offline view.")
        let transcriptLayout = try stableLayout(app, matching: ["transcript-message-message-40": .cell, "chat-composer-controls": .any])
        let composerFrame = try frame("chat-composer-controls", in: transcriptLayout)
        XCTAssertLessThanOrEqual(lastMessage.frame.maxY, composerFrame.minY, "The last message bubble must remain above the padded composer, not just above the banner.")
        XCTAssertFalse(app.buttons["Send"].isEnabled)
        let original = "First offline message"
        let newer = "Newer draft text"
        composer.tap()
        composer.typeText(original)
        wait(NSPredicate(format: "enabled == true"), on: app.buttons["Send"])
        let controls = element("chat-composer-controls", in: app)
        let originalHeight = controls.frame.height
        app.buttons["Send"].tap()

        let pending = localTranscriptBubbles(app).firstMatch
        XCTAssertTrue(pending.waitForExistence(timeout: 5))
        let firstID = pending.identifier
        XCTAssertEqual(pending.textViews.firstMatch.value as? String, original)
        let queuedLayout = try stableLayout(app, matching: [firstID: .cell, "chat-composer-controls": .any])
        let queuedComposer = try frame("chat-composer-controls", in: queuedLayout)
        XCTAssertEqual(queuedComposer.height, originalHeight, accuracy: 1)
        XCTAssertLessThanOrEqual(pending.frame.maxY, queuedComposer.minY)
        wait(NSPredicate { _, _ in lastMessage.frame.maxY <= pending.frame.minY }, on: lastMessage)
        XCTAssertEqual(queuedBubbles(app).count, 0)
        XCTAssertFalse(app.buttons["Stop"].exists, "Unsent display must not invent a running operation")
        try assertBubbleFill(app, bubble: pending.textViews.firstMatch, queued: false)
        composer.tap()
        composer.typeText(newer)
        wait(NSPredicate(format: "value == %@", newer), on: composer)
        XCTAssertEqual(localTranscriptBubbles(app).count, 1)
        XCTAssertTrue(app.buttons["Send"].isEnabled)
        capture("offline-transcript-message", app: app)
        app.buttons["Cancel Unsent Message"].tap()
        wait(NSPredicate(format: "exists == false"), on: pending)
        let restored = original + "\n\n" + newer
        wait(NSPredicate(format: "value == %@", restored), on: composer)
        XCTAssertTrue(app.buttons["Send"].isEnabled)
        XCTAssertEqual(queuedBubbles(app).count, 0)
        XCTAssertTrue(connectionBanner(app).exists)
        XCTAssertFalse(element("session-notice", in: app).exists)
        _ = try stableLayout(app, matching: ["transcript-message-message-40": .cell])
        try assertBubbleFill(app, bubble: lastMessage, queued: false)

        // The transcript bubble and its follow-up both survive navigation.
        app.buttons["Send"].tap()
        let next = localTranscriptBubbles(app).firstMatch
        XCTAssertTrue(next.waitForExistence(timeout: 5))
        XCTAssertNotEqual(next.identifier, firstID)
        let nextID = next.identifier
        composer.tap(); composer.typeText("Follow-up")
        app.buttons["Send"].tap()
        let followup = queuedBubbles(app).firstMatch
        XCTAssertTrue(followup.waitForExistence(timeout: 3))
        let followupID = followup.identifier
        app.navigationBars["Session 1"].buttons.firstMatch.tap()
        XCTAssertTrue(element("host-picker", in: app).waitForExistence(timeout: 5))
        XCTAssertFalse(next.exists)
        app.buttons["session-fixture-1"].tap()
        XCTAssertTrue(app.navigationBars["Session 1"].waitForExistence(timeout: 5))
        XCTAssertTrue(next.waitForExistence(timeout: 3))
        XCTAssertEqual(next.identifier, nextID)
        XCTAssertEqual(followup.identifier, followupID)
        cancelQueuedBubble(followup, app: app)
        wait(NSPredicate(format: "value == %@", "Follow-up"), on: composer)
        XCTAssertTrue(next.exists)
    }

    func testColdOfflineQueuedBubbleCanBeCancelledAndReplaced() throws {
        let app = launch(["--offline-actions-fixture", "--cold-offline-fixture"])
        app.buttons["session-fixture-1"].tap()
        let composer = element("message-composer", in: app)
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        XCTAssertEqual(app.tables["native-transcript"].cells.count, 0)
        composer.tap(); composer.typeText("Offline")
        app.buttons["Send"].tap()
        let row = queuedBubbles(app).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 3))
        let firstID = row.identifier
        composer.tap(); composer.typeText("Newer")
        cancelQueuedBubble(row, app: app)
        wait(NSPredicate(format: "value == %@", "Offline\n\nNewer"), on: composer)
        XCTAssertEqual(queuedBubbles(app).count, 0)
        XCTAssertTrue(connectionBanner(app).exists)
        app.buttons["Send"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 3))
        XCTAssertNotEqual(row.identifier, firstID)
        cancelQueuedBubble(row, app: app)
        wait(NSPredicate(format: "value == %@", "Offline\n\nNewer"), on: composer)
        XCTAssertFalse(element("session-notice", in: app).exists, "Cancellation must stay silent")
        XCTAssertEqual(app.tables["native-transcript"].cells.count, 0)
    }

    func testComposerAttachmentsWithNativeKeyboard() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--open-composer-fixture", "--composer-attachments-fixture"]
        app.launch()

        let editor = element("message-composer", in: app)
        let remove = app.buttons["Remove Alpine.jpg"]
        let removeFile = app.buttons["Remove Guide.txt"]
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(app.navigationBars["Trail Guide"].waitForExistence(timeout: 10))
        XCTAssertTrue(remove.waitForExistence(timeout: 5))
        XCTAssertTrue(removeFile.waitForExistence(timeout: 5))
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        editor.tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        let draft = "Use this photo.\nCrop it for the cover."
        editor.typeText(draft)
        wait(NSPredicate(format: "value == %@", draft), on: editor)

        let controls = "chat-composer-controls", field = "message-composer", paperclip = "add-attachments", send = "Send"
        let targets: [String: XCUIElement.ElementType] = [controls: .any, field: .any, paperclip: .any, send: .button]
        let withPhoto = try stableLayout(app, matching: targets)
        XCTAssertTrue(keyboard.exists)
        XCTAssertTrue(remove.isHittable)
        XCTAssertTrue(removeFile.isHittable)
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "composer-attachments-native-keyboard"
        screenshot.lifetime = .keepAlways
        self.add(screenshot)

        let editorFrame = try frame(field, in: withPhoto)
        XCTAssertLessThan(remove.frame.maxY, editorFrame.minY)
        XCTAssertLessThan(try frame(paperclip, in: withPhoto).maxX, remove.frame.minX)
        XCTAssertLessThan(remove.frame.maxX, try frame(send, in: withPhoto).minX)
        XCTAssertLessThanOrEqual(editorFrame.maxY, keyboard.frame.minY)

        removeFile.tap()
        wait(NSPredicate(format: "exists == false"), on: removeFile)
        remove.tap()
        wait(NSPredicate(format: "exists == false"), on: remove)
        XCTAssertTrue(keyboard.exists, "Removing an attachment must not dismiss the keyboard.")
        XCTAssertEqual(editor.value as? String, draft)
        let withoutPhoto = try stableLayout(app, matching: targets)
        for name in [field, paperclip, send] {
            assertSameFrame(try frame(name, in: withoutPhoto), try frame(name, in: withPhoto))
        }
        XCTAssertGreaterThan(try frame(controls, in: withPhoto).height, try frame(controls, in: withoutPhoto).height)
        editor.typeText(" Thanks!") // No re-tap: removal must leave the field focused.
        XCTAssertEqual(editor.value as? String, draft + " Thanks!")
    }

    func testCancelledQueueKeepsTheLastAssistantReplyReachableAboveAGrowingComposer() throws {
        let app = launch(["--offline-actions-fixture", "--queue-scroll-fixture"])
        app.buttons["session-fixture-1"].tap()
        let transcript = app.tables["native-transcript"]
        let composer = element("message-composer", in: app)
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        composer.tap()
        let controls = element("chat-composer-controls", in: app)
        let emptyHeight = controls.frame.height
        let queuedText = "Queued first line\nQueued second line\nQueued third line\nQueued fourth line"
        composer.typeText(queuedText)
        app.buttons["Send"].tap()
        XCTAssertTrue(localTranscriptBubbles(app).firstMatch.waitForExistence(timeout: 3))
        composer.tap(); composer.typeText("Newer\nNewer again")
        app.buttons["Cancel Unsent Message"].tap()
        wait(NSPredicate(format: "value == %@", queuedText + "\n\nNewer\nNewer again"), on: composer, timeout: 20)
        XCTAssertEqual(queuedBubbles(app).count, 0)
        XCTAssertFalse(element("session-notice", in: app).exists)
        XCTAssertGreaterThan(controls.frame.height, emptyHeight + 40, "The returned draft must exercise a larger composer.")
        let reply = transcript.cells["transcript-message-queue-tail"].textViews.firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 5))
        wait(NSPredicate { _, _ in reply.isHittable && reply.frame.maxY <= controls.frame.minY - 4 }, on: reply, timeout: 5)
        transcript.swipeUp()
        wait(NSPredicate { _, _ in reply.isHittable && reply.frame.maxY <= controls.frame.minY - 4 }, on: reply, timeout: 5)
        // Remount with the same expanded draft but without a focused keyboard.
        app.navigationBars["Session 1"].buttons.firstMatch.tap()
        XCTAssertTrue(element("host-picker", in: app).waitForExistence(timeout: 5))
        wait(NSPredicate(format: "exists == false"), on: app.keyboards.firstMatch)
        app.buttons["session-fixture-1"].tap()
        XCTAssertTrue(app.navigationBars["Session 1"].waitForExistence(timeout: 5))
        for _ in 0..<4 {
            if reply.exists, reply.isHittable, reply.frame.maxY <= controls.frame.minY - 4 { break }
            transcript.swipeUp(velocity: .fast)
        }
        wait(NSPredicate { _, _ in reply.isHittable && reply.frame.maxY <= controls.frame.minY - 4 }, on: reply, timeout: 5)
        XCTAssertEqual(reply.value as? String, "Latest assistant reply.")
        capture("cancelled-queue-last-assistant-above-composer", app: app)
    }

    func testRecoveringHostMovesQueuedBubbleIntoTranscriptWithSameIdentity() throws {
        let app = launch(["--recovering-host-fixture", "--offline-reconnect-fixture", "--transcript-fixture"])
        app.buttons["session-fixture-1"].tap()
        let composer = element("message-composer", in: app)
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        composer.tap(); composer.typeText("Recover queued input")
        app.buttons["Send"].tap()
        let pending = queuedBubbles(app).firstMatch
        XCTAssertTrue(pending.waitForExistence(timeout: 3))
        let queuedID = pending.identifier
        let rowID = String(queuedID.dropFirst("queued-message-".count))
        _ = try stableLayout(app, matching: [queuedID: .textView])
        let queuedFrame = pending.frame
        XCTAssertTrue(connectionBanner(app).exists)
        XCTAssertEqual(localTranscriptBubbles(app).count, 0)
        try assertBubbleFill(app, bubble: pending, queued: true)
        XCTAssertFalse(app.buttons["Stop"].exists)
        wait(NSPredicate(format: "exists == false"), on: connectionBanner(app), timeout: 25)
        let transcript = app.tables["native-transcript"]
        let answer = transcript.cells["transcript-message-streaming-answer"]
        XCTAssertTrue(answer.waitForExistence(timeout: 10), "Fresh validation must automatically drain the unsent message")
        let accepted = transcript.cells["transcript-message-\(rowID)"]
        let bubble = accepted.textViews.firstMatch
        wait(NSPredicate(format: "hittable == true"), on: bubble)
        XCTAssertEqual(queuedBubbles(app).count, 0)
        XCTAssertEqual(localTranscriptBubbles(app).count, 1)
        XCTAssertEqual(bubble.value as? String, "Recover queued input")
        XCTAssertEqual(bubble.frame.width, queuedFrame.width, accuracy: 1)
        XCTAssertEqual(bubble.frame.height, queuedFrame.height, accuracy: 1)
        XCTAssertEqual(bubble.frame.maxX, queuedFrame.maxX, accuracy: 1)
        try assertBubbleFill(app, bubble: bubble, queued: false)
        XCTAssertFalse(transcript.cells["transcript-message-submitted-user"].exists,
                       "Server reconciliation must preserve the local row instead of duplicating it")
        capture("queued-bubble-auto-dispatched-same-row", app: app)
    }

    func testConnectionFailureAndRecoveryPreserveComposerLayoutAndKeyboardFocus() throws {
        // Leave the first real attempt pending long enough to focus the composer,
        // then fail once and recover via the store's ordinary observer loop.
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--recovering-host-fixture", "--delayed-host-failure-fixture"]
        app.launch()
        XCTAssertTrue(app.buttons["session-fixture-1"].waitForExistence(timeout: 5))
        app.buttons["session-fixture-1"].tap()
        let composer = element("message-composer", in: app)
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        composer.tap(); composer.typeText("Focus")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        let targets: [String: XCUIElement.ElementType] = [
            "Session 1": .navigationBar, "message-composer": .any, "chat-composer-controls": .any, "inputView": .any
        ]
        let pending = try stableLayout(app, matching: targets)
        XCTAssertFalse(connectionBanner(app).exists, "The initial attempt must still be pending, without a pill.")
        XCTAssertTrue(connectionBanner(app).waitForExistence(timeout: 20))
        let failed = try assertOfflineBanner(app, over: targets)
        for name in targets.keys { assertSameFrame(try frame(name, in: failed), try frame(name, in: pending)) }
        composer.typeText(" A") // No re-tap after the window's pill appears.
        XCTAssertEqual(composer.value as? String, "Focus A")

        wait(NSPredicate(format: "exists == false"), on: connectionBanner(app), timeout: 40)
        let recovered = try stableLayout(app, matching: targets)
        for name in targets.keys { assertSameFrame(try frame(name, in: recovered), try frame(name, in: pending)) }
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        composer.typeText(" B") // No re-tap after recovery either.
        XCTAssertEqual(composer.value as? String, "Focus A B")
        XCTAssertFalse(element("session-notice", in: app).exists)
        capture("connection-transitions-preserve-composer-and-focus", app: app)
    }

    func testDelayedFirstStartupConnectsWithoutShowingFailureBanner() throws {
        // Do not use launch(): it waits for the banner to disappear and would
        // accidentally accept a startup flash. This starts with no cached data.
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--delayed-startup-fixture"]
        app.launch()
        XCTAssertTrue(app.buttons["New Session"].waitForExistence(timeout: 5))
        let rootTargets: [String: XCUIElement.ElementType] = [
            "host-picker": .any, "session-list": .any, "New Session": .button, "home-settings": .button
        ]
        let pendingRoot = try stableLayout(app, matching: rootTargets)
        let pendingUntil = Date().addingTimeInterval(1.5)
        repeat {
            XCTAssertFalse(connectionBanner(app).exists, "A pending first connection is not a failure.")
            XCTAssertFalse(app.buttons["session-fixture-1"].exists, "The delayed first read must still be pending.")
        } while Date() < pendingUntil
        capture("first-startup-pending-no-banner", app: app)
        app.buttons["New Session"].tap()
        XCTAssertTrue(app.navigationBars["New Session"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Create"].isEnabled, "Verify the first connection is still pending, not already recovered.")
        XCTAssertFalse(connectionBanner(app).exists)
        let sheetTargets: [String: XCUIElement.ElementType] = [
            "New Session": .navigationBar, "new-session-form": .any, "Cancel": .button, "Create": .button
        ]
        let pendingSheet = try stableLayout(app, matching: sheetTargets)
        wait(NSPredicate(format: "enabled == true"), on: app.buttons["Create"], timeout: 15)
        let readySheet = try stableLayout(app, matching: sheetTargets)
        for name in sheetTargets.keys { assertSameFrame(try frame(name, in: readySheet), try frame(name, in: pendingSheet)) }
        XCTAssertFalse(connectionBanner(app).exists)
        XCTAssertFalse(element("session-notice", in: app).exists)
        capture("first-startup-success-no-banner", app: app)
        app.buttons["Cancel"].tap()
        wait(NSPredicate(format: "exists == false"), on: app.navigationBars["New Session"])
        let readyRoot = try stableLayout(app, matching: rootTargets)
        for name in rootTargets.keys { assertSameFrame(try frame(name, in: readyRoot), try frame(name, in: pendingRoot)) }
        XCTAssertFalse(connectionBanner(app).exists)
    }

    func testAutomaticReconnectDoesNotMoveRootControlsOrScrollInsets() throws {
        let app = launch(["--recovering-host-fixture"])
        let targets: [String: XCUIElement.ElementType] = [
            "host-picker": .any, "session-list": .any, "New Session": .button,
            "home-settings": .button, "session-fixture-1": .button
        ]
        let offline = try assertOfflineBanner(app, over: targets)
        let list = element("session-list", in: app)
        scrollToBottom(list)
        let offlineEnd = try stableLayout(app, matching: ["session-fixture-12": .button])
        let offlineLastRow = try frame("session-fixture-12", in: offlineEnd)
        XCTAssertLessThanOrEqual(offlineLastRow.maxY, try frame("New Session", in: offline).minY)
        let offlineImage = app.screenshot()
        XCTAssertTrue(connectionBanner(app).exists)

        // No refresh, scene transition or extra scroll: recovery must neither
        // change the usable inset nor move the last row at the scroll limit.
        wait(NSPredicate(format: "exists == false"), on: connectionBanner(app), timeout: 40)
        let onlineEnd = try stableLayout(app, matching: ["session-fixture-12": .button])
        assertSameFrame(try frame("session-fixture-12", in: onlineEnd), offlineLastRow)
        try assertConnectionPillSurroundingsUnchanged(app, before: offlineImage, frame: frame("host-connection-banner", in: offline))
        list.swipeDown()
        list.swipeDown()
        let online = try stableLayout(app, matching: targets)
        for name in targets.keys { assertSameFrame(try frame(name, in: online), try frame(name, in: offline)) }
        XCTAssertFalse(element("session-notice", in: app).exists)
        XCTAssertTrue(app.buttons["New Session"].isHittable)
        capture("host-recovered-unchanged-root-layout", app: app)
    }

    func testAutomaticReconnectDoesNotMoveNewSessionForm() throws {
        let app = launch(["--recovering-host-fixture"])
        app.buttons["New Session"].tap()
        XCTAssertTrue(app.navigationBars["New Session"].waitForExistence(timeout: 5))
        let targets: [String: XCUIElement.ElementType] = [
            "New Session": .navigationBar, "new-session-form": .any, "Create": .button, "Cancel": .button
        ]
        try assertOfflineBanner(app, over: targets)
        XCTAssertFalse(app.buttons["Create"].isEnabled)
        let workspace = app.buttons["new-session-workspace"]
        XCTAssertFalse(workspace.isEnabled)
        var endTargets = targets
        endTargets["new-session-tools"] = .button
        endTargets["new-session-workspace"] = .button
        let offlineEnd = try stableLayout(app, matching: endTargets)
        XCTAssertTrue(app.buttons["new-session-tools"].isHittable)
        XCTAssertTrue(connectionBanner(app).exists)

        wait(NSPredicate(format: "exists == false"), on: connectionBanner(app), timeout: 40)
        let onlineEnd = try stableLayout(app, matching: endTargets)
        for name in endTargets.keys { assertSameFrame(try frame(name, in: onlineEnd), try frame(name, in: offlineEnd)) }
        wait(NSPredicate(format: "enabled == true"), on: app.buttons["Create"])
        XCTAssertTrue(app.buttons["Cancel"].isHittable)
        capture("host-recovered-unchanged-sheet-layout", app: app)
        wait(NSPredicate(format: "enabled == true"), on: workspace)
        workspace.tap()
        let folderBar = app.navigationBars["Workspace"]
        XCTAssertTrue(folderBar.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["host-folder-/Fixture/Workspace/Sources"].waitForExistence(timeout: 5),
                      "Automatic recovery must re-enable normal host-folder browsing.")
        folderBar.buttons.firstMatch.tap()
        app.navigationBars["New Session"].buttons["Cancel"].tap()
    }

    func testActiveSessionIndicatorsIncludeApprovalAndCancellation() {
        let app = launch(["--activity-fixture"])
        for index in 1...3 {
            let spinner = app.activityIndicators["session-active-fixture-\(index)"]
            XCTAssertTrue(spinner.waitForExistence(timeout: 5))
            XCTAssertGreaterThan(spinner.frame.width, 12)
            XCTAssertLessThanOrEqual(spinner.frame.width, 18)
            XCTAssertLessThan(spinner.frame.midY, app.buttons["session-fixture-\(index)"].frame.midY)
            XCTAssertEqual(spinner.frame.maxX, app.buttons["session-fixture-\(index)"].frame.maxX, accuracy: 3)
        }
        for index in 4...6 {
            XCTAssertFalse(app.activityIndicators["session-active-fixture-\(index)"].exists)
        }
    }

    @discardableResult private func openTools(_ app: XCUIApplication) -> XCUIElement {
        app.buttons["new-session-tools"].tap()
        XCTAssertTrue(app.navigationBars["Permissions"].waitForExistence(timeout: 5))
        return element("new-session-tools-list", in: app)
    }

    private func leaveTools(_ app: XCUIApplication) {
        app.navigationBars["Permissions"].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["New Session"].waitForExistence(timeout: 5))
    }

    func testFolderHierarchyAboveInitialWorkspaceAndCancelOrChoose() {
        let app = launch(["--multi-host-fixture"])
        app.buttons["New Session"].tap()
        let workspace = app.buttons["new-session-workspace"]
        XCTAssertTrue(workspace.label.contains("Choose workspace"))
        XCTAssertTrue(app.buttons["new-session-tools"].isHittable)
        XCTAssertFalse(app.buttons["permission-terminal"].exists)
        XCTAssertTrue(app.buttons["Create"].isEnabled)
        capture("Exec-New-Session", app: app)
        workspace.tap()
        let list = element("host-folder-list", in: app)
        let up = list.buttons["up one level"]
        up.tap()
        let example = list.buttons["host-folder-/Fixture/Projects/Example"]
        XCTAssertTrue(example.waitForExistence(timeout: 5))
        XCTAssertEqual(list.buttons.firstMatch.label, up.label)
        let bar = app.navigationBars["Projects"]
        let location = element("host-folder-path", in: app)
        XCTAssertEqual(location.label, "Location")
        XCTAssertEqual(location.value as? String, "/Fixture/Projects")
        XCTAssertLessThan(location.frame.maxY, up.frame.minY)
        XCTAssertFalse(bar.buttons["Projects"].exists, "The title is not a menu.")
        let choose = app.buttons["Choose"]
        XCTAssertTrue(choose.exists)
        XCTAssertEqual(choose.value as? String, "/Fixture/Projects")
        let chooseFrame = choose.frame
        XCTAssertGreaterThan(chooseFrame.midX, app.frame.midX)
        capture("Exec-Choose-Folder", app: app)
        example.tap()
        wait(NSPredicate(format: "value == %@", "/Fixture/Projects/Example"), on: choose)
        assertSameFrame(choose.frame, chooseFrame)
        XCTAssertEqual(location.value as? String, "/Fixture/Projects/Example")
        XCTAssertFalse(app.buttons["Cancel"].exists)
        up.tap()
        XCTAssertTrue(example.waitForExistence(timeout: 5))
        assertSameFrame(choose.frame, chooseFrame)
        XCTAssertEqual(choose.value as? String, "/Fixture/Projects")
        XCTAssertEqual(location.value as? String, "/Fixture/Projects")
        location.tap()
        XCTAssertFalse(app.alerts["Folder Path"].exists, "Location is information, not a navigation action.")
        location.press(forDuration: 0.8)
        app.buttons["Copy Path"].tap()
        bar.buttons.firstMatch.tap()
        XCTAssertTrue(workspace.waitForExistence(timeout: 5), "Nested Up must pop, not stack another parent page.")
        XCTAssertTrue(workspace.label.contains("Choose workspace"), "Back discards folder browsing.")

        workspace.tap()
        up.tap()
        example.tap()
        let edge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.5))
        edge.press(forDuration: 0.05, thenDragTo: edge.withOffset(CGVector(dx: app.frame.width * 0.75, dy: 0)))
        XCTAssertTrue(example.isHittable, "Edge-swipe Back returns to the enclosing directory.")
        choose.tap()
        XCTAssertTrue(workspace.label.contains("/Fixture/Projects"), "Popping must retarget Choose to the parent.")
        workspace.tap()
        up.tap()
        XCTAssertTrue(app.buttons["host-folder-/Fixture/Projects"].waitForExistence(timeout: 5))
        up.tap()
        let fixture = list.buttons["host-folder-/Fixture"]
        XCTAssertTrue(fixture.waitForExistence(timeout: 5))
        XCTAssertFalse(up.exists, "No inferred parent above the host root.")
        fixture.tap()
        app.buttons["host-folder-/Fixture/Projects"].tap()
        example.tap()
        wait(NSPredicate(format: "value == %@", "/Fixture/Projects/Example"), on: choose)
        choose.tap()
        XCTAssertTrue(workspace.label.contains("/Fixture/Projects/Example"))
    }

    func testWorkspaceAndChildShowFolderTitlesBeforeTheirListingsLoad() throws {
        let app = launch(["--slow-workspace", "--slow-folders"])
        app.buttons["New Session"].tap()
        app.buttons["new-session-workspace"].tap()
        let sources = app.buttons["host-folder-/Fixture/Workspace/Sources"]
        let workspacePage = descendants(try app.snapshot())
        XCTAssertTrue(workspacePage.contains { $0.elementType == .navigationBar && $0.identifier == "Workspace" })
        XCTAssertEqual(workspacePage.first { $0.identifier == "host-folder-path" }?.value as? String, "/Fixture/Workspace")
        XCTAssertFalse(workspacePage.contains { $0.identifier == "host-folder-/Fixture/Workspace/Sources" })
        XCTAssertTrue(sources.waitForExistence(timeout: 10))
        sources.tap()

        // Sample the pending page once so these assertions all refer to the same state.
        let pending = descendants(try app.snapshot())
        XCTAssertTrue(pending.contains { $0.elementType == .button && $0.label == "up one level" })
        XCTAssertFalse(pending.contains { $0.identifier.hasPrefix("host-folder-/") }, "No parent or child rows while loading.")
        XCTAssertEqual(pending.first { $0.identifier == "host-folder-path" }?.value as? String, "/Fixture/Workspace/Sources")
        XCTAssertTrue(pending.contains { $0.elementType == .navigationBar && $0.identifier == "Sources" })
        XCTAssertFalse(pending.contains { $0.label == "Loading folders" || $0.label == "No subfolders" })

        let child = app.buttons["host-folder-/Fixture/Workspace/Sources/App"]
        XCTAssertTrue(child.waitForExistence(timeout: 10))
        XCTAssertEqual(element("host-folder-path", in: app).value as? String, "/Fixture/Workspace/Sources")
        XCTAssertTrue(app.navigationBars["Sources"].exists)
        XCTAssertTrue(app.buttons["up one level"].exists)
        XCTAssertFalse(sources.exists)
        XCTAssertFalse(app.buttons["host-folder-/Fixture/Workspace/Tests"].exists)
    }

    func testFolderFailureAndLateSiblingReplyKeepLastValidChoice() {
        let app = launch(["--slow-folders"])
        app.buttons["New Session"].tap()
        let workspace = app.buttons["new-session-workspace"]
        workspace.tap()
        app.buttons["host-folder-/Fixture/Workspace/Unavailable"].tap()
        XCTAssertTrue(app.staticTexts["Fixture folder is unavailable."].waitForExistence(timeout: 5))
        let location = element("host-folder-path", in: app)
        XCTAssertEqual(location.value as? String, "/Fixture/Workspace", "A failed read cannot become the displayed location.")
        let choose = app.buttons["Choose"]
        XCTAssertEqual(choose.value as? String, "/Fixture/Workspace")
        XCTAssertTrue(choose.isEnabled)
        let up = app.buttons["up one level"]
        up.tap()
        let sources = app.buttons["host-folder-/Fixture/Workspace/Sources"]
        XCTAssertTrue(sources.waitForExistence(timeout: 5))
        sources.tap()
        XCTAssertFalse(app.buttons["host-folder-/Fixture/Workspace/Sources/App"].exists, "Leave Sources before its listing resolves.")
        up.tap()
        let tests = app.buttons["host-folder-/Fixture/Workspace/Tests"]
        XCTAssertTrue(tests.waitForExistence(timeout: 5))
        tests.tap()
        wait(NSPredicate(format: "value == %@", "/Fixture/Workspace/Tests"), on: choose)
        // Observe through the delayed Sources response, not just before it arrives.
        let stale = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value != %@", "/Fixture/Workspace/Tests"), object: choose)
        stale.isInverted = true
        XCTAssertEqual(XCTWaiter.wait(for: [stale], timeout: 6), .completed)
        choose.tap()
        XCTAssertTrue(workspace.label.contains("/Fixture/Workspace/Tests"))
    }

    func testPermissionMenusConfirmTerminal() {
        let app = launch()
        app.buttons["New Session"].tap()
        openTools(app)
        for row in ["readFiles", "editFiles", "web", "previews", "images", "screen", "terminal"] {
            XCTAssertTrue(app.buttons["permission-\(row)"].exists)
        }
        let terminal = app.buttons["permission-terminal"]
        wait(NSPredicate(format: "enabled == true"), on: terminal)
        XCTAssertEqual(terminal.value as? String, "Off")
        terminal.tap()
        app.buttons["Allow"].tap()
        app.alerts.buttons["Cancel"].tap()
        XCTAssertEqual(terminal.value as? String, "Off")
        terminal.tap()
        app.buttons["Allow"].tap()
        app.alerts.buttons["Allow Terminal"].tap()
        XCTAssertEqual(terminal.value as? String, "Allow")
    }

    func testTerminalSessionGrantStillRequiresConfirmation() {
        let app = launch(["--approval-fixture"])
        app.buttons["session-fixture-1"].tap()
        let grant = app.buttons["Allow for session"]
        XCTAssertTrue(grant.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Always deny"].isHittable)
        XCTAssertTrue(app.buttons["Allow once"].isHittable)
        grant.tap()
        app.alerts.buttons["Cancel"].tap()
        XCTAssertTrue(grant.isEnabled)
        grant.tap()
        app.alerts.buttons["Allow Terminal"].tap()
        wait(NSPredicate(format: "exists == false"), on: grant)
        XCTAssertFalse(app.buttons["session-permissions"].exists)
    }

    func testToolPermissionsCanOnlyBeEditedBeforeSessionCreation() {
        let app = launch(["--creation-permissions-fixture"])
        app.buttons["New Session"].tap()
        openTools(app)
        let web = app.buttons["permission-web"]
        wait(NSPredicate(format: "enabled == true"), on: web)
        web.tap()
        app.buttons["Ask"].tap()
        leaveTools(app)
        app.buttons["Create"].tap()
        // The fixture only accepts creation if the request includes the draft edit.
        XCTAssertTrue(app.navigationBars["New Session 1"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse(app.buttons["session-permissions"].exists)
    }

    func testNewSessionCreationForcesOrchestrationActiveWithUntouchedHostDefaults() {
        let app = launch(["--orchestration-defaults-fixture"])
        app.buttons["New Session"].tap()
        XCTAssertTrue(app.navigationBars["New Session"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Create"].isEnabled)
        app.buttons["Create"].tap()
        // The fake host rejects omission, disabled orchestration, lost inherited
        // unavailable names, or changes to the shared settings in this fixture.
        XCTAssertTrue(app.navigationBars["New Session 1"].waitForExistence(timeout: 10), app.debugDescription)
    }

    func testNewSessionUnavailableAndUnknownToolsKeepInheritedPermissionsAndLocalEdits() {
        let app = launch(["--tool-availability-fixture"])
        app.buttons["New Session"].tap()
        let form = openTools(app)
        let editable = app.buttons["permission-editFiles"]
        wait(NSPredicate(format: "enabled == true"), on: editable)
        editable.tap()
        app.buttons["Off"].tap()
        scrollToBottom(form)
        for (row, value) in [("screen", "Ask"), ("terminal", "Off"), ("images", "Ask")] {
            let control = app.buttons["permission-\(row)"]
            XCTAssertFalse(control.isEnabled)
            XCTAssertEqual(control.value as? String, value)
        }
        XCTAssertFalse(app.staticTexts["Fixture availability reason must not be displayed."].exists)
        leaveTools(app)
        app.buttons["new-session-model"].tap()
        app.buttons["Fixture Basic"].tap()
        openTools(app)
        wait(NSPredicate(format: "enabled == true"), on: editable)
        XCTAssertEqual(editable.value as? String, "Off")
    }

    func testNewSessionLoadingToolsAreNoninteractiveWithoutChangingPermissions() {
        let app = launch(["--slow-tool-availability"])
        app.buttons["New Session"].tap()
        scrollToBottom(openTools(app))
        let shell = app.buttons["permission-terminal"]
        XCTAssertFalse(shell.isEnabled)
        XCTAssertEqual(shell.value as? String, "Off")
        wait(NSPredicate(format: "enabled == true"), on: shell, timeout: 20)
        XCTAssertEqual(shell.value as? String, "Off")
    }

    func testNewSessionToolsStaySelectedWhenChoosingDuringFolderRead() {
        let app = launch(["--slow-folders"])
        app.buttons["New Session"].tap()
        XCTAssertTrue(app.navigationBars["New Session"].waitForExistence(timeout: 5))
        let form = openTools(app)
        let shell = app.buttons["permission-terminal"]
        scrollToBottom(form)
        XCTAssertTrue(shell.waitForExistence(timeout: 5))
        wait(NSPredicate(format: "enabled == true"), on: shell)
        XCTAssertEqual(shell.value as? String, "Off")
        shell.tap()
        app.buttons["Ask"].tap()
        XCTAssertEqual(shell.value as? String, "Ask")
        leaveTools(app)
        app.buttons["new-session-workspace"].tap()
        let sources = app.buttons["host-folder-/Fixture/Workspace/Sources"]
        XCTAssertTrue(sources.waitForExistence(timeout: 5))
        sources.tap()
        XCTAssertFalse(app.buttons["host-folder-/Fixture/Workspace/Sources/App"].exists, "The child listing must still be pending.")
        let choose = app.navigationBars["Sources"].buttons["Choose"]
        XCTAssertTrue(choose.isEnabled, "The last valid folder remains selectable while loading.")
        XCTAssertEqual(choose.value as? String, "/Fixture/Workspace")
        choose.tap()
        XCTAssertTrue(app.navigationBars["New Session"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["new-session-workspace"].label.contains("/Fixture/Workspace"))
        scrollToBottom(openTools(app))
        XCTAssertTrue(shell.waitForExistence(timeout: 5))
        XCTAssertEqual(shell.value as? String, "Ask", "Returning from the picker must not reset the draft.")
        leaveTools(app)
        XCTAssertTrue(app.buttons["Create"].isEnabled)
        app.buttons["Create"].tap()
        XCTAssertTrue(app.navigationBars["New Session 1"].waitForExistence(timeout: 10), app.debugDescription)
    }

    func testChildrenAreSelectableInsideTheirParentCard() {
        let app = launch(["--subagent-fixture"])
        let parent = app.buttons["session-fixture-1"]
        let child = app.buttons["session-fixture-2"]
        let sibling = app.buttons["session-fixture-3"]
        XCTAssertGreaterThan(child.frame.minY, parent.frame.minY)
        XCTAssertLessThan(sibling.frame.maxY, parent.frame.maxY)
        XCTAssertLessThan(child.frame.height, parent.frame.height)
        XCTAssertEqual(child.frame.minX, parent.frame.minX, accuracy: 1)
        XCTAssertEqual(child.label, "Session 2")
        XCTAssertFalse(app.activityIndicators["session-active-fixture-2"].exists)
        capture("embedded-child-sessions", app: app)
        child.tap()
        XCTAssertTrue(app.navigationBars["Session 2"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()
        parent.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12)).tap()
        XCTAssertTrue(app.navigationBars["Session 1"].waitForExistence(timeout: 5))
    }

    func testToolGroupsShowOnlyRunningToolActivityWithoutThinkingRow() {
        let app = launch(["--tool-fixture"])
        app.buttons["session-fixture-1"].tap()
        XCTAssertTrue(app.navigationBars["Tool Group"].waitForExistence(timeout: 5))
        let table = app.tables.firstMatch
        XCTAssertTrue(table.waitForExistence(timeout: 5))
        XCTAssertEqual(table.cells.count, 1)
    }

    func testUserMessagesKeepAConsistentBubbleWidth() {
        let app = launch(["--bubble-fixture"])
        app.buttons["session-fixture-1"].tap()
        XCTAssertTrue(app.navigationBars["Bubble Width"].waitForExistence(timeout: 5))
        let short = app.textViews.matching(NSPredicate(format: "value == %@", "Short")).firstMatch
        let longer = app.textViews.matching(NSPredicate(format: "value BEGINSWITH %@", "A longer user message")).firstMatch
        XCTAssertTrue(short.waitForExistence(timeout: 5))
        XCTAssertTrue(longer.waitForExistence(timeout: 5))
        XCTAssertEqual(short.frame.width, longer.frame.width, accuracy: 1)
        XCTAssertEqual(short.frame.maxX, longer.frame.maxX, accuracy: 1)
        capture("consistent-blue-user-bubbles", app: app)
    }

    private func launchUnpaired(_ arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--unpaired-fixture"] + arguments
        app.launch()
        return app
    }

    func testUnpairedStartLayoutAndNavigation() {
        let app = launchUnpaired()
        let title = app.staticTexts["Pair Device"]
        let description = app.staticTexts["Create a pairing invitation on your host in Exec → Settings → Remote Access."]
        let scan = app.buttons["Scan Pairing QR Code"], manual = app.buttons["Set Up Manually"]
        let settings = app.buttons["home-settings"]
        XCTAssertTrue(scan.waitForExistence(timeout: 5))
        let screen = app.frame
        for item in [title, description, scan, manual] {
            XCTAssertEqual(item.frame.midX, screen.midX, accuracy: 2)
        }
        XCTAssertLessThan(title.frame.maxY, description.frame.minY)
        XCTAssertLessThan(description.frame.maxY, scan.frame.minY)
        XCTAssertLessThan(scan.frame.minY - description.frame.maxY, scan.frame.height)
        XCTAssertLessThan(scan.frame.width, screen.width * 0.8)
        XCTAssertLessThan(scan.frame.maxY, manual.frame.minY)
        XCTAssertLessThan(manual.frame.minY - scan.frame.maxY, manual.frame.height)
        XCTAssertFalse(settings.exists)
        XCTAssertFalse(app.buttons["New Session"].exists)
        capture("pair-device", app: app)

        scan.tap()
        let scanner = app.navigationBars["Pair via QR Code"]
        XCTAssertTrue(scanner.waitForExistence(timeout: 5))
        scanner.buttons["Back"].tap()
        XCTAssertTrue(manual.isHittable)
    }

    func testUnpairedActionsRemainReachableAtAccessibilitySize() {
        let app = launchUnpaired(["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        let manual = app.buttons["Set Up Manually"]
        XCTAssertFalse(app.buttons["home-settings"].exists)
        if !manual.isHittable { app.scrollViews.firstMatch.swipeUp() }
        manual.tap()
        XCTAssertTrue(app.alerts["Set Up Manually"].waitForExistence(timeout: 5))
    }

    private func openManualPairing(_ app: XCUIApplication) -> XCUIElement {
        XCTAssertTrue(app.buttons["Scan Pairing QR Code"].waitForExistence(timeout: 5))
        app.buttons["Set Up Manually"].tap()
        let input = app.alerts["Set Up Manually"].textFields.firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        return input
    }

    private func pairingInvitation(expires: Double) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: [
            "version": 1, "relay": "ws://127.0.0.1:1",
            "route": String(repeating: "0", count: 64),
            "hostKey": Data(repeating: 0, count: 32).base64EncodedString(),
            "secret": String(repeating: "1", count: 64),
            "expires": expires, "localDevelopment": true
        ])
        return String(decoding: data, as: UTF8.self)
    }

    func testManualPairingAcceptsCodeAndIgnoresSurroundingWhitespace() throws {
        let app = launchUnpaired()
        let input = openManualPairing(app)
        let pair = app.buttons["Pair Device"]
        XCTAssertFalse(pair.isEnabled)
        input.tap()
        input.typeText("  ")
        XCTAssertFalse(pair.isEnabled)
        input.typeText(try pairingInvitation(expires: Date().timeIntervalSince1970 + 600) + "  ")
        XCTAssertTrue(pair.isEnabled)
        pair.tap()
        XCTAssertTrue(app.buttons["session-fixture-1"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["New Session"].isEnabled)
    }

    func testManualPairingRejectsExpiredInvitations() throws {
        let app = launchUnpaired()
        let input = openManualPairing(app)
        input.tap()
        input.typeText(try pairingInvitation(expires: 1))
        app.buttons["Pair Device"].tap()
        XCTAssertTrue(app.staticTexts["This invitation has expired. Create a new pairing invitation on the host."].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Scan Pairing QR Code"].exists)
        XCTAssertFalse(app.buttons["session-fixture-1"].exists)
    }

    func testRunningSessionFullSwipeAndRevealedActionRequireConfirmation() {
        let app = launch(["--activity-fixture"])
        let row = app.buttons["session-fixture-1"]
        let activity = element("session-active-fixture-1", in: app)
        XCTAssertTrue(activity.exists)
        let alert = app.alerts["Delete Session?"]

        row.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5))
            .press(forDuration: 0.05, thenDragTo: row.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5)))
        XCTAssertTrue(alert.waitForExistence(timeout: 3))
        XCTAssertTrue(row.exists, "A full swipe must not remove the session before confirmation.")
        alert.buttons["Cancel"].tap()
        XCTAssertTrue(row.isHittable)
        XCTAssertTrue(activity.exists, "Cancelling the alert must leave the session running.")

        row.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5))
            .press(forDuration: 0.05, thenDragTo: row.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.5)))
        XCTAssertFalse(alert.exists, "A partial swipe only reveals the action.")
        let action = app.buttons["Delete"].firstMatch
        XCTAssertTrue(action.isEnabled)
        action.tap()
        XCTAssertTrue(alert.waitForExistence(timeout: 3))
        XCTAssertTrue(row.exists)
        alert.buttons["Delete"].tap()
        wait(NSPredicate(format: "exists == false"), on: row)
        XCTAssertTrue(app.buttons["session-fixture-2"].exists, "Confirmation must only delete the targeted session.")
    }

    private func deleteMiddleSession(_ app: XCUIApplication) {
        let row = app.buttons["session-fixture-3"]
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5))
            .press(forDuration: 0.05, thenDragTo: row.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.5)))
        app.buttons["Delete"].firstMatch.tap()
        let alert = app.alerts["Delete Session?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 3))
        alert.buttons["Delete"].tap()
        // The fake host takes three seconds to respond. Check the actual row
        // removal now, not just UIKit's transient destructive-swipe animation.
        XCTAssertFalse(row.exists)
        capture("deletion-pending", app: app)
    }
    func testDeletionStaysHiddenWhenAcceptedButRefreshFails() {
        let app = launch(["--refresh-fails"])
        let firstRowY = app.buttons["session-fixture-1"].frame.minY
        deleteMiddleSession(app)
        XCTAssertTrue(app.staticTexts["Fixture refresh failed."].waitForExistence(timeout: 8))
        XCTAssertEqual(app.buttons["session-fixture-1"].frame.minY, firstRowY, accuracy: 1,
                       "A floating notice must not shift the session list.")
        XCTAssertFalse(app.buttons["session-fixture-3"].exists)
        XCTAssertTrue(app.buttons["session-fixture-4"].exists)
        capture("deletion-accepted-refresh-failed", app: app)
        let notice = element("session-notice", in: app)
        notice.buttons["dismiss-session-notice"].tap()
        // The fixture keeps rejecting catalog reads, so another failure can
        // legitimately report a new notice. Dismissing must never move rows.
        XCTAssertEqual(app.buttons["session-fixture-1"].frame.minY, firstRowY, accuracy: 1)
    }
    func testDeletionFailureRestoresSessionAndNoticeSupportsSwipeDismissal() {
        let app = launch(["--delete-fails"])
        deleteMiddleSession(app)
        let failure = app.staticTexts["Fixture deletion failed."]
        XCTAssertTrue(failure.waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["session-fixture-3"].exists)
        let notice = element("session-notice", in: app)
        XCTAssertTrue(notice.exists)
        XCTAssertTrue(notice.buttons["dismiss-session-notice"].isHittable)
        notice.tap()
        XCTAssertTrue(failure.exists, "Normal taps must not dismiss an error.")
        for offset in [CGVector(dx: 120, dy: 0), CGVector(dx: 0, dy: -80), CGVector(dx: 0, dy: 20)] {
            dragNotice(notice, by: offset)
            XCTAssertTrue(failure.exists, "Horizontal, upward and short drags must not dismiss an error.")
        }
        capture("deletion-restored-red-notice", app: app)
        dragNotice(notice, by: CGVector(dx: 0, dy: 80))
        wait(NSPredicate(format: "exists == false"), on: notice)
        XCTAssertTrue(app.buttons["session-fixture-3"].exists, "Dismissing an error must not retry the failed deletion.")
    }
}
