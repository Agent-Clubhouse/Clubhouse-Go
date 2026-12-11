import XCTest

@MainActor final class CompanionAppLifetimeUITests: ReliableUITestCase {
    func testPreviewSettingsShowsBuildVersion() {
        let app = launchApp(["--companion-preview", "--companion-preview-start-home"])
        waitAndTap(app.buttons["Settings"], until: app.navigationBars["Settings"])
        let version = app.staticTexts["settings-build-version"]
        XCTAssertTrue(scrollTo(version, in: app))
        XCTAssertTrue(version.label.contains("Version 2.0.0 ("), version.label)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Settings build version"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        longPressUntilMenu(version, shows: app.buttons.containing(NSPredicate(format: "label BEGINSWITH 'Copy '")).firstMatch)
    }

    func testLaunchCanOpenCancelAndReopenPairingWithoutConnecting() {
        let app = launchApp(["--companion-root-ui-testing"])
        let home = app.buttons["Pair a computer"]
        XCTAssertTrue(home.waitForExistence(timeout: 10))
        let scanner = app.staticTexts["Point at the code on your computer"]
        // The camera comes first. "Pair manually" is the way to the form, which still cancels.
        XCTAssertTrue(scrollTo(home, in: app, maxSwipes: 3))
        home.tap()
        XCTAssertTrue(scanner.waitForExistence(timeout: 10))
        let sheet = app.navigationBars["Pair a computer"]
        XCTAssertFalse(sheet.exists)
        waitAndTap(app.buttons["Pair manually"], until: sheet, timeout: 10)
        sheet.buttons["Cancel"].tap()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        // Reopening starts on the camera again, and closing it closes pairing.
        XCTAssertTrue(scrollTo(home, in: app, maxSwipes: 3))
        home.tap()
        XCTAssertTrue(scanner.waitForExistence(timeout: 10))
        app.buttons["Cancel"].tap()
        XCTAssertTrue(scanner.waitForNonExistence(timeout: 5))
    }

    func testWelcomePairOpensTheCamera() {
        let app = launchApp(["-companion.welcomeDone", "NO"])
        // An unsigned build has no Keychain and says so before anything else.
        let restoreAlert = app.alerts["Could not restore computers"]
        if restoreAlert.waitForExistence(timeout: 5) { restoreAlert.buttons["OK"].tap() }
        let pair = app.buttons["Pair your computer"]
        XCTAssertTrue(pair.waitForExistence(timeout: 15))
        XCTAssertTrue(scrollTo(pair, in: app, maxSwipes: 3))
        let scanner = app.staticTexts["Point at the code on your computer"]
        waitAndTap(pair, until: scanner, timeout: 10)
        XCTAssertTrue(app.buttons["Pair manually"].exists)
        XCTAssertFalse(app.navigationBars["Pair a computer"].exists)
    }

    func testRootSettingsActionCanOpenCloseAndReopen() {
        let app = launchApp(["--companion-root-ui-testing"])
        for _ in 0..<2 {
            let settings = app.navigationBars["Settings"]
            waitAndTap(app.buttons["Settings"], until: settings, timeout: 10)
            settings.buttons["settings-close"].tap()
            XCTAssertTrue(settings.waitForNonExistence(timeout: 5))
        }
    }
}
