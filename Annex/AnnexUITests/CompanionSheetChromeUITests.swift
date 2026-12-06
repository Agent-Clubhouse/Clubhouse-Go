import XCTest

@MainActor final class CompanionSheetChromeUITests: ReliableUITestCase {
    private func launchSheets(_ flags: [String] = []) -> XCUIApplication {
        let app = launchApp(["--companion-preview", "--companion-preview-sheet-chrome", "--companion-preview-dispatcher"] + flags,
                            allowance: 900, attempts: 1)
        let ready = app.buttons["sheet-fixture-agentDetails"]
        XCTAssertTrue(ready.waitForExistence(timeout: 15))
        XCTAssertTrue(waitFor(ready, NSPredicate(format: "enabled == true"), timeout: 10))
        return app
    }

    @discardableResult private func checkDismiss(_ app: XCUIApplication, named name: String,
                                                 within container: XCUIElement? = nil,
                                                 file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let button = (container ?? app).buttons.matching(NSPredicate(format: "label == %@", name)).firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 10), "A sheet has a named \(name) button", file: file, line: line)
        XCTAssertTrue(waitFor(button, NSPredicate { _, _ in
            button.isHittable && button.frame.width >= 44 && button.frame.height >= 44
        }, timeout: 5), "The presented dismiss control settles at its minimum hit size: \(button.frame)", file: file, line: line)
        XCTAssertEqual(button.label, name, file: file, line: line)
        XCTAssertTrue(button.isHittable, file: file, line: line)
        XCTAssertGreaterThanOrEqual(button.frame.width, 44, file: file, line: line)
        XCTAssertGreaterThanOrEqual(button.frame.height, 44, file: file, line: line)
        return button
    }

    private func open(_ sample: String, in app: XCUIApplication) -> XCUIElement {
        let button = app.buttons["sheet-fixture-" + sample]
        XCTAssertTrue(scrollTo(button, in: app, maxSwipes: 8), "Sample entry \(sample) is reachable")
        // A native List button can be hittable while its center is below the
        // window. Touch only after the full launcher row clears both edges.
        XCTAssertTrue(scrollToWholeRow(button, in: app), "Sample entry \(sample) is wholly visible before tapping: row=\(button.frame), navigation=\(app.navigationBars.firstMatch.frame), bottom=\(rowContentBottom(in: app))")
        XCTAssertTrue(waitFor(button, NSPredicate(format: "enabled == true"), timeout: 10))
        button.tap()
        return button
    }

    func testPreviewSheetDismissRolesAndHitFrames() {
        let app = launchSheets(["--companion-preview-managed-create"])
        for sample in ["agentDetails", "projectInfo", "messageDispatcher", "newAgent", "arrangeProjects", "machineChooser",
                       "context", "archive", "dispatcherRecovery", "connectionDetails", "file", "code", "links", "fullEvent",
                       "permission", "diagnostics", "share"] {
            XCTContext.runActivity(named: "Actual sample destination: " + sample) { _ in
                let entry = open(sample, in: app)
                let name = ["newAgent", "arrangeProjects"].contains(sample) ? "Cancel" : "Close"
                let dismiss: XCUIElement
                if sample == "share" {
                    // UIActivityViewController owns this control, including its compact
                    // system frame. App-owned Close/Cancel targets use checkDismiss below.
                    dismiss = app.buttons.matching(NSPredicate(format: "label == %@", name)).firstMatch
                    XCTAssertTrue(dismiss.waitForExistence(timeout: 10))
                    XCTAssertEqual(dismiss.label, "Close")
                    XCTAssertTrue(waitFor(dismiss, NSPredicate { _, _ in dismiss.isHittable }, timeout: 5))
                } else {
                    dismiss = checkDismiss(app, named: name)
                }
                if sample == "newAgent" || sample == "arrangeProjects" {
                    let confirm = app.buttons[sample == "newAgent" ? "new-agent-create" : "sheet-confirm"]
                    XCTAssertTrue(confirm.exists)
                    XCTAssertEqual(confirm.label, sample == "newAgent" ? "Create" : "Done")
                    if sample == "newAgent" { XCTAssertFalse(confirm.isEnabled, "Managed creation needs an explicit template or custom choice") }
                    // The labelled native confirmation is distinct from the 44-point
                    // Close/Cancel hit-frame requirement checked above.
                }
                if sample == "diagnostics" {
                    let capture = app.descendants(matching: .any).matching(identifier: "diagnostics.capture").firstMatch
                    XCTAssertTrue(capture.waitForExistence(timeout: 5))
                    capture.tap()
                    app.buttons["This session"].tap()
                    app.buttons["Refresh"].tap()
                    let export = app.buttons["Review diagnostic export"]
                    XCTAssertTrue(scrollTo(export, in: app, maxSwipes: 5))
                    XCTAssertTrue(export.isEnabled)
                    export.tap()
                    let review = app.navigationBars["Review export"]
                    XCTAssertTrue(review.waitForExistence(timeout: 10))
                    checkDismiss(app, named: "Close", within: review).tap()
                    XCTAssertTrue(review.waitForNonExistence(timeout: 5))
                }
                dismiss.tap()
                XCTAssertTrue(waitFor(entry, NSPredicate { _, _ in entry.isHittable }, timeout: 10), "\(sample) dismisses to its launcher")
            }
        }
    }

    func testShortSheetsStartAtMediumAndCanExpandToLarge() {
        let app = launchSheets()
        // Start away from the first row so this also proves bounded travel back
        // through the full sample list before the unchanged visibility check.
        let lastEntry = app.buttons["sheet-fixture-share"]
        XCTAssertTrue(scrollTo(lastEntry, in: app, maxSwipes: 8))
        XCTAssertTrue(scrollToWholeRow(lastEntry, in: app))
        XCTAssertTrue(scrollTo(app.buttons["sheet-fixture-agentDetails"], in: app, up: false, maxSwipes: 8))
        for sample in ["agentDetails", "projectInfo", "messageDispatcher"] {
            let entry = open(sample, in: app)
            let close = checkDismiss(app, named: "Close")
            XCTAssertGreaterThan(close.frame.minY, app.frame.height * 0.35, "\(sample) opens at medium height")
            XCTAssertLessThan(close.frame.minY, app.frame.height * 0.7)
            let start = app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: app.frame.midX, dy: close.frame.minY - 12))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12))
            start.press(forDuration: 0.1, thenDragTo: end)
            XCTAssertTrue(waitFor(close, NSPredicate { _, _ in close.frame.minY < app.frame.height * 0.2 }, timeout: 5),
                          "\(sample) can expand to large")
            close.tap()
            XCTAssertTrue(waitFor(entry, NSPredicate { _, _ in entry.isHittable }, timeout: 5))
        }
    }

    func testPartialSheetInLightAndDarkThemes() {
        for (appearance, theme) in [("light", "latte"), ("dark", "mocha")] {
            let app = launchSheets(["--companion-preview-" + appearance, "--companion-preview-theme-" + theme])
            _ = open("projectInfo", in: app)
            let close = checkDismiss(app, named: "Close")
            XCTAssertGreaterThan(close.frame.minY, app.frame.height * 0.35)
            if ProcessInfo.processInfo.environment["CLUBHOUSE_CAPTURE_SHEET_CHROME"] == "1" {
                // Opt-in local review artifacts; do not publish these or commit them to the repository.
                let screenshot = XCTAttachment(screenshot: app.screenshot())
                screenshot.name = "Private medium Project info — \(appearance) \(theme)"
                screenshot.lifetime = .keepAlways
                add(screenshot)
            }
            close.tap()
        }
    }

    private func capturePrivately(_ app: XCUIApplication, name: String) {
        guard ProcessInfo.processInfo.environment["CLUBHOUSE_CAPTURE_SHEET_CHROME"] == "1" else { return }
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }

    func testLargeLightSettingsAndPairingKeepGroupedGrounds() {
        var app = launchApp(["--companion-preview", "--companion-preview-start-home", "--companion-preview-light"],
                            allowance: 300, attempts: 1)
        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 15))
        app.buttons["Settings"].tap()
        let close = checkDismiss(app, named: "Close", within: app.navigationBars["Settings"])
        XCTAssertLessThan(close.frame.minY, app.frame.height * 0.2, "Settings opens at large")
        capturePrivately(app, name: "Private large Settings — light")
        close.tap()

        // Existing manual-test entry: in-memory runtime, invented fields, no discovery,
        // no auto-verification and no endpoint contact unless Inspect or Pair is pressed.
        let invitation = #"{"host":"127.0.0.1","port":1,"hostID":"sample-desktop","certificatePin":"sample-pin","pin":"000000","name":"Sample desktop"}"#
        app = launchApp([], environment: ["CLUBHOUSE_COMPANION_MANUAL_TEST": "1",
                                        "CLUBHOUSE_COMPANION_TEST_INVITATION": invitation],
                        allowance: 300, attempts: 1)
        let navigation = app.navigationBars["Pair a computer"]
        XCTAssertTrue(navigation.waitForExistence(timeout: 15))
        let cancel = checkDismiss(app, named: "Cancel", within: navigation)
        XCTAssertLessThan(cancel.frame.minY, app.frame.height * 0.2, "Pairing opens at large")
        let pair = navigation.buttons["Pair"]
        XCTAssertTrue(pair.exists)
        XCTAssertFalse(pair.isEnabled, "Sample fields do not grant verified trust")
        XCTAssertTrue(cancel.isEnabled)
        capturePrivately(app, name: "Private large Pairing — light")
        cancel.tap()
        XCTAssertTrue(navigation.waitForNonExistence(timeout: 5))
    }

    func testExistingPreviewAndAuxiliaryFixtureSheetsUseClose() {
        var app = launchApp(["--companion-preview", "--companion-preview-start-home"], allowance: 600, attempts: 1)
        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 15))
        app.buttons["Settings"].tap()
        checkDismiss(app, named: "Close", within: app.navigationBars["Settings"]).tap()

        app = launchApp(["--framebriar-shake-ui-testing"], allowance: 600, attempts: 1)
        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 15))
        app.buttons["Settings"].tap()
        checkDismiss(app, named: "Close", within: app.navigationBars["Fixture settings"]).tap()
        XCTAssertTrue(app.buttons["Present other screen"].waitForExistence(timeout: 5))
        app.buttons["Present other screen"].tap()
        checkDismiss(app, named: "Close").tap()

        app = launchApp(["--companion-component-gallery"], allowance: 600, attempts: 1)
        XCTAssertTrue(app.buttons["gallery-settings"].waitForExistence(timeout: 15))
        app.buttons["gallery-settings"].tap()
        checkDismiss(app, named: "Close", within: app.navigationBars["Gallery settings"]).tap()

        app = launchApp(["--companion-preview", "--companion-preview-recovery-fixture"], allowance: 600, attempts: 1)
        XCTAssertTrue(app.buttons["Recovery fixture"].waitForExistence(timeout: 15))
        app.buttons["Recovery fixture"].tap()
        checkDismiss(app, named: "Close", within: app.navigationBars["Recovery fixture"]).tap()
    }
}
