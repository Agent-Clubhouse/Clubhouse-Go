import XCTest

/// #805 B: real native slot, full-screen presentation and source navigation on the socket-free desktop.
@MainActor final class CompanionDispatcherPresentationUITests: ReliableUITestCase {
    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }
    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
    private func open(_ app: XCUIApplication) {
        let launch = app.buttons["companion-dispatcher-launch"]
        XCTAssertTrue(launch.waitForExistence(timeout: 10) && launch.isHittable)
        assertMinimumTarget(launch, "Dispatcher launch")
        waitAndTap(launch, until: app.buttons["companion-dispatcher-close"])
        XCTAssertFalse(app.tabBars.firstMatch.isHittable, "The full-screen Dispatcher owns the bottom edge")
        XCTAssertTrue(element(app, "companion-composer").isHittable)
        assertMinimumTarget(app.buttons["companion-dispatcher-close"], "Close Dispatcher")
    }
    func testOrdinaryTabsStayOrderedAndTheSeparateDispatcherSlotOpensFromEveryRoot() {
        let app = launchApp(["--companion-preview", "--companion-preview-dispatcher", "--companion-preview-start-home"], attempts: 1)
        let bar = app.tabBars.firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout: 10))
        let buttons = bar.buttons.allElementsBoundByIndex
        XCTAssertEqual(Array(buttons.prefix(3).map(\.label)), ["Home", "Needs you", "Search"])
        let dispatcher = app.buttons["companion-dispatcher-launch"]
        XCTAssertGreaterThan(dispatcher.frame.minX, bar.buttons["Search"].frame.maxX, "Dispatcher occupies the separate trailing slot")
        for tab in ["Home", "Needs you", "Search"] {
            bar.buttons[tab].tap()
            open(app)
            capture(app, "Full-screen Dispatcher from " + tab)
            waitAndTap(app.buttons["companion-dispatcher-close"], until: bar.buttons[tab])
            XCTAssertTrue(bar.buttons[tab].isSelected, "Close returns to the source tab")
        }
    }
    func testDispatcherSlotIsAbsentWithoutADesktopAndSearchRemainsAnOrdinaryTab() {
        let app = launchApp(["--companion-preview", "--companion-preview-start-home"], attempts: 1)
        let bar = app.tabBars.firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout: 10))
        XCTAssertEqual(bar.buttons.allElementsBoundByIndex.map(\.label), ["Home", "Needs you", "Search"])
        XCTAssertFalse(app.buttons["companion-dispatcher-launch"].exists)
        bar.buttons["Search"].tap()
        XCTAssertTrue(bar.buttons["Search"].isSelected)
        capture(app, "Three ordinary tabs without a Dispatcher")
    }
    func testZoomedDispatcherCanOpenAndDismissItsContextSheet() {
        let app = launchApp(["--companion-preview", "--companion-preview-dispatcher", "--companion-preview-start-home", "--companion-preview-context-window"], attempts: 1)
        open(app)
        waitAndTap(app.buttons["Context and plan limits"], until: app.navigationBars["Context and limits"])
        capture(app, "Context sheet inside the full-screen Dispatcher")
        waitAndTap(app.buttons["Close"], until: app.buttons["companion-dispatcher-close"])
        XCTAssertTrue(element(app, "companion-composer").isHittable)
        XCTAssertFalse(app.tabBars.firstMatch.isHittable)
        waitAndTap(app.buttons["companion-dispatcher-close"], until: app.buttons["companion-dispatcher-launch"])
        XCTAssertTrue(app.tabBars.buttons["Home"].isSelected)
    }

    func testReduceMotionPresentationAndColdLaunchRestoreTheDispatcherDraft() {
        let flags = ["--companion-preview", "--companion-preview-dispatcher", "--companion-preview-reduce-motion"]
        let app = launchApp(flags + ["--companion-preview-start-home"], attempts: 1)
        open(app)
        let composer = element(app, "companion-composer")
        focus(composer, in: app)
        let draft = "Keep the Dispatcher draft 805"
        composer.typeText(draft)
        XCTAssertTrue(waitFor(composer, NSPredicate(format: "value == %@", draft), timeout: 5))
        capture(app, "Reduce Motion Dispatcher before relaunch")
        app.terminate()
        let restored = launchApp(flags + ["--companion-preview-keep-preferences"], attempts: 1)
        XCTAssertTrue(restored.buttons["companion-dispatcher-close"].waitForExistence(timeout: 10))
        XCTAssertFalse(restored.tabBars.firstMatch.isHittable)
        XCTAssertTrue(waitFor(element(restored, "companion-composer"), NSPredicate(format: "value == %@", draft), timeout: 5))
        capture(restored, "Dispatcher and draft restored after cold launch")
    }
}
