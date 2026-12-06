import XCTest

/// All content is in-memory sample data. Full-resolution captures live in the test result,
/// rather than creating hundreds of checked-in screenshots.
@MainActor final class CompanionComponentGalleryUITests: ReliableUITestCase {
    func testGalleryCapturesEveryBundledThemeAndComponent() throws {
        let app = launchApp(["--companion-component-gallery"], allowance: 1800, attempts: 1)
        defer { app.terminate() }
        let variant = app.staticTexts["gallery-variant"]
        XCTAssertTrue(variant.waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["SAMPLE DATA ONLY"].exists)
        let count = try XCTUnwrap(Int((variant.value as? String ?? "").split(separator: "/").last.map(String.init) ?? ""))
        XCTAssertGreaterThan(count, 4, "The bundled desktop themes join Go's default theme")
        let next = app.buttons["gallery-next-variant"]
        func capture(_ name: String) {
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = "Gallery — " + name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        func waitForVariant(_ index: Int) {
            XCTAssertTrue(NSPredicate(format: "value == %@", "\(index + 1)/\(count)").evaluate(with: variant)
                          || XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "\(index + 1)/\(count)"), object: variant)], timeout: 10) == .completed)
        }
        for index in 0..<count {
            waitForVariant(index)
            XCTAssertTrue(app.buttons["companion-chat-header"].exists)
            capture(String(format: "%03d", index + 1) + " — " + variant.label)
            next.tap()
        }
        waitForVariant(0)
        app.descendants(matching: .any).matching(identifier: "gallery-high-contrast").firstMatch.tap()
        XCTAssertTrue(variant.label.contains("High contrast"))
        XCTAssertTrue(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Rendered contrast: high"), object: app.staticTexts["gallery-rendered-contrast"])], timeout: 5) == .completed)
        capture("High contrast light")
        next.tap(); next.tap()
        waitForVariant(2)
        capture("High contrast dark")
        app.descendants(matching: .any).matching(identifier: "gallery-high-contrast").firstMatch.tap()
        // Keep component captures at the default theme, once per appearance. The matrix above
        // covers every theme × light/dark × Large/AX3; these captures cover the full sample catalog.
        let samples = ["Chrome", "Idle composer", "Working composer", "Sleeping composer", "Slash menu", "Pending decision",
                       "Tool cells", "Decision cells", "Code and table", "Message cells", "Context sheet", "Wake sheet", "Details sheet",
                       "Settings sheet", "New agent sheet", "Update sheet", "Project sheet", "Links sheet", "Decision review sheet", "Code sheet"]
        for appearance in ["Dark", "Light"] {
            for (index, sample) in samples.enumerated() {
                XCTAssertTrue(app.navigationBars[sample].waitForExistence(timeout: 10))
                if sample == "Sleeping composer" {
                    XCTAssertTrue(app.buttons["companion-wake"].isEnabled, "The connected sleeping sample can wake")
                }
                if sample == "Slash menu" {
                    let composer = app.descendants(matching: .any).matching(identifier: "companion-composer").firstMatch
                    XCTAssertTrue(composer.waitForExistence(timeout: 5))
                    composer.tap()
                    XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "companion-slash-menu").firstMatch.waitForExistence(timeout: 5))
                }
                if index >= 10 {
                    app.buttons["gallery-present-sheet"].tap()
                    let close = app.buttons["gallery-dismiss-sheet"]
                    XCTAssertTrue(close.waitForExistence(timeout: 10))
                    capture(appearance + " — " + sample)
                    close.tap()
                } else {
                    capture(appearance + " — " + sample)
                    if sample == "Slash menu", app.buttons["companion-dismiss-keyboard"].exists {
                        app.buttons["companion-dismiss-keyboard"].tap()
                    }
                    if sample == "Decision cells" {
                        app.swipeUp()
                        capture(appearance + " — question cell")
                    }
                }
                app.buttons["gallery-next-component"].tap()
            }
            // Dark Large -> default Light Large, wrapping through the matrix without another launch.
            if appearance == "Dark" {
                app.buttons["gallery-reset"].tap()
                waitForVariant(0)
            }
        }
        app.buttons["gallery-settings"].tap()
        XCTAssertTrue(app.navigationBars["Gallery settings"].waitForExistence(timeout: 5))
        capture("Gallery configuration")
        app.buttons["Close"].tap()
    }
}
