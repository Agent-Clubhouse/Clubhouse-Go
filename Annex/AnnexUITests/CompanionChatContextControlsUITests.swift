import XCTest

/// Socket-free sample desktop acceptance. Wire execution is independently covered
/// by CompanionContextWindowServiceTests; the opt-in sample records the real encoder.
@MainActor final class CompanionChatContextControlsUITests: ReliableUITestCase {
    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func waitValue(_ element: XCUIElement, contains value: String, file: StaticString = #filePath, line: UInt = #line) {
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (element.value as? String)?.contains(value) == true
        }, object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed, "Expected \(value), got \(element.value ?? "nil")", file: file, line: line)
    }

    private func openChat(sleeping: Bool = false, dispatcher: Bool = false, arguments: [String] = []) -> XCUIApplication {
        let app = launchApp(["--companion-preview", "--companion-preview-context-window", "--companion-preview-chat-context",
                             "--companion-chat-controls-se-width"] + (dispatcher ? ["--companion-preview-dispatcher"] : []) + arguments)
        let home = app.buttons.matching(NSPredicate(format: "label == %@", "Home")).firstMatch
        if home.exists && !home.isSelected { home.tap() }
        let row = element(app, dispatcher ? "dispatcher-row-preview-studio" : sleeping ? "agent-preview-studio-juniper" : "agent-preview-studio-river")
        if sleeping { expandFold(element(app, "fold-quiet-preview-studio-clubhouse"), revealing: row, in: app) }
        XCTAssertTrue(scrollTo(row, in: app))
        if dispatcher {
            // Tap the visible part of the pinned row rather than scrolling the
            // whole short section offscreen or using a center behind the tab bar.
            let top = app.navigationBars.firstMatch.frame.maxY + 12
            let visible = row.frame.intersection(CGRect(x: 0, y: top, width: app.frame.width,
                                                        height: rowContentBottom(in: app) - top))
            XCTAssertFalse(visible.isNull)
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: visible.midX, dy: visible.midY)).tap()
            XCTAssertTrue(app.buttons["companion-level-menu"].waitForExistence(timeout: 10))
        } else { waitAndTap(row, until: app.buttons["companion-level-menu"]) }
        let options = app.buttons["companion-level-menu"]
        waitValue(options, contains: "Saved for next start: 500K")
        XCTAssertEqual(options.frame.width, 44, accuracy: 1)
        XCTAssertEqual(options.frame.height, 44, accuracy: 1)
        return app
    }

    private func openMenu(_ app: XCUIApplication, dispatcher: Bool = false) {
        waitAndTap(app.buttons["companion-level-menu"], until: element(app, "companion-context-menu"))
        for id in ["companion-permissions-menu", "companion-model-menu", "companion-context-menu",
                   dispatcher ? "companion-dispatcher-behavior-menu" : "companion-effort-menu"] {
            let row = element(app, id)
            XCTAssertTrue(row.exists, "Top-level \(id)")
        }
        // UIKit owns menu row geometry (42pt AX content frames on SE). Sample one
        // frame rather than issuing extra full accessibility snapshots for every row.
        let geometry = XCTAttachment(string: "System-owned Context menu row: \(element(app, "companion-context-menu").frame)")
        geometry.name = "Native menu row geometry"; geometry.lifetime = .keepAlways; add(geometry)
        XCTAssertTrue(element(app, "companion-context-menu").label.hasPrefix("Context:"))
        XCTAssertTrue(element(app, dispatcher ? "companion-dispatcher-behavior-menu" : "companion-effort-menu")
            .label.hasPrefix(dispatcher ? "Behavior:" : "Reasoning effort:"))
    }

    private func dismissMenu(_ app: XCUIApplication) {
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 2, dy: app.frame.midY)).tap()
    }

    func testAwakeContextExplainsSleepAndSendsNothing() {
        let app = openChat()
        let options = app.buttons["companion-level-menu"]
        XCTAssertTrue((options.value as? String ?? "").contains("Context: Effective context:"))
        XCTAssertTrue((options.value as? String ?? "").contains("Auto-compaction at:"))
        XCTAssertTrue((options.value as? String ?? "").contains("Reasoning effort:"))
        openMenu(app)
        waitAndTap(element(app, "companion-context-menu"), until: element(app, "companion-context-choice-300000"))
        XCTAssertFalse(element(app, "companion-context-choice-300000").isEnabled)
        let explanation = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Sleep River to change context.")).firstMatch
        XCTAssertTrue(explanation.exists, "The awake menu explains why no update is sent")
        dismissMenu(app)
        waitValue(element(app, "companion-chat-context-command"), contains: "0: No context updates")
    }

    func testSleepingContextChoiceSendsContextWindowAndShowsTheReceipt() {
        let app = openChat(sleeping: true)
        openMenu(app)
        waitAndTap(element(app, "companion-context-menu"), until: element(app, "companion-context-choice-300000"))
        let choice = element(app, "companion-context-choice-300000")
        XCTAssertTrue(choice.isEnabled)
        choice.tap()
        let command = element(app, "companion-chat-context-command")
        waitValue(command, contains: "\"contextWindow\":\"300000\"")
        XCTAssertTrue((command.value as? String ?? "").contains("1: "))
        XCTAssertTrue((command.value as? String ?? "").contains("\"type\":\"agent.update\""))
        waitValue(app.buttons["companion-level-menu"], contains: "Saved for next start: 300K")
    }

    func testAwakeDispatcherHonorsAlwaysEditableContextMetadata() {
        let app = openChat(dispatcher: true)
        openMenu(app, dispatcher: true)
        waitAndTap(element(app, "companion-context-menu"), until: element(app, "companion-context-choice-300000"))
        let choice = element(app, "companion-context-choice-300000")
        XCTAssertTrue(choice.isEnabled, "The desktop permits Dispatcher next-start settings while awake")
        choice.tap()
        let command = element(app, "companion-chat-context-command")
        waitValue(command, contains: "\"contextWindow\":\"300000\"")
        XCTAssertTrue((command.value as? String ?? "").contains("\"agentId\":\"durable_dispatcher\""))
        waitValue(app.buttons["companion-level-menu"], contains: "Saved for next start: 300K")
    }

    private func receiptSurvivesRefreshFailure(defaultReceipt: Bool) {
        let app = openChat(sleeping: true, arguments: ["--companion-chat-context-refresh-fails"]
                           + (defaultReceipt ? ["--companion-chat-context-receipt-default"] : []))
        openMenu(app)
        waitAndTap(element(app, "companion-context-menu"), until: element(app, "companion-context-choice-300000"))
        element(app, "companion-context-choice-300000").tap()
        let command = element(app, "companion-chat-context-command")
        waitValue(command, contains: "\"contextWindow\":\"300000\"")
        let refreshed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let value = command.value as? String,
                  let count = value.components(separatedBy: "refresh failures: ").last.flatMap(Int.init) else { return false }
            return count > 0
        }, object: command)
        XCTAssertEqual(XCTWaiter.wait(for: [refreshed], timeout: 10), .completed, "A post-write read must actually fail in this proof")
        // The command asks for 300K. The first case receives Default instead: the
        // visible value must come from that receipt, never the tap or a failed GET.
        waitValue(app.buttons["companion-level-menu"], contains: "Saved for next start: \(defaultReceipt ? "Auto" : "300K")")
        openMenu(app)
        waitAndTap(element(app, "companion-context-menu"), until: element(app, "companion-context-default"))
        XCTAssertFalse(app.staticTexts["Sample post-save refresh failed."].exists,
                       "Refresh failure must not replace the confirmed saved context with an error")
    }

    func testAuthoritativeReceiptCanDifferFromRequestedContext() {
        receiptSurvivesRefreshFailure(defaultReceipt: true)
    }

    func testSavedReceiptRemainsVisibleWhenPostWriteReadFails() {
        receiptSurvivesRefreshFailure(defaultReceipt: false)
    }

    private func summaryFits(arguments: [String], name: String) {
        let app = openChat(arguments: ["--companion-preview-assistive-keyboard"] + arguments)
        let composer = element(app, "companion-composer")
        let spoken = app.buttons["companion-level-menu"].value as? String ?? ""
        XCTAssertTrue(spoken.contains("Context:") && spoken.contains("Reasoning effort:"), spoken)
        composer.tap(); composer.typeText("Keep this draft")
        requireVisibleKeyboard(app, for: composer)
        let card = element(app, "companion-composer-card-bounds").frame
        XCTAssertLessThanOrEqual(card.width, 343.5, "The actual composer is capped at SE/mini width")
        let controls = element(app, "companion-chat-controls-bounds")
        XCTAssertTrue(card.insetBy(dx: -1, dy: -1).contains(controls.frame), "The circle and summary stay inside the composer: \(controls.frame) in \(card)")
        XCTAssertLessThanOrEqual(controls.frame.height, 45)
        var previous: CGRect?
        for id in ["companion-attach", "companion-level-menu", "companion-interrupt", "companion-send", "companion-dismiss-keyboard"] {
            let control = element(app, id)
            XCTAssertTrue(control.exists && control.isHittable, id)
            let frame = control.frame
            XCTAssertGreaterThanOrEqual(frame.width, 43.5)
            XCTAssertGreaterThanOrEqual(frame.height, 43.5)
            if id == "companion-attach" {
                XCTAssertLessThanOrEqual(frame.maxX + 6, card.minX, "Image attachment is outside the lens")
            } else {
                XCTAssertTrue(card.insetBy(dx: -1, dy: -1).contains(frame), "\(id): \(frame) outside \(card)")
            }
            if let previous { XCTAssertLessThanOrEqual(previous.maxX, frame.minX + 1, "Action targets must not overlap") }
            previous = frame
        }
        XCTAssertLessThanOrEqual(controls.frame.maxX, element(app, "companion-interrupt").frame.minX + 1)
        XCTAssertEqual(controls.value as? String, "High", "Context token counts are absent from the visible caption")
        let capture = XCTAttachment(screenshot: app.screenshot())
        capture.name = name; capture.lifetime = .keepAlways; add(capture)
    }

    func testSummaryFitsSEWidthWithTheKeyboardAndAllActions() {
        summaryFits(arguments: ["--companion-preview-theme-latte"], name: "PRIVATE chat controls SE width default text")
    }

    func testSummaryFitsSEWidthAtLargestAccessibilityText() {
        summaryFits(arguments: ["--companion-preview-theme-mocha", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"],
                    name: "PRIVATE chat controls SE width largest accessibility text")
    }
}
