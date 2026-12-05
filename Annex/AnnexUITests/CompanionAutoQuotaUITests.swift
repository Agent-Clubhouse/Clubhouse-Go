import XCTest

/// Preview-only presentation and refused edits. No real Auto start or desktop provider reading is exercised.
@MainActor final class CompanionAutoQuotaUITests: ReliableUITestCase {
    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }
    func testPlanLimitsFromSettingsGroupsMachinesAndKeepsUnknownHonest() {
        let app = launchApp(["--companion-preview", "--companion-preview-auto-quota"])
        let link = element(app, "settings-plan-limits")
        waitAndTap(app.buttons["Settings"], until: link)
        let weekly = element(app, "plan-limits-preview-studio-claude-code")
        waitAndTap(link, until: weekly)
        capture(app, "Plan limits by desktop — weekly progress")
        XCTAssertTrue(weekly.label.contains("Claude Code") && weekly.label.contains("41% used"), weekly.debugDescription)
        XCTAssertTrue(weekly.label.contains("ago"))
        XCTAssertFalse(weekly.label.contains("Read at"))
        let offline = element(app, "plan-limits-unavailable-preview-laptop")
        XCTAssertTrue(scrollUntilExists(offline, in: app) && scrollTo(offline, in: app))
        XCTAssertTrue(offline.label.contains("offline"))
        let work = element(app, "plan-limits-preview-work-claude-code")
        XCTAssertTrue(scrollUntilExists(work, in: app) && scrollTo(work, in: app))
        XCTAssertTrue(work.label.contains("88% used") && work.label.contains("Limit getting low") && work.label.contains("Resets"))
        XCTAssertFalse(work.label.contains("High use") || work.label.contains("Almost all used"))
        let unknown = element(app, "plan-limits-preview-work-codex-cli")
        XCTAssertTrue(scrollUntilExists(unknown, in: app) && scrollTo(unknown, in: app))
        XCTAssertTrue(unknown.label.contains("Couldn’t check"))
        XCTAssertFalse(unknown.label.contains("0% used"))
        let unsupported = element(app, "plan-limits-unavailable-preview-legacy")
        XCTAssertTrue(scrollUntilExists(unsupported, in: app) && scrollTo(unsupported, in: app))
        capture(app, "Plan limits — separate accounts and unsupported desktop")
    }
    func testPlanLimitsWithAccessibilityTextSize() {
        let app = launchApp(["--companion-preview", "--companion-preview-auto-quota", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"])
        let link = element(app, "settings-plan-limits")
        waitAndTap(app.buttons["Settings"], until: link)
        let weekly = element(app, "plan-limits-preview-studio-claude-code")
        waitAndTap(link, until: weekly)
        capture(app, "Plan limits — accessibility text size")
        XCTAssertTrue(weekly.label.contains("41% used") && weekly.label.contains("Resets"), weekly.debugDescription)
    }
    private func openPresets(_ app: XCUIApplication) {
        let link = element(app, "helper-presets-preview-studio")
        waitAndTap(app.buttons["Settings"], until: link)
        waitAndTap(link, until: element(app, "helper-auto-effective"))
    }
    private func project(_ app: XCUIApplication, _ id: String) {
        let link = element(app, "helper-auto-project-\(id)")
        XCTAssertTrue(scrollUntilExists(link, in: app) && scrollTo(link, in: app))
        waitAndTap(link, until: element(app, "helper-auto-scope-project"))
    }
    private func agent(_ app: XCUIApplication, _ id: String) {
        let link = element(app, "helper-auto-agent-\(id)")
        XCTAssertTrue(scrollUntilExists(link, in: app) && scrollTo(link, in: app))
        waitAndTap(link, until: element(app, "helper-auto-scope-agent"))
    }
    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot()); attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
    func testGenericCLIsWithoutPresetsShowAllQuotaGroupsAndUnknownMeasurements() {
        let app = launchApp(["--companion-preview", "--companion-preview-auto-quota", "--companion-preview-generic-quotas"])
        let link = element(app, "helper-presets-preview-studio")
        waitAndTap(app.buttons["Settings"], until: link)
        let antigravity = element(app, "helper-quota-antigravity-cli")
        waitAndTap(link, until: antigravity)
        antigravity.tap()
        let weekly = element(app, "quota-bucket-0-0")
        XCTAssertTrue(scrollUntilExists(weekly, in: app) && scrollTo(weekly, in: app))
        XCTAssertTrue(weekly.label.contains("Gemini limit (weekly)") && weekly.label.contains("96% remaining"), weekly.label)
        XCTAssertTrue(weekly.label.contains("Resets"))
        let hourly = element(app, "quota-bucket-0-2")
        XCTAssertTrue(scrollUntilExists(hourly, in: app) && scrollTo(hourly, in: app))
        XCTAssertTrue(hourly.label.contains("Hourly limit (hourly)") && hourly.label.contains("Unknown"), hourly.label)
        XCTAssertTrue(hourly.label.contains("Reset time unknown"))
        XCTAssertFalse(hourly.label.contains("0%") || hourly.label.contains("100%"))
        let other = element(app, "quota-bucket-1-0")
        XCTAssertTrue(scrollUntilExists(other, in: app) && scrollTo(other, in: app))
        XCTAssertTrue(app.staticTexts["Other Models"].exists)
        XCTAssertTrue(other.label.contains("Other limit (rolling_moon)") && other.label.contains("0% remaining"), other.label)
        let future = element(app, "helper-quota-future-cli")
        XCTAssertTrue(scrollUntilExists(future, in: app) && scrollTo(future, in: app))
        future.tap()
        let futureWindow = app.staticTexts["Future group"]
        XCTAssertTrue(scrollUntilExists(futureWindow, in: app) && scrollTo(futureWindow, in: app))
        let futureBucket = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == %@ AND label CONTAINS %@", "quota-bucket-0-0", "Future limit (new_window)")).firstMatch
        XCTAssertTrue(scrollUntilExists(futureBucket, in: app) && scrollTo(futureBucket, in: app))
        XCTAssertTrue(futureBucket.label.contains("62.5% remaining") && futureBucket.label.contains("Reset time unknown"), futureBucket.label)
        let missing = element(app, "helper-quota-unknown-cli")
        XCTAssertTrue(scrollUntilExists(missing, in: app) && scrollTo(missing, in: app))
        XCTAssertTrue(missing.label.contains("Unknown"))
        XCTAssertFalse(missing.label.contains("0%") || missing.label.contains("100%"))
    }

    func testPlanLimitsIncludesGenericQuotaGroupsForCLIsWithoutPresets() {
        let app = launchApp(["--companion-preview", "--companion-preview-auto-quota", "--companion-preview-generic-quotas"])
        let link = element(app, "settings-plan-limits")
        waitAndTap(app.buttons["Settings"], until: link)
        let antigravity = element(app, "plan-limits-preview-studio-antigravity-cli")
        waitAndTap(link, until: antigravity)
        for text in ["Gemini Models", "Gemini limit (weekly)", "Daily limit (daily)", "Hourly limit (hourly)",
                     "Other Models", "Other limit (rolling_moon)", "96% remaining", "75% remaining", "Unknown", "Resets", "Reset time unknown"] {
            XCTAssertTrue(antigravity.label.contains(text), "Plan limits must retain \(text): \(antigravity.label)")
        }
        let missing = element(app, "plan-limits-preview-studio-unknown-cli")
        XCTAssertTrue(scrollUntilExists(missing, in: app) && scrollTo(missing, in: app))
        XCTAssertTrue(missing.label.contains("Unknown"))
        XCTAssertFalse(missing.label.contains("0%") || missing.label.contains("100%"))
    }

    func testAutoAppScopeAndQuotaKeepDesktopWordsAndRefusedEdit() {
        let app = launchApp(["--companion-preview", "--companion-preview-auto-quota"])
        openPresets(app)
        XCTAssertTrue(element(app, "helper-auto-effective").label.contains("On"))
        XCTAssertEqual(element(app, "helper-auto-source").label, "Set for the whole app")
        app.buttons["helper-auto-change-off"].tap()
        let error = element(app, "helper-presets-error")
        XCTAssertTrue(error.waitForExistence(timeout: 10) && error.label.contains("Preview only"))
        XCTAssertTrue(element(app, "helper-auto-effective").label.contains("On"))
        let claude = element(app, "helper-quota-claude-code")
        XCTAssertTrue(scrollTo(claude, in: app))
        claude.tap()
        let modelWindow = app.staticTexts["Fable: 99% used"]
        XCTAssertTrue(scrollUntilExists(modelWindow, in: app) && scrollTo(modelWindow, in: app))
        XCTAssertTrue(element(app, "helper-quota-state-known").exists)
        capture(app, "Auto and model-specific limits (preview)")
        let stale = app.staticTexts["Last checked too long ago"]
        XCTAssertTrue(scrollUntilExists(stale, in: app) && scrollTo(stale, in: app))
        XCTAssertTrue(element(app, "helper-quota-codex-cli").label.contains("Unknown"))
        XCTAssertFalse(app.staticTexts["Healthy"].exists)
        capture(app, "Unknown stale quota (preview)")
    }
    func testCopilotIsALastResortAndRefusedOptOutKeepsServerValue() {
        let app = launchApp(["--companion-preview", "--companion-preview-auto-quota"])
        openPresets(app)
        let candidate = element(app, "helper-auto-candidate-copilot-cli")
        XCTAssertTrue(scrollUntilExists(candidate, in: app) && scrollTo(candidate, in: app))
        XCTAssertTrue(candidate.label.contains("Auto candidate (last resort)"))
        let toggle = app.switches["helper-auto-copilot"]
        XCTAssertTrue(scrollUntilExists(toggle, in: app) && scrollTo(toggle, in: app))
        XCTAssertEqual(toggle.value as? String, "1")
        XCTAssertTrue(toggle.isEnabled)
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        let error = element(app, "helper-presets-error")
        XCTAssertTrue(scrollUntilExists(error, in: app, up: false) && scrollTo(error, in: app, up: false))
        XCTAssertTrue(error.label.contains("Preview only"))
        XCTAssertTrue(scrollUntilExists(toggle, in: app) && scrollTo(toggle, in: app))
        XCTAssertEqual(toggle.value as? String, "1")
        XCTAssertTrue(candidate.label.contains("Auto candidate (last resort)"))
    }
    func testProjectOffAndNotOrchestratingPreserveSavedAgentOn() {
        let app = launchApp(["--companion-preview", "--companion-preview-auto-quota"])
        openPresets(app)
        project(app, "website")
        XCTAssertEqual(element(app, "helper-auto-reason").label, "This project turned it off")
        XCTAssertFalse(app.buttons["helper-auto-change-on"].exists)
        XCTAssertTrue(app.buttons["helper-auto-change-inherit"].isEnabled)
        capture(app, "Project override (preview)")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        project(app, "clubhouse")
        agent(app, "juniper")
        XCTAssertTrue(element(app, "helper-auto-scope-agent").label.contains("On"))
        XCTAssertTrue(element(app, "helper-auto-effective").label.contains("Off"))
        XCTAssertEqual(element(app, "helper-auto-reason").label, "This agent doesn’t orchestrate")
        XCTAssertFalse(element(app, "helper-auto-scope-persona").exists, "Personas were retired")
        XCTAssertTrue(app.buttons["helper-auto-change-inherit"].isEnabled)
        capture(app, "Not orchestrating with agent on (preview)")
    }
    func testReportOnlyBlocksOrchestrationAndAllowsAutoOffAndClear() {
        let app = launchApp(["--companion-preview", "--companion-preview-auto-quota", "--companion-preview-report-only"])
        let row = element(app, "agent-preview-studio-juniper")
        XCTAssertTrue(scrollUntilExists(row, in: app) && scrollTo(row, in: app))
        let settings = app.buttons["Agent settings"]
        longPressUntilMenu(row, shows: settings)
        waitAndTap(settings, until: element(app, "agent-settings-summary"))
        let reportOnly = element(app, "agent-settings-report-only")
        XCTAssertTrue(scrollUntilExists(reportOnly, in: app) && scrollTo(reportOnly, in: app))
        // The switches sit below the report-only note; the lazy Form loads them only once they're near the screen.
        let orchestrate = element(app, "agent-settings-orchestrate")
        let crossProject = element(app, "agent-settings-orchestrate-cross-project")
        XCTAssertTrue(scrollUntilExists(crossProject, in: app, maxSwipes: 3) && scrollTo(orchestrate, in: app, up: false, maxSwipes: 2))
        XCTAssertFalse(orchestrate.isEnabled)
        XCTAssertFalse(crossProject.isEnabled)
        XCTAssertFalse(element(app, "agent-settings-orchestrate-dispatcher").exists)
        capture(app, "Report-only helper cannot enable orchestration")
        let auto = element(app, "agent-settings-helper-auto")
        XCTAssertTrue(scrollUntilExists(auto, in: app, up: false) && scrollTo(auto, in: app, up: false))
        waitAndTap(auto, until: element(app, "helper-auto-scope-agent"))
        XCTAssertFalse(app.buttons["helper-auto-change-on"].exists)
        XCTAssertTrue(app.buttons["helper-auto-change-off"].isEnabled)
        XCTAssertTrue(app.buttons["helper-auto-change-inherit"].isEnabled)
        capture(app, "Report-only helper keeps Auto provider off and clear available")
    }
    func testHeldAndSavedWarningsAreHistoricalInformation() {
        let app = launchApp(["--companion-preview", "--companion-preview-auto-quota"])
        let row = element(app, "agent-preview-studio-juniper")
        XCTAssertTrue(scrollUntilExists(row, in: app) && scrollTo(row, in: app))
        let settings = app.buttons["Agent settings"]
        longPressUntilMenu(row, shows: settings)
        waitAndTap(settings, until: element(app, "agent-settings-summary"))
        let saved = element(app, "helper-routing-warning")
        XCTAssertTrue(scrollUntilExists(saved, in: app) && scrollTo(saved, in: app))
        XCTAssertTrue(saved.label.contains("Warning saved with this start") && saved.label.contains("Known at"))
        capture(app, "Saved start warning (preview)")
        waitAndTap(app.buttons["Done"], untilGone: element(app, "agent-settings-summary"))
        let tab = app.tabBars.buttons["Needs you"]
        if !tab.exists { waitAndTap(app.tabBars.buttons["Home"], until: tab) }
        let request = app.staticTexts.matching(identifier: "helper-request-routing").matching(NSPredicate(format: "label == %@", "auto · hard")).firstMatch
        waitAndTap(tab, until: request)
        XCTAssertTrue(scrollUntilExists(request, in: app) && scrollTo(request, in: app))
        XCTAssertEqual(request.label, "auto · hard")
        let warning = element(app, "helper-request-warning")
        XCTAssertTrue(scrollUntilExists(warning, in: app) && scrollTo(warning, in: app))
        XCTAssertTrue(warning.label.contains("Warning when requested") && warning.label.contains("started on it anyway"))
        XCTAssertTrue(app.buttons.matching(identifier: "helper-request-approve").firstMatch.isEnabled)
        capture(app, "Request-time warning (preview)")
    }
    func testDispatcherAutoScopesAreReadOnly() {
        let app = launchApp(["--companion-preview", "--companion-preview-auto-quota", "--companion-preview-dispatcher"])
        // The Dispatcher's pinned row belongs to Home, independent of the restored tab.
        // Use the visible tab button on both iPhone and iPad.
        let home = app.buttons.matching(NSPredicate(format: "label == %@", "Home")).firstMatch
        XCTAssertTrue(home.waitForExistence(timeout: 15))
        home.tap()
        let row = element(app, "dispatcher-row-preview-studio")
        XCTAssertTrue(scrollUntilExists(row, in: app) && scrollTo(row, in: app))
        waitAndTap(row, until: element(app, "companion-chat-header"))
        let settings = app.buttons["Agent settings"]
        waitAndTap(app.navigationBars.buttons["Conversation actions"], until: settings)
        waitAndTap(settings, until: element(app, "agent-settings-helper-auto"))
        waitAndTap(element(app, "agent-settings-helper-auto"), until: element(app, "helper-auto-effective"))
        XCTAssertEqual(element(app, "helper-auto-reason").label, "The Dispatcher doesn’t start helpers")
        XCTAssertFalse(app.buttons["helper-auto-change-on"].exists || app.buttons["helper-auto-change-off"].exists || app.buttons["helper-auto-change-inherit"].exists)
        capture(app, "Dispatcher Auto policy is read-only (preview)")
    }

}
