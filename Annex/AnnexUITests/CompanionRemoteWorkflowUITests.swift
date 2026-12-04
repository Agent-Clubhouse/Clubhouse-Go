import XCTest

@MainActor final class CompanionRemoteWorkflowUITests: ReliableUITestCase {
    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement { app.descendants(matching: .any).matching(identifier: id).firstMatch }
    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
    private func desktop(offered: Bool = true, extra: [String] = []) -> XCUIApplication {
        let app = launchApp(["--companion-preview", "--companion-preview-start-home", "--companion-preview-light"] + (offered ? ["--companion-preview-remote-workflows"] : []) + extra, attempts: 1)
        waitAndTap(app.buttons["Settings"], until: app.buttons["settings-close"])
        waitAndTap(app.buttons["settings-desktop-preview-studio"], until: app.navigationBars["Studio Mac"])
        return app
    }
    private func groups(_ app: XCUIApplication) {
        let link = app.buttons["settings-group-projects"]
        XCTAssertTrue(scrollTo(link, in: app, maxSwipes: 10))
        waitAndTap(link, until: app.navigationBars["Group projects"])
    }
    func testAbsentDesktopContractsOfferNoGroupControls() {
        let app = desktop(offered: false)
        app.swipeUp()
        XCTAssertFalse(app.buttons["settings-group-projects"].exists)
        capture(app, "741 before — desktop declares no remote group controls")
    }
    func testCreateDraftDoesNothingUntilHumanSave() {
        let app = desktop(); groups(app)
        capture(app, "741 after — paired desktop group projects")
        waitAndTap(app.buttons["remote-group-create"], until: element(app, "remote-group-name"))
        let name = app.textFields["remote-group-name"]
        name.tap(); name.typeText("Planning")
        capture(app, "741 group draft — explicit Save required")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertFalse(app.staticTexts["Planning"].exists)
        waitAndTap(app.buttons["remote-group-create"], until: element(app, "remote-group-name"))
        name.tap(); name.typeText("Planning")
        app.buttons["remote-group-save"].tap()
        XCTAssertTrue(element(app, "remote-group-created").waitForExistence(timeout: 10))
        capture(app, "741 group creation — confirmed original result")
    }
    func testRoleDraftDoesNotChangeDesktopModeUntilSave() {
        let app = desktop(); groups(app)
        waitAndTap(app.buttons["remote-group-preview-group"], until: element(app, "remote-role-mode"))
        capture(app, "741 group roles — own permissions remain read only")
        element(app, "remote-role-mode").tap(); app.buttons["Allow"].tap()
        app.navigationBars.buttons.firstMatch.tap()
        waitAndTap(app.buttons["remote-group-preview-group"], until: element(app, "remote-role-mode"))
        XCTAssertTrue(element(app, "remote-role-mode").label.contains("Ask"))
        element(app, "remote-role-mode").tap(); app.buttons["Allow"].tap()
        app.buttons["remote-role-save"].tap()
        XCTAssertTrue(app.staticTexts["Role saved."].waitForExistence(timeout: 10))
        XCTAssertTrue(scrollTo(app.staticTexts["Role saved."], in: app, maxSwipes: 8))
        XCTAssertTrue(element(app, "remote-role-mode").label.contains("Allow"))
        capture(app, "741 role saved — confirmed outcome and fresh view")
    }
    func testLostCreateReplySurvivesNavigationAndChecksOriginalWithoutResubmitting() {
        let app = desktop(extra: ["--companion-preview-remote-lost-reply"]); groups(app)
        waitAndTap(app.buttons["remote-group-create"], until: element(app, "remote-group-name"))
        app.textFields["remote-group-name"].tap(); app.textFields["remote-group-name"].typeText("Planning")
        app.buttons["remote-group-save"].tap()
        XCTAssertTrue(app.buttons["remote-workflow-check"].waitForExistence(timeout: 10))
        app.navigationBars.buttons.firstMatch.tap()
        waitAndTap(app.buttons["remote-group-create"], until: app.buttons["remote-workflow-check"])
        XCTAssertFalse(app.buttons["remote-group-save"].isEnabled)
        app.buttons["remote-workflow-check"].tap()
        XCTAssertTrue(element(app, "remote-group-created").waitForExistence(timeout: 10))
        capture(app, "741 lost create reply — checked original request")
    }
    func testHandoffAskShowsTheToolRefusalAndRetainsNativeCancellationState() {
        let app = launchApp(["--companion-preview", "--companion-preview-light", "--companion-preview-remote-workflows"], attempts: 1)
        let row = element(app, "agent-preview-studio-juniper"), fold = element(app, "fold-quiet-preview-studio-clubhouse")
        scrollUntilExists(fold, in: app); expandFold(fold, revealing: row, in: app)
        let settings = app.buttons["Agent settings"]
        longPressUntilMenu(row, shows: settings)
        waitAndTap(settings, until: element(app, "agent-settings-summary"))
        XCTAssertTrue(scrollTo(app.buttons["agent-handoffs"], in: app, maxSwipes: 10))
        waitAndTap(app.buttons["agent-handoffs"], until: app.navigationBars["Handoffs"])
        XCTAssertTrue(app.staticTexts["Cancellation pending · Offered"].waitForExistence(timeout: 10))
        capture(app, "741 handoffs — retained native state and human blockers")
        waitAndTap(app.buttons["remote-handoff-offer"], until: element(app, "remote-handoff-task"))
        app.textFields["remote-handoff-task"].tap(); app.textFields["remote-handoff-task"].typeText("Continue task")
        app.textViews["remote-handoff-brief"].tap(); app.textViews["remote-handoff-brief"].typeText("Remaining work and checks.")
        let mode = element(app, "remote-handoff-mode")
        XCTAssertTrue(scrollTo(mode, in: app, maxSwipes: 8)); mode.tap(); app.buttons["Branch"].tap()
        XCTAssertEqual(app.textFields["remote-handoff-task"].value as? String, "Continue task")
        XCTAssertEqual(app.textViews["remote-handoff-brief"].value as? String, "Remaining work and checks.")
        let save = app.buttons["remote-handoff-save"]
        XCTAssertTrue(scrollTo(save, in: app, maxSwipes: 8)); save.tap()
        XCTAssertTrue(app.staticTexts["Waiting for the human to approve this exact handoff."].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["Handoff accepted"].exists)
        XCTAssertTrue(scrollTo(app.staticTexts["Waiting for the human to approve this exact handoff."], in: app, maxSwipes: 8))
        capture(app, "741 handoff Ask — tool refusal is not success")
    }
}
