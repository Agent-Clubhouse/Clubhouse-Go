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
        let sheet = app.navigationBars["Pair a computer"]
        // The camera comes first, full screen as always. "Pair manually" and the camera's Cancel both lead to the form.
        for useManual in [true, false] {
            XCTAssertTrue(scrollTo(home, in: app, maxSwipes: 3))
            home.tap()
            XCTAssertTrue(scanner.waitForExistence(timeout: 10))
            // The form is up once the camera is gone.
            if useManual { waitAndTap(app.buttons["Pair manually"], untilGone: scanner, timeout: 10) }
            else {
                // The form's own Cancel sits under the full-screen camera, so tap the one that can be hit: the camera's.
                let cameraCancel = app.buttons.matching(identifier: "Cancel").allElementsBoundByIndex.first { $0.isHittable }
                XCTAssertNotNil(cameraCancel)
                cameraCancel?.tap()
                XCTAssertTrue(scanner.waitForNonExistence(timeout: 10))
            }
            XCTAssertTrue(sheet.waitForExistence(timeout: 10))
            sheet.buttons["Cancel"].tap()
            XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        }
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
