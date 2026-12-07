import XCTest

/// Preview-only view-only plan limits and historical routing/warnings presentation.
@MainActor final class CompanionAutoQuotaUITests: ReliableUITestCase {
    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }
    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot()); attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
    private func descendantText(_ container: XCUIElement) -> String {
        let texts = container.descendants(matching: .any).allElementsBoundByIndex.flatMap { element -> [String] in
            var parts: [String] = []
            if !element.label.isEmpty { parts.append(element.label) }
            if let value = element.value as? String, !value.isEmpty { parts.append(value) }
            return parts
        }
        return ([container.label] + texts).joined(separator: " | ")
    }
    func testPlanLimitsFromSettingsGroupsMachinesAndKeepsUnknownHonest() {
        let app = launchApp(["--companion-preview", "--companion-preview-auto-quota"])
        let link = element(app, "settings-plan-limits")
        waitAndTap(app.buttons["Settings"], until: link)
        XCTAssertFalse(element(app, "helper-presets-preview-studio").exists, "Helper presets editor was removed from Settings")
        let weekly = element(app, "plan-limits-preview-studio-claude-code")
        waitAndTap(link, until: weekly)
        capture(app, "Plan limits by computer — weekly progress")
        let studioBar = weekly.descendants(matching: .any).matching(identifier: "quota-bar-weekly").firstMatch
        XCTAssertTrue(studioBar.waitForExistence(timeout: 5))
        XCTAssertEqual(studioBar.value as? String, "59% remaining")
        XCTAssertTrue(studioBar.label.contains("Weekly") && studioBar.label.contains("Resets"), studioBar.label)
        let studioText = descendantText(weekly)
        XCTAssertTrue(studioText.contains("Claude Code") && studioText.contains("as of "), studioText)
        XCTAssertFalse(studioText.contains("Read at") || studioText.contains("% used"), studioText)
        let offline = element(app, "plan-limits-unavailable-preview-laptop")
        XCTAssertTrue(scrollUntilExists(offline, in: app) && scrollTo(offline, in: app))
        XCTAssertTrue(offline.label.contains("offline"))
        let work = element(app, "plan-limits-preview-work-claude-code")
        XCTAssertTrue(scrollUntilExists(work, in: app) && scrollTo(work, in: app))
        let workBar = work.descendants(matching: .any).matching(identifier: "quota-bar-weekly").firstMatch
        XCTAssertEqual(workBar.value as? String, "12% remaining")
        let workText = descendantText(work)
        XCTAssertTrue(workText.contains("Limit getting low") && workText.contains("Resets"), workText)
        XCTAssertFalse(workText.contains("% used") || workText.contains("High use") || workText.contains("Almost all used"), workText)
        let unknown = element(app, "plan-limits-preview-work-codex-cli")
        XCTAssertTrue(scrollUntilExists(unknown, in: app) && scrollTo(unknown, in: app))
        let unknownText = descendantText(unknown)
        XCTAssertTrue(unknownText.contains("Couldn’t check") && unknownText.contains("unknown"), unknownText)
        XCTAssertFalse(unknownText.contains("0% used") || unknownText.contains("0% remaining"), unknownText)
        let unsupported = element(app, "plan-limits-unavailable-preview-legacy")
        XCTAssertTrue(scrollUntilExists(unsupported, in: app) && scrollTo(unsupported, in: app))
        capture(app, "Plan limits — separate accounts and unsupported computer")
    }
    func testPlanLimitsWithAccessibilityTextSize() {
        let app = launchApp(["--companion-preview", "--companion-preview-auto-quota", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"])
        let link = element(app, "settings-plan-limits")
        waitAndTap(app.buttons["Settings"], until: link)
        let weekly = element(app, "plan-limits-preview-studio-claude-code")
        waitAndTap(link, until: weekly)
        capture(app, "Plan limits — accessibility text size")
        let studioBar = weekly.descendants(matching: .any).matching(identifier: "quota-bar-weekly").firstMatch
        XCTAssertTrue(studioBar.waitForExistence(timeout: 5))
        XCTAssertEqual(studioBar.value as? String, "59% remaining")
        XCTAssertTrue(studioBar.label.contains("Resets"), studioBar.label)
    }

    func testPlanLimitsIncludesGenericQuotaGroupsForCLIsWithoutPresets() {
        let app = launchApp(["--companion-preview", "--companion-preview-auto-quota", "--companion-preview-generic-quotas"])
        let link = element(app, "settings-plan-limits")
        waitAndTap(app.buttons["Settings"], until: link)
        let antigravity = element(app, "plan-limits-preview-studio-antigravity-cli")
        waitAndTap(link, until: antigravity)
        // Most-limiting group ("Other Models", 0% remaining) surfaces first; "Gemini Models" starts collapsed.
        let collapsedText = descendantText(antigravity)
        XCTAssertTrue(collapsedText.contains("Antigravity CLI"), "Known provider id must use display label: \(collapsedText)")
        XCTAssertTrue(collapsedText.contains("Read at ") && !collapsedText.contains("as of "), "Missing serverTime must render only Read at, never as of: \(collapsedText)")
        XCTAssertTrue(collapsedText.contains("Other Models") && collapsedText.contains("0% remaining") && collapsedText.contains("Resets"), collapsedText)
        XCTAssertFalse(collapsedText.contains("Gemini Models"), "Non-limiting model groups should start collapsed")
        XCTAssertFalse(antigravity.descendants(matching: .any).matching(identifier: "quota-bar-weekly").firstMatch.exists, "Buckets take precedence over duplicate top-level weekly window")
        XCTAssertFalse(antigravity.descendants(matching: .any).matching(identifier: "quota-bar-fiveHour").firstMatch.exists, "Buckets take precedence over duplicate top-level 5-hour window")
        XCTAssertFalse(antigravity.descendants(matching: .any).matching(identifier: "quota-bar-other:0").firstMatch.exists, "Buckets take precedence over duplicate otherWindows")
        let toggle = antigravity.buttons["quota-other-groups-toggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        assertMinimumTarget(toggle, "Show other model groups", width: 0)
        toggle.tap()
        let expandedText = descendantText(antigravity)
        for text in ["Gemini Models", "Weekly", "Daily", "Hourly", "96% remaining", "75% remaining", "unknown"] {
            XCTAssertTrue(expandedText.contains(text), "Plan limits must retain \(text): \(expandedText)")
        }
        let missing = element(app, "plan-limits-preview-studio-unknown-cli")
        XCTAssertTrue(scrollUntilExists(missing, in: app) && scrollTo(missing, in: app))
        let missingText = descendantText(missing)
        XCTAssertTrue(missingText.contains("unknown"), missingText)
        XCTAssertFalse(missingText.contains("0%") || missingText.contains("100%"), missingText)
    }

    func testHelperSettingsAndHeldStartShowTheirOwnRouting() {
        let app = launchApp(["--companion-preview", "--companion-preview-helper-presets"])
        let row = element(app, "agent-preview-studio-juniper")
        XCTAssertTrue(scrollUntilExists(row, in: app) && scrollTo(row, in: app))
        let settings = app.buttons["Agent settings"]
        longPressUntilMenu(row, shows: settings)
        waitAndTap(settings, until: element(app, "agent-settings-summary"))
        XCTAssertFalse(element(app, "agent-settings-helper-auto").exists, "Helper presets editor link was removed from Agent settings")
        let summary = element(app, "helper-routing-summary")
        XCTAssertTrue(scrollUntilExists(summary, in: app) && scrollTo(summary, in: app))
        XCTAssertTrue(summary.label == "gpt-6.1-sol, high effort. From the helper settings for this difficulty.")
        XCTAssertTrue(element(app, "helper-routing-reason").label == "From the helper settings for this difficulty")
        capture(app, "Helper settings - routing explanation (preview)")
        waitAndTap(app.buttons["Done"], untilGone: element(app, "agent-settings-summary"))
        let tab = app.tabBars.buttons["Needs you"]
        if !tab.exists { waitAndTap(app.tabBars.buttons["Home"], until: tab) }
        let request = element(app, "helper-request-routing")
        waitAndTap(tab, until: request)
        XCTAssertTrue(scrollUntilExists(request, in: app) && scrollTo(request, in: app))
        XCTAssertEqual(request.label, "Codex CLI · hard")
        capture(app, "Held start - requested routing (preview)")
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

    func testPlanLimitsAppearancesAndAccessibilityXXXL() {
        let appearances: [(String, [String])] = [
            ("plan-limits-light", ["--companion-preview-light"]),
            ("plan-limits-dark", ["--companion-preview-dark"]),
            ("plan-limits-ax-xxxl", ["--companion-preview-light", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]),
        ]
        for (name, flags) in appearances {
            let app = launchApp(["--companion-preview", "--companion-preview-auto-quota", "--companion-preview-generic-quotas"] + flags, attempts: 1)
            let settingsNav = app.navigationBars["Settings"]
            waitAndTap(app.buttons["Settings"], until: settingsNav)
            let link = element(app, "settings-plan-limits")
            XCTAssertTrue(scrollUntilExists(link, in: app) && scrollTo(link, in: app), "Plan limits row must be reachable in Settings")
            let first = element(app, "plan-limits-preview-studio-antigravity-cli")
            waitAndTap(link, until: first)
            capture(app, name)
            app.terminate()
        }
    }
}
