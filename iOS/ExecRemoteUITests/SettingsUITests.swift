import XCTest

/// Compile with build-for-testing; run only on a simulator reserved for UI checks.
@MainActor final class SettingsUITests: XCTestCase {
    private func wait(_ predicate: NSPredicate, on element: XCUIElement, timeout: TimeInterval = 10) {
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: timeout), .completed)
    }
    private func launch(_ arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--settings-fixture"] + arguments
        app.launch()
        XCTAssertTrue(app.buttons["session-fixture-1"].waitForExistence(timeout: 10))
        wait(NSPredicate(format: "enabled == true"), on: app.buttons["home-settings"])
        if !arguments.contains("--settings-offline") {
            wait(NSPredicate(format: "enabled == true"), on: app.buttons["New Session"])
        }
        return app
    }
    private func openSettings(_ app: XCUIApplication) {
        app.buttons["home-settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["On This Device"].exists)
        XCTAssertFalse(app.staticTexts["Shared Agent Settings"].exists)
    }
    private func closeSettings(_ app: XCUIApplication) {
        let notice = app.descendants(matching: .any).matching(identifier: "session-notice").firstMatch
        if notice.exists && notice.isHittable {
            let start = notice.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.3))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 80)))
        }
        app.buttons["settings-done"].tap()
        wait(NSPredicate(format: "exists == false"), on: app.navigationBars["Settings"])
    }
    private func toggleSwitch(_ element: XCUIElement) {
        let expected = (element.value as? String) == "1" ? "0" : "1"
        // Native form accessibility can include the label in the switch frame.
        element.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        wait(NSPredicate(format: "value == %@", expected), on: element)
    }
    private func promptField(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "settings-system-prompt").firstMatch
    }

    private func checkOptimisticModelSelection(accepted: Bool) {
        let app = launch(accepted ? ["--slow-model-save"] : ["--slow-model-save", "--model-save-fails"])
        openSettings(app)
        app.buttons["settings-link-Default Model"].tap()
        let old = app.buttons["Fixture Reasoning"], selected = app.buttons["Fixture Basic"]
        wait(NSPredicate(format: "enabled == true"), on: selected)
        XCTAssertTrue(old.isSelected)
        XCTAssertFalse(selected.isSelected)
        let frame = selected.frame
        selected.tap()
        wait(NSPredicate(format: "enabled == false AND selected == true"), on: selected, timeout: 2)
        XCTAssertFalse(old.isSelected)
        XCTAssertEqual(selected.frame, frame)
        wait(NSPredicate(format: "enabled == true"), on: selected)
        XCTAssertEqual(selected.isSelected, accepted)
        XCTAssertEqual(old.isSelected, !accepted)
        XCTAssertEqual(selected.frame, frame)
    }

    func testDefaultModelCheckmarkStaysOnConfirmation() { checkOptimisticModelSelection(accepted: true) }
    func testDefaultModelCheckmarkRevertsOnRejection() { checkOptimisticModelSelection(accepted: false) }

    func testPromptRowFitsItsTextAsLinesAreAddedAndRemoved() {
        let app = launch()
        openSettings(app)
        app.buttons["settings-link-System Prompt"].tap()
        let editor = promptField(app)
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        let cell = app.cells.containing(.any, identifier: "settings-system-prompt").firstMatch
        let compactHeight = cell.frame.height
        XCTAssertLessThan(compactHeight, 100, "A short prompt should not reserve an empty editor area.")
        editor.tap()
        let extra = String(repeating: "\nx", count: 10)
        editor.typeText(extra)
        XCTAssertGreaterThan(cell.frame.height, compactHeight + 160, "The row must grow instead of scrolling the text inside the row.")
        editor.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: extra.count))
        XCTAssertEqual(cell.frame.height, compactHeight, accuracy: 2)
    }

    private func editPrompt(_ app: XCUIApplication) -> String {
        app.buttons["settings-link-System Prompt"].tap()
        let editor = promptField(app)
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        editor.tap()
        editor.typeText("\nLocally edited fixture instructions")
        return editor.value as? String ?? ""
    }

    func testOpeningSettingsAndAboutWithPackagedIcon() {
        let app = launch()
        openSettings(app)
        app.buttons["settings-link-About"].tap()
        let about = app.navigationBars["About"]
        XCTAssertTrue(about.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Build"].exists)
        about.buttons.firstMatch.tap()
        closeSettings(app)
        openSettings(app)
    }

    func testRemoteHostsShowsSavedHostsAndGuardsRemoval() {
        let app = launch(["--multi-host-fixture"])
        func capture(_ name: String) {
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        capture("Exec-Homepage")
        openSettings(app)
        let hosts = app.buttons["settings-link-Remote Hosts"]
        XCTAssertTrue(hosts.isHittable)
        capture("Exec-Settings")
        hosts.tap()
        XCTAssertTrue(app.navigationBars["Remote Hosts"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Studio Mac"].isSelected)
        XCTAssertFalse(app.buttons["Travel Mac"].isSelected)
        XCTAssertTrue(app.navigationBars.buttons["Connect Host"].isHittable)
        XCTAssertFalse(app.buttons["Forget Host"].exists)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label ==[c] %@", "Paired Hosts")).firstMatch.exists)
        capture("Exec-Remote-Hosts")
        let actions = app.buttons["Actions for Travel Mac"]
        actions.tap()
        app.buttons["Rename"].tap()
        let rename = app.alerts["Rename Host"]
        XCTAssertEqual(rename.textFields.firstMatch.value as? String, "Travel Mac")
        rename.buttons["Cancel"].tap()
        actions.tap()
        app.buttons["Forget Host"].tap()
        let forget = app.alerts["Forget Travel Mac?"]
        XCTAssertTrue(forget.waitForExistence(timeout: 5))
        forget.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["Travel Mac"].exists)
        app.buttons["Travel Mac"].tap()
        wait(NSPredicate(format: "label == %@", "Add offline reading mode"), on: app.buttons["session-fixture-1"])
        openSettings(app)
        hosts.tap()
        XCTAssertTrue(app.buttons["Travel Mac"].isSelected)
        app.buttons["Actions for Studio Mac"].tap()
        app.buttons["Forget Host"].tap()
        app.alerts["Forget Studio Mac?"].buttons["Forget Host"].tap()
        wait(NSPredicate(format: "exists == false"), on: app.buttons["Studio Mac"])
        XCTAssertTrue(app.buttons["Travel Mac"].isSelected)
    }

    func testHostTypeOverrideAndAutomaticDiscovery() {
        let app = launch(["--multi-host-fixture", "--server-host-fixture"])
        openSettings(app)
        app.buttons["settings-link-Remote Hosts"].tap()
        let host = app.buttons["Studio Mac"]
        XCTAssertEqual(host.value as? String, "Server", "Use the connection report, not the host name.")
        for (choice, expected) in [("Mac", "Mac"), ("Automatic", "Server")] {
            app.buttons["Actions for Studio Mac"].tap()
            app.buttons["Host Type"].tap()
            app.buttons[choice].tap()
            XCTAssertEqual(host.value as? String, expected)
            XCTAssertTrue(host.isSelected)
        }
    }

    func testClientLabelSurvivesNavigation() {
        let app = launch()
        openSettings(app)
        let general = app.buttons["settings-link-General"]
        general.tap()
        let label = app.textFields["client-label"]
        XCTAssertEqual(label.placeholderValue, "iPhone")
        XCTAssertTrue(label.isEnabled)
        label.tap()
        label.typeText("Travel Phone")
        app.navigationBars["General"].buttons.firstMatch.tap()
        closeSettings(app)
        openSettings(app)
        general.tap()
        XCTAssertEqual(label.value as? String, "Travel Phone")
    }

    func testOfflineSettingsKeepUnchangedDoneAvailable() {
        let app = launch(["--settings-offline"])
        openSettings(app)
        app.buttons["settings-link-General"].tap()
        XCTAssertFalse(app.switches["Automatic session titles"].isEnabled)
        app.navigationBars["General"].buttons.firstMatch.tap()
        app.buttons["settings-link-System Prompt"].tap()
        XCTAssertFalse(promptField(app).isEnabled)
        app.navigationBars["System Prompt"].buttons.firstMatch.tap()
        XCTAssertTrue(app.buttons["settings-done"].isEnabled)
        closeSettings(app)
    }

    func testApplyClosesImmediatelyAndSavesPromptInBackground() {
        let app = launch(["--slow-settings-save"])
        openSettings(app)
        XCTAssertFalse(app.buttons["Save System Prompt"].exists)
        let done = app.buttons["settings-done"]
        XCTAssertEqual(done.label, "Close Settings")
        app.buttons["settings-link-General"].tap()
        toggleSwitch(app.switches["Automatic session titles"])
        wait(NSPredicate(format: "enabled == true"), on: app.switches["Automatic session titles"])
        XCTAssertFalse(app.buttons["Apply"].exists, "Shared auto-save controls must not require Apply.")
        app.navigationBars["General"].buttons.firstMatch.tap()
        let draft = editPrompt(app)
        XCTAssertEqual(done.label, "Apply")
        done.tap()
        wait(NSPredicate(format: "exists == false"), on: app.navigationBars["System Prompt"], timeout: 1.5)
        XCTAssertTrue(app.buttons["home-settings"].isEnabled, "A shared save must not lock navigation.")
        XCTAssertTrue(app.buttons["New Session"].isEnabled)
        app.buttons["home-settings"].tap()
        if !promptField(app).exists { app.buttons["settings-link-System Prompt"].tap() }
        wait(NSPredicate(format: "enabled == true"), on: promptField(app))
        XCTAssertEqual(promptField(app).value as? String, draft)
        app.navigationBars["System Prompt"].buttons.firstMatch.tap()
        closeSettings(app)
    }

    func testAcceptedPromptClosesEvenIfFollowUpRefreshFails() {
        let app = launch(["--settings-refresh-fails"])
        openSettings(app)
        _ = editPrompt(app)
        closeSettings(app)
        XCTAssertTrue(app.staticTexts["Fixture settings refresh failed."].waitForExistence(timeout: 5))
    }

    func testFailedBackgroundSaveReopensDraftAcrossRefreshWithoutRetryOrDuplicatePatch() {
        // Only the first PATCH fails; a duplicate or automatic retry would
        // succeed. The fake host also changes the library afterward.
        let app = launch(["--settings-save-fails", "--slow-settings-save"])
        openSettings(app)
        let draft = editPrompt(app)
        let done = app.buttons["settings-done"]
        XCTAssertEqual(done.label, "Apply")
        done.tap(withNumberOfTaps: 2, numberOfTouches: 1)
        wait(NSPredicate(format: "exists == false"), on: app.navigationBars["System Prompt"], timeout: 1.5)
        let error = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Fixture settings save failed.")).firstMatch
        XCTAssertTrue(error.waitForExistence(timeout: 10))
        XCTAssertTrue(app.navigationBars["System Prompt"].exists, "A failed background save must reopen Settings.")
        wait(NSPredicate(format: "label == 'Apply' AND enabled == true"), on: done)
        XCTAssertTrue(error.exists, "A background refresh must not clear the save error.")
        XCTAssertEqual(promptField(app).value as? String, draft,
                       "A refreshed library must not overwrite the unfocused, unsaved draft.")
        app.navigationBars["System Prompt"].swipeDown()
        XCTAssertTrue(app.navigationBars["System Prompt"].exists, "Interactive dismissal must not discard a dirty prompt.")
        XCTAssertEqual(promptField(app).value as? String, draft)
        let notices = app.descendants(matching: .any).matching(identifier: "session-notice")
        let notice = notices.firstMatch
        XCTAssertEqual(notices.count, 1, "The reopened sheet must own one action notice.")
        XCTAssertTrue(notice.isHittable)
        let close = notice.buttons["dismiss-session-notice"]
        XCTAssertEqual(close.label, "Dismiss error")
        close.tap()
        wait(NSPredicate(format: "exists == false"), on: notice)
        XCTAssertFalse(error.exists, "Dismissing must clear the visible save error, not reveal a fallback notice.")
        XCTAssertTrue(app.navigationBars["System Prompt"].exists, "Dismissing the error must not dismiss its sheet.")
        XCTAssertEqual(promptField(app).value as? String, draft)
        XCTAssertEqual(done.label, "Apply", "Dismissing the error must not retry or accept the failed save.")
        XCTAssertTrue(done.isEnabled)
    }

    func testFastSaveFailureReopensAfterDismissalWithVisibleErrorAndDraft() {
        let app = launch(["--settings-save-fails"])
        openSettings(app)
        let draft = editPrompt(app)
        app.buttons["settings-done"].tap()
        let error = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Fixture settings save failed.")).firstMatch
        XCTAssertTrue(error.waitForExistence(timeout: 10))
        XCTAssertTrue(app.navigationBars["System Prompt"].exists)
        XCTAssertEqual(app.buttons["settings-done"].label, "Apply")
        XCTAssertEqual(promptField(app).value as? String, draft)
    }
}
