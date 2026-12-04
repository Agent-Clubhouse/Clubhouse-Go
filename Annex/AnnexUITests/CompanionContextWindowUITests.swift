import XCTest

/// Preview-only presentation coverage. No provider CLI, plan, catalog or live desktop is exercised.
@MainActor final class CompanionContextWindowUITests: ReliableUITestCase {
    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func screenshot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }

    /// Scroll the frontmost native Form by measured, short distances. Whole-app
    /// swipes can change a sheet's detent or skip this short section on SE.
    private func revealInSettings(_ target: XCUIElement, in app: XCUIApplication,
                                  up: Bool = true, bottomInset: CGFloat = 24) -> Bool {
        for _ in 0..<10 {
            let forms = app.collectionViews
            guard forms.count > 0 else { return false }
            let form = forms.element(boundBy: forms.count - 1)
            let navigation = app.navigationBars.element(boundBy: app.navigationBars.count - 1)
            let top = max(form.frame.minY, navigation.frame.maxY) + 12
            let bottom = min(form.frame.maxY - 24, app.frame.maxY - bottomInset)
            guard bottom > top else { return false }
            let distance: CGFloat
            if target.exists {
                let frame = target.frame
                if frame.minY >= top && frame.maxY < bottom && target.isHittable { return true }
                distance = frame.minY < top ? min(120, top - frame.minY + 16)
                    : -min(120, max(24, frame.maxY - bottom + 16))
            } else { distance = up ? -120 : 120 }
            let start = app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: form.frame.midX, dy: (top + bottom) / 2))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: distance)))
        }
        return target.exists && target.isHittable
    }

    private func openSettings(_ app: XCUIApplication, rowID: String, sleeping: Bool = false) {
        let home = app.buttons.matching(NSPredicate(format: "label == %@", "Home")).firstMatch
        if home.exists && !home.isSelected { home.tap() }
        let row = element(app, rowID)
        if sleeping {
            expandFold(element(app, "fold-quiet-preview-studio-clubhouse"), revealing: row, in: app)
        }
        XCTAssertTrue(scrollUntilExists(row, in: app) && scrollTo(row, in: app))
        let settings = app.buttons["Agent settings"]
        if rowID.hasPrefix("dispatcher-row-") {
            // On SE height the native row can be hittable while its lower edge is
            // behind the tab bar. Bring the whole label into the scroll viewport.
            for _ in 0..<4 {
                let frame = row.frame
                let top = app.navigationBars.firstMatch.frame.maxY + 12
                let bottom = rowContentBottom(in: app)
                let delta = frame.maxY > bottom ? min(120, frame.maxY - bottom + 12)
                    : frame.minY < top ? -min(120, top - frame.minY + 12) : 0
                if delta == 0 { break }
                // A whole-screen swipe can remove the short pinned Dispatcher
                // section from the lazy list. Move only the measured overflow.
                let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: (top + bottom) / 2))
                start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -delta)))
            }
            let frame = row.frame
            XCTAssertGreaterThanOrEqual(frame.minY, app.navigationBars.firstMatch.frame.maxY + 12)
            XCTAssertLessThanOrEqual(frame.maxY, rowContentBottom(in: app))
            // The CI press at the outer row's center navigated instead of opening its menu.
            // Target the left-side label content explicitly.
            let point = CGPoint(x: frame.minX + frame.width * 0.25, y: frame.midY)
            XCTContext.runActivity(named: "Long-press Dispatcher label at \(point), row \(frame)") { _ in
                app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x, dy: point.y)).press(forDuration: 1.2)
            }
            XCTAssertTrue(settings.waitForExistence(timeout: 5), "Long-pressing the Dispatcher label must offer Agent settings")
        } else {
            longPressUntilMenu(row, shows: settings)
        }
        waitAndTap(settings, until: element(app, "agent-settings-summary"))
    }

    func testSleepingAgentShowsPendingChoiceAndResetRefusal() {
        let app = launchApp(["--companion-preview", "--companion-preview-context-window"])
        openSettings(app, rowID: "agent-preview-studio-juniper", sleeping: true)
        let picker = app.buttons["agent-settings-context-window"]
        XCTAssertTrue(revealInSettings(picker, in: app) && picker.isEnabled)
        XCTAssertTrue(picker.label.contains("Working context") && picker.label.contains("500K"), picker.label)
        XCTAssertTrue(app.staticTexts["Applies the next time the agent starts. Also applies when resuming a session."].exists)
        screenshot(app, "Context - sleeping agent pending choice (preview)")
        let reset = app.buttons["agent-settings-context-window-reset"]
        XCTAssertTrue(revealInSettings(reset, in: app, bottomInset: 120) && reset.isEnabled)
        // SwiftUI can call a partially clipped form control hittable; keep this action inside the viewport.
        XCTAssertLessThan(reset.frame.maxY, app.windows.firstMatch.frame.maxY - 120)
        reset.tap()
        let error = app.staticTexts["agent-settings-error"]
        XCTAssertTrue(revealInSettings(error, in: app, up: false) && error.waitForExistence(timeout: 10))
        XCTAssertTrue(error.label.contains("Preview only"))
        XCTAssertTrue(revealInSettings(picker, in: app) && picker.label.contains("500K"), "A refused reset keeps the saved choice")
    }

    func testDispatcherPendingChoiceCanChangeWithoutSleeping() {
        let app = launchApp(["--companion-preview", "--companion-preview-dispatcher", "--companion-preview-context-window"])
        openSettings(app, rowID: "dispatcher-row-preview-studio")
        let picker = app.buttons["agent-settings-context-window"]
        XCTAssertTrue(scrollTo(picker, in: app) && picker.isEnabled)
        screenshot(app, "Context - Dispatcher next-start choice (preview)")
        waitAndTap(picker, until: app.buttons["300K"])
        XCTAssertTrue(app.buttons["Auto"].exists && app.buttons["500K"].exists)
        screenshot(app, "Context - Dispatcher server choices (preview)")
        app.buttons["300K"].tap()
        let error = app.staticTexts["agent-settings-error"]
        XCTAssertTrue(scrollUntilExists(error, in: app, up: false) && error.waitForExistence(timeout: 10))
        XCTAssertTrue(error.label.contains("Preview only"))
    }

    func testReportedContextIsReadOnlyAndAwakePendingChoiceIsLocked() {
        let app = launchApp(["--companion-preview", "--companion-preview-context-window"])
        let row = element(app, "agent-preview-studio-river")
        XCTAssertTrue(scrollTo(row, in: app))
        waitAndTap(row, until: element(app, "companion-composer"))
        XCTAssertFalse(element(app, "companion-context-report").exists, "Context details don't take space from the transcript")
        let ring = app.buttons["companion-context-usage"]
        XCTAssertTrue(ring.exists && ring.isHittable)
        let picker = app.buttons["agent-settings-context-window"]
        waitAndTap(ring, until: app.buttons["companion-context-settings-row"])
        waitAndTap(app.buttons["companion-context-settings-row"], until: picker)
        XCTAssertTrue(picker.isHittable, "The ring opens Agent settings at the context row")
        XCTAssertFalse(picker.isEnabled)
        XCTAssertFalse(app.buttons["agent-settings-context-window-reset"].isEnabled)
        screenshot(app, "Context - awake pending choice locked (preview)")
        let report = element(app, "companion-context-report")
        XCTAssertTrue(scrollUntilExists(report, in: app) && scrollTo(report, in: app), "The live report is below the picker on SE")
        XCTAssertTrue(report.label.contains("Effective context:") && report.label.contains("Auto-compaction at:") && report.label.contains("Reserved:"), report.label)
        screenshot(app, "Context - current reported limits in Agent settings (preview)")
    }
}
