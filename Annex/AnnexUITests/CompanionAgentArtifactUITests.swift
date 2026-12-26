import XCTest

@MainActor final class CompanionAgentArtifactUITests: ReliableUITestCase {
    private func capture(_ name: String) {
        let image = XCUIScreen.main.screenshot()
        let shot = XCTAttachment(data: image.pngRepresentation, uniformTypeIdentifier: "public.png")
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func open(_ id: String) -> XCUIApplication {
        continueAfterFailure = false
        let app = launchApp(["--companion-preview-agent-artifacts", "--companion-preview-light"], attempts: 1)
        let row = app.buttons["artifact-row-\(id)"]
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        if id == "tides" { capture("01-artifacts") }
        row.tap()
        XCTAssertTrue(app.buttons["artifact-versions"].waitForExistence(timeout: 10))
        return app
    }

    func testMultiFileWorksheetPublicationVersionsFullscreenAndRotation() async throws {
        let app = open("tides")
        let save = app.buttons["Save time"]
        XCTAssertTrue(save.waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["Worksheet connected · Ready to save"].waitForExistence(timeout: 10))
        app.buttons["Later"].tap()
        save.tap()
        XCTAssertTrue(app.staticTexts["Worksheet · 1 PM saved · Rev 1"].waitForExistence(timeout: 10))
        capture("02-tide-almanac")
        let latest = app.buttons["artifact-open-latest"]
        XCTAssertTrue(latest.waitForExistence(timeout: 20))
        capture("03-live-update")
        latest.tap()
        XCTAssertTrue(app.staticTexts["Pacific City"].waitForExistence(timeout: 15))
        app.buttons["artifact-versions"].tap()
        XCTAssertTrue(app.buttons["v1"].waitForExistence(timeout: 5))
        capture("04-versions")
        app.buttons["v1"].tap()
        XCTAssertTrue(app.staticTexts["Cannon Beach"].waitForExistence(timeout: 15))
        app.buttons["artifact-versions"].tap()
        app.buttons["v2"].tap()
        XCTAssertTrue(app.staticTexts["Cape Kiwanda"].waitForExistence(timeout: 15))
        app.buttons["artifact-actions"].tap()
        let full = app.buttons["artifact-fullscreen"]
        XCTAssertTrue(full.waitForExistence(timeout: 5))
        capture("05-export-actions")
        full.tap()
        let exit = app.buttons["artifact-exit-fullscreen"]
        XCTAssertTrue(exit.waitForExistence(timeout: 5))
        capture("06-fullscreen")
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        XCTAssertTrue(save.waitForExistence(timeout: 8))
        // Existence alone can be true while iOS is still rotating a cached portrait snapshot.
        let deadline = Date().addingTimeInterval(12)
        while Date() < deadline {
            if app.frame.width > app.frame.height, save.frame.midX > app.frame.midX, save.isHittable { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertGreaterThan(save.frame.midX, app.frame.midX)
        try await Task.sleep(for: .milliseconds(750))
        capture("07-landscape")
        exit.tap()
        XCTAssertTrue(app.buttons["artifact-actions"].waitForExistence(timeout: 10))
    }

    func testSingleFileAndTitleSwitcher() {
        let app = open("orbit")
        XCTAssertTrue(app.staticTexts["Worksheet connected · Ready to save"].waitForExistence(timeout: 20))
        app.buttons["Save tilt"].tap()
        XCTAssertTrue(app.staticTexts["Worksheet · 24° saved · Rev 1"].waitForExistence(timeout: 10))
        capture("08-orbit-studio")
        app.buttons["artifact-title"].tap()
        let tides = app.buttons["Tide Almanac"]
        XCTAssertTrue(tides.waitForExistence(timeout: 5))
        tides.tap()
        XCTAssertTrue(app.buttons["Save time"].waitForExistence(timeout: 15))
    }
}
