import XCTest

final class CompanionPairingReviewUITests: XCTestCase {
    @MainActor private func sampleURL() throws -> URL {
        var components = URLComponents()
        components.scheme = "clubhousego"; components.host = "pair"
        let identity = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let pairs = stride(from: 0, to: identity.count, by: 2).map { offset in
            String(identity.dropFirst(offset).prefix(2))
        }.joined(separator: ":")
        components.queryItems = [.init(name: "v", value: "1"), .init(name: "host", value: "127.0.0.1"), .init(name: "port", value: "4321"),
            .init(name: "id", value: pairs), .init(name: "cert", value: identity + identity),
            .init(name: "pin", value: String(UInt32.random(in: 1...UInt32.max))), .init(name: "name", value: "Sample desktop"),
            .init(name: "origin", value: "camera")]
        return try XCTUnwrap(components.url)
    }
    @MainActor private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--pairing-review-ui-testing"]
        return app
    }
    @MainActor func testExternalReviewRequiresComparisonAndDoesNotRememberByDefault() throws {
        let app = launch(); app.launch()
        app.open(try sampleURL())
        XCTAssertTrue(app.staticTexts["Unverified invitation"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["Identity checked from the code you scanned."].exists)
        XCTAssertTrue(app.staticTexts["invitation-identity"].exists)
        XCTAssertTrue(app.staticTexts["invitation-certificate"].exists)
        let comparison = app.switches["invitation-comparison"]
        XCTAssertEqual(comparison.value as? String, "0")
        app.swipeUp()
        let pair = app.buttons["invitation-pair"]
        XCTAssertTrue(pair.waitForExistence(timeout: 5)); XCTAssertFalse(pair.isEnabled)
        XCTAssertEqual(app.switches["invitation-remember"].value as? String, "0")
        app.swipeDown(); comparison.tap(); app.swipeUp()
        XCTAssertTrue(pair.isEnabled)
        app.buttons["invitation-cancel"].tap()
        XCTAssertTrue(comparison.waitForNonExistence(timeout: 5))
    }
    @MainActor func testReplacingExternalReviewClearsComparisonAndRememberChoice() throws {
        let app = launch(); app.launch()
        app.open(try sampleURL())
        let comparison = app.switches["invitation-comparison"]
        XCTAssertTrue(comparison.waitForExistence(timeout: 10)); comparison.tap()
        app.open(try sampleURL())
        XCTAssertTrue(comparison.waitForExistence(timeout: 10))
        XCTAssertEqual(comparison.value as? String, "0")
        app.swipeUp()
        XCTAssertFalse(app.buttons["invitation-pair"].isEnabled)
        XCTAssertEqual(app.switches["invitation-remember"].value as? String, "0")
        app.buttons["invitation-cancel"].tap()
    }
    @MainActor func testCameraReviewKeepsTheCameraWorkflowWithAccurateCopy() throws {
        let app = launch()
        app.launchArguments.append("--pairing-review-camera")
        app.launchEnvironment["PAIRING_REVIEW_SAMPLE"] = try sampleURL().absoluteString
        app.launch()
        XCTAssertTrue(app.staticTexts["Scanned pairing code"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.switches["invitation-comparison"].exists)
        XCTAssertFalse(app.staticTexts["Identity checked from the code you scanned."].exists)
        app.swipeUp()
        XCTAssertTrue(app.buttons["invitation-pair"].isEnabled)
        XCTAssertEqual(app.switches["invitation-remember"].value as? String, "1")
        app.buttons["invitation-cancel"].tap()
    }
}
