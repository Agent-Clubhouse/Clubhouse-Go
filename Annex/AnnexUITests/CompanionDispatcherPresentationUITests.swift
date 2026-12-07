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
        let launch = companionDispatcherLauncher(in: app)
        XCTAssertTrue(launch.waitForExistence(timeout: 10))
        XCTAssertTrue(launch.wait(for: \.isHittable, toEqual: true, timeout: 5))
        assertMinimumTarget(launch, "Dispatcher launch")
        waitAndTap(launch, until: app.buttons["companion-dispatcher-close"])
        XCTAssertTrue(app.buttons["companion-dispatcher-close"].wait(for: \.isHittable, toEqual: true, timeout: 5))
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
        let dispatcher = companionDispatcherLauncher(in: app)
        XCTAssertTrue(dispatcher.waitForExistence(timeout: 10))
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
        XCTAssertFalse(companionDispatcherLauncher(in: app).exists)
        bar.buttons["Search"].tap()
        XCTAssertTrue(bar.buttons["Search"].isSelected)
        capture(app, "Three ordinary tabs without a Dispatcher")
    }
    func testDispatcherHeaderKeepsReadableRoomBesideCloseAndSettings() {
        let app = launchApp(["--companion-preview", "--companion-preview-dispatcher", "--companion-preview-start-home"], attempts: 1)
        open(app)
        let header = app.buttons["companion-chat-header"]
        XCTAssertTrue(waitFor(header, NSPredicate { _, _ in header.frame.width >= 80 }, timeout: 5),
                      "The Dispatcher name must not collapse into the former 44-point principal")
        let close = app.buttons["companion-dispatcher-close"]
        XCTAssertTrue(close.isHittable)
        XCTAssertGreaterThanOrEqual(header.frame.minX, close.frame.maxX)
        XCTAssertTrue(app.buttons["conversation-actions-menu"].isHittable)
        capture(app, "Readable Dispatcher title beside the real leading controls")
    }

    func testBackSwipeAndHeaderSwipeDownCloseAndAShortDragCancels() {
        let app = launchApp(["--companion-preview", "--companion-preview-dispatcher", "--companion-preview-start-home"], attempts: 1)
        open(app)
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let edge = origin.withOffset(CGVector(dx: 8, dy: app.frame.height * 0.35))
        edge.press(forDuration: 0.05, thenDragTo: edge.withOffset(CGVector(dx: 26, dy: 0)), withVelocity: .slow, thenHoldForDuration: 0.3)
        XCTAssertTrue(app.buttons["companion-dispatcher-close"].isHittable, "A short drag cancels to the complete open state")
        XCTAssertTrue(element(app, "companion-composer").isHittable)
        XCTAssertFalse(app.tabBars.firstMatch.isHittable)
        capture(app, "Cancelled Dispatcher back drag")
        edge.press(forDuration: 0.05, thenDragTo: edge.withOffset(CGVector(dx: app.frame.width * 0.7, dy: 0)), withVelocity: .slow, thenHoldForDuration: 0)
        XCTAssertTrue(app.buttons["companion-dispatcher-close"].waitForNonExistence(timeout: 5))
        open(app)
        let header = app.buttons["companion-chat-header"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15))
        header.press(forDuration: 0.05, thenDragTo: header.withOffset(CGVector(dx: 0, dy: 260)), withVelocity: .slow, thenHoldForDuration: 0)
        XCTAssertTrue(app.buttons["companion-dispatcher-close"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.tabBars.buttons["Home"].isSelected)
        capture(app, "Dispatcher returned after both dismissal gestures")
    }

    func testZoomedDispatcherCanOpenAndDismissItsContextSheet() {
        let app = launchApp(["--companion-preview", "--companion-preview-dispatcher", "--companion-preview-start-home", "--companion-preview-context-window"], attempts: 1)
        open(app)
        waitAndTap(app.buttons["Context and plan limits"], until: app.navigationBars["Context and limits"])
        capture(app, "Context sheet inside the full-screen Dispatcher")
        waitAndTap(app.buttons["Close"], untilGone: app.navigationBars["Context and limits"])
        XCTAssertTrue(element(app, "companion-composer").isHittable)
        XCTAssertFalse(app.tabBars.firstMatch.exists && app.tabBars.firstMatch.isHittable)
        waitAndTap(app.buttons["companion-dispatcher-close"], untilGone: app.buttons["companion-dispatcher-close"])
        XCTAssertTrue(app.tabBars.buttons["Home"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.tabBars.buttons["Home"].isSelected)
    }

    func testLauncherBadgeKeepsUnreadRepliesUntilTheirDispatcherIsViewed() {
        let app = launchApp(["--companion-preview", "--companion-preview-dispatcher", "--companion-preview-multiple-dispatchers", "--companion-preview-named-dispatchers", "--companion-preview-dispatch-reports", "--companion-preview-start-home"], attempts: 1)
        open(app)
        for host in ["preview-studio", "preview-laptop"] {
            let chip = app.buttons["dispatcher-desktop-" + host]
            XCTAssertTrue(chip.isHittable); chip.tap()
            XCTAssertTrue(chip.wait(for: \.isSelected, toEqual: true, timeout: 5))
            let loaded = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Get the reconnect fix finished")).firstMatch
            XCTAssertTrue(loaded.waitForExistence(timeout: 5), "Both retained conversations are loaded before the synthetic arrival")
        }
        app.buttons["dispatcher-preview-other-reply"].tap()
        closeCompanionDispatcherIfPresented(in: app)
        let launch = companionDispatcherLauncher(in: app)
        XCTAssertTrue(waitFor(launch, NSPredicate(format: "label == %@", "Dispatcher, 1 new"), timeout: 5))
        capture(app, "Dispatcher launcher unread badge")
        open(app)
        app.buttons["dispatcher-desktop-preview-studio"].tap()
        XCTAssertTrue(app.staticTexts["A cached reply from the other Dispatcher."].waitForExistence(timeout: 5))
        closeCompanionDispatcherIfPresented(in: app)
        XCTAssertTrue(waitFor(launch, NSPredicate(format: "label == %@", "Dispatcher"), timeout: 5), "Viewing that Dispatcher clears its unread badge")
    }

    func testSidebarOrCompactLauncherPresentsAboveTheWholeSceneAndReturnsHome() {
        let app = launchApp(["--companion-preview", "--companion-preview-dispatcher", "--companion-preview-start-home"], attempts: 1)
        let launcher = companionDispatcherLauncher(in: app)
        XCTAssertTrue(app.navigationBars["Clubhouse"].waitForExistence(timeout: 10))
        let sidebar = app.buttons["ToggleSideBar"]
        if !launcher.isHittable, sidebar.exists && sidebar.isHittable { sidebar.tap() }
        XCTAssertTrue(launcher.wait(for: \.isHittable, toEqual: true, timeout: 5))
        if app.tabBars.firstMatch.exists {
            assertMinimumTarget(launcher, "Sidebar or compact Dispatcher launch")
        } else {
            // iPadOS 26 floating top tab bar renders native role: .search items at 36pt system height.
            XCTAssertGreaterThanOrEqual(launcher.frame.width, 44, "iPad Dispatcher launch width: \(launcher.frame)")
            XCTAssertGreaterThanOrEqual(launcher.frame.height, 36, "iPad Dispatcher launch height: \(launcher.frame)")
        }
        waitAndTap(launcher, until: app.buttons["companion-dispatcher-close"])
        XCTAssertTrue(element(app, "companion-composer").isHittable)
        XCTAssertFalse(app.tabBars.firstMatch.isHittable)
        capture(app, "Dispatcher owns the complete iPad or compact scene")
        waitAndTap(app.buttons["companion-dispatcher-close"], untilGone: app.buttons["companion-dispatcher-close"])
        let returnedLauncher = companionDispatcherLauncher(in: app)
        XCTAssertTrue(returnedLauncher.waitForExistence(timeout: 5))
        XCTAssertTrue(app.navigationBars["Clubhouse"].isHittable)
        XCTAssertTrue(returnedLauncher.isHittable)
    }

    func testReduceMotionPresentationAndColdLaunchRestoreTheDispatcherDraft() {
        let flags = ["--companion-preview", "--companion-preview-dispatcher", "--companion-preview-reduce-motion", "--companion-preview-persist-drafts"]
        let app = launchApp(flags + ["--companion-preview-start-home"], attempts: 1)
        open(app)
        let composer = element(app, "companion-composer")
        composer.tap()
        requireVisibleKeyboard(app, for: composer)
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
