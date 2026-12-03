import XCTest

/// The pre-archive product with only identical synthetic samples and this screenshot test overlaid.
@MainActor final class CompanionArchiveMediaBeforeUITests: ReliableUITestCase {
    func testMatchingArchiveAndMediaBaseline() {
        let app = launchApp(["--companion-preview", "--companion-preview-content-acceptance", "--companion-preview-archive-media"], attempts: 1)
        let river = app.descendants(matching: .any).matching(identifier: "agent-preview-studio-river").firstMatch
        XCTAssertTrue(river.waitForExistence(timeout: 15)); XCTAssertTrue(scrollTo(river, in: app))
        waitAndTap(river, until: app.descendants(matching: .any).matching(identifier: "companion-composer").firstMatch)
        for name in ["sample.zip", "paths.zip", "limited.zip", "sample.wav", "sample.mp4"] {
            let chip = app.buttons.matching(identifier: "companion-content-link").matching(NSPredicate(format: "label == %@", name)).firstMatch
            XCTAssertTrue(chip.waitForExistence(timeout: 10)); XCTAssertTrue(scrollTo(chip, in: app))
            waitAndTap(chip, until: app.navigationBars[name])
            let ready = app.staticTexts[name.hasSuffix("zip") ? "This format cannot be previewed on this iPhone. Open it on your desktop." : "Playback starts only when you press Play."]
            XCTAssertTrue(ready.waitForExistence(timeout: 15), name)
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = "Before: sample desktop \(name)"; attachment.lifetime = .keepAlways; add(attachment)
            app.buttons["companion-preview-done"].tap()
        }
    }
}
