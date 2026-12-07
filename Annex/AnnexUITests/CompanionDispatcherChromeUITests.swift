import XCTest

/// #642: real Dispatch-tab integration, using only the socket-free sample desktop.
/// The shared glass recipes and principal clearance shipped in #739/#778; keep
/// their geometry and native actions covered after #787/#791's composer changes.
@MainActor final class CompanionDispatcherChromeUITests: ReliableUITestCase {
    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func checkChrome(_ app: XCUIApplication, name: String) {
        let identity = app.buttons["companion-chat-header"]
        XCTAssertTrue(identity.isHittable)
        for host in ["preview-studio", "preview-laptop"] {
            let chip = app.buttons["dispatcher-desktop-" + host]
            XCTAssertTrue(chip.exists && chip.isHittable)
            XCTAssertLessThanOrEqual(identity.frame.maxY, chip.frame.minY,
                                     "The principal must clear each Dispatcher chip")
        }
        // The ring's identifier distinguishes a known reading from unknown usage;
        // its native button label stays the same in both states.
        let controls = [("context", app.buttons["Context and plan limits"])]
            + ["conversation-actions-menu", "companion-dispatcher-behavior-menu", "companion-attach", "companion-send"].map { ($0, element(app, $0)) }
        XCTAssertFalse(app.buttons["companion-level-menu"].exists, "Dispatcher composer omits regular agent chat controls")
        for (id, control) in controls {
            XCTAssertTrue(control.exists && control.isHittable, id)
            XCTAssertTrue(app.frame.contains(control.frame), id)
            XCTAssertGreaterThanOrEqual(control.frame.width.nextUp, 44, id)
            XCTAssertGreaterThanOrEqual(control.frame.height.nextUp, 44, id)
        }
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "PRIVATE Dispatcher chrome " + name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func check(_ flags: [String], name: String) {
        let app = launchApp(["--companion-preview", "--companion-preview-context-window", "--companion-preview-dispatcher-chrome",
                             "--companion-preview-dispatcher", "--companion-preview-dispatcher-settings", "--companion-preview-start-dispatch",
                             "--companion-preview-multiple-dispatchers", "--companion-preview-named-dispatchers"] + flags,
                            attempts: 1)
        defer { app.terminate() }
        let identity = app.buttons["companion-chat-header"]
        XCTAssertTrue(identity.waitForExistence(timeout: 10))
        // Named Dispatchers sort by name, so Echo is initially selected. Navi's
        // Studio desktop is the one advertising the sample controls and images.
        let studio = app.buttons["dispatcher-desktop-preview-studio"]
        XCTAssertTrue(studio.exists && studio.isHittable)
        studio.tap()
        XCTAssertTrue(waitFor(identity, NSPredicate(format: "label BEGINSWITH %@", "Navi,"), timeout: 5))
        checkChrome(app, name: name + " keyboard down")
        app.buttons["dispatcher-desktop-preview-laptop"].tap()
        XCTAssertTrue(waitFor(identity, NSPredicate(format: "label BEGINSWITH %@", "Echo,"), timeout: 5))
        app.buttons["dispatcher-desktop-preview-studio"].tap()
        XCTAssertTrue(waitFor(identity, NSPredicate(format: "label BEGINSWITH %@", "Navi,"), timeout: 5))

        let composer = element(app, "companion-composer")
        let draft = "Synthetic Dispatcher glass draft"
        composer.tap(); composer.typeText(draft)
        requireVisibleKeyboard(app, for: composer)
        XCTAssertEqual(composer.value as? String, draft)
        checkChrome(app, name: name + " keyboard up")
        let card = element(app, "companion-composer-card-bounds")
        XCTAssertLessThanOrEqual(card.frame.maxY, app.keyboards.firstMatch.frame.minY)
        app.buttons["conversation-actions-menu"].tap()
        XCTAssertTrue(app.buttons["Refresh conversation"].waitForExistence(timeout: 5))
    }

    func testLightDispatcherChromeAndNativeActions() {
        check(["--companion-preview-theme-latte", "--companion-preview-light"], name: "light")
    }
    func testDarkDispatcherChromeAndNativeActions() {
        check(["--companion-preview-theme-mocha", "--companion-preview-dark"], name: "dark")
    }
    func testLargestTextDispatcherChromeAndNativeActions() {
        check(["--companion-preview-theme-mocha", "--companion-preview-dark", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"],
              name: "SE largest text")
    }
}
