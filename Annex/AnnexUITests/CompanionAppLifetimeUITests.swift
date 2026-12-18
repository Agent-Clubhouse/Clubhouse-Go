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
        let scanner = app.buttons["qr-scanner-pair-manually"]
        let cameraCancel = app.buttons["qr-scanner-cancel"]
        let sheet = app.navigationBars["Pair a computer"]
        // The scanner comes first, full screen as always. "Pair manually" and the scanner's Cancel both lead to the form.
        for useManual in [true, false] {
            XCTAssertTrue(scrollTo(home, in: app, maxSwipes: 3))
            home.tap()
            XCTAssertTrue(scanner.waitForExistence(timeout: 10))
            assertScannerVisible(in: app)
            // The form is up once the full-screen scanner is gone.
            if useManual {
                waitAndTap(scanner, untilGone: scanner, timeout: 10)
            } else {
                waitAndTap(cameraCancel, untilGone: scanner, timeout: 10)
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
        let scanner = app.buttons["qr-scanner-pair-manually"]
        waitAndTap(pair, until: scanner, timeout: 10)
        assertScannerVisible(in: app)
    }

    private func assertScannerVisible(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(app.buttons["qr-scanner-pair-manually"].exists, file: file, line: line)
        XCTAssertTrue(app.buttons["qr-scanner-cancel"].exists, file: file, line: line)
        let instructions = app.staticTexts["Point at the code on your computer"]
        let unavailable = app.staticTexts["Camera unavailable"]
        #if targetEnvironment(simulator)
        XCTAssertTrue(unavailable.exists, "Simulator must show the camera-unavailable fallback", file: file, line: line)
        XCTAssertTrue(
            app.staticTexts["This device can't scan codes. Pair manually instead."].exists,
            "Simulator fallback must explain manual pairing",
            file: file,
            line: line
        )
        XCTAssertFalse(
            instructions.exists,
            "Camera instructions must stay hidden when scanning is unavailable (#1200)",
            file: file,
            line: line
        )
        #else
        XCTAssertTrue(
            instructions.exists || unavailable.exists,
            "Scanner must show camera instructions or the camera-unavailable fallback",
            file: file,
            line: line
        )
        #endif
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
