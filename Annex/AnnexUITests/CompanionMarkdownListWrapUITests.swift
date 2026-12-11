import XCTest

/// The real Dispatcher chat, where long list items were cut to one line ending in "…" (#1086). The accessibility
/// label keeps the whole text when it is cut, so the proof is the drawn height beside a one-line item.
@MainActor final class CompanionMarkdownListWrapUITests: ReliableUITestCase {
    func testLongBulletedAndNumberedItemsWrap() {
        let app = launchApp(["--companion-preview", "--companion-preview-dispatcher", "--companion-preview-start-dispatch",
                             "--companion-preview-long-list-items"])
        func text(_ prefix: String) -> XCUIElement {
            app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
        }
        let short = text("Done.")
        XCTAssertTrue(short.waitForExistence(timeout: 15))
        let oneLine = short.frame.height
        for prefix in ["Clearer messages", "Install it on", "Do a short test"] {
            let item = text(prefix)
            XCTAssertTrue(item.exists, "Missing item: \(prefix)")
            XCTAssertGreaterThan(item.frame.height, oneLine * 1.5, "\(prefix)… is cut to one line")
        }
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Long list items"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
}
