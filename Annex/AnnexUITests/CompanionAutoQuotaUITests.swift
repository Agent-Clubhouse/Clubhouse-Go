import XCTest

/// Preview-only view-only plan limits and historical routing/warnings presentation.
@MainActor final class CompanionAutoQuotaUITests: ReliableUITestCase {
    /// Every label and value in `container`, read in one query: asking each element took about 40 s a time on CI.
    private func descendantText(_ container: XCUIElement) throws -> String {
        func texts(_ element: any XCUIElementSnapshot) -> [String] {
            [element.label, element.value as? String ?? ""].filter { !$0.isEmpty } + element.children.flatMap(texts)
        }
        return try texts(container.snapshot()).joined(separator: " | ")
    }
    func testPlanLimitsFromSettingsGroupsMachinesAndKeepsUnknownHonest() throws {
        let app = launchApp(["--companion-preview", "--companion-preview-auto-quota"])
        let link = element(app, "settings-plan-limits")
        waitAndTap(app.buttons["Settings"], until: link)
        XCTAssertFalse(element(app, "helper-presets-preview-studio").exists, "Helper presets editor was removed from Settings")
        let weekly = element(app, "plan-limits-preview-studio-claude-code")
        waitAndTap(link, until: weekly)
        capture(app, "Plan limits by computer — weekly progress")
        let studioBar = weekly.descendants(matching: .any).matching(identifier: "quota-bar-weekly").firstMatch
        XCTAssertTrue(studioBar.waitForExistence(timeout: 5))
        XCTAssertEqual(studioBar.value as? String, "41% used")
        XCTAssertTrue(studioBar.label.contains("Weekly") && studioBar.label.contains("Resets"), studioBar.label)
        let studioText = try descendantText(weekly)
        XCTAssertTrue(studioText.contains("Claude Code") && studioText.contains("as of "), studioText)
        XCTAssertFalse(studioText.contains("Read at"), studioText)
        // Without the computer's `projections` (older computers), no rate line appears anywhere.
        XCTAssertFalse(studioText.contains("rate"), "No projection without the field: \(studioText)")
        let offline = element(app, "plan-limits-unavailable-preview-laptop")
        XCTAssertTrue(scrollUntilExists(offline, in: app) && scrollTo(offline, in: app))
        XCTAssertTrue(offline.label.contains("offline"))
        let work = element(app, "plan-limits-preview-work-claude-code")
        XCTAssertTrue(scrollUntilExists(work, in: app) && scrollTo(work, in: app))
        let workBar = work.descendants(matching: .any).matching(identifier: "quota-bar-weekly").firstMatch
        XCTAssertEqual(workBar.value as? String, "88% used")
        XCTAssertFalse(element(app, "plan-limits-error-preview-work").exists, "Older Desktop should fall back without an error")
        let workText = try descendantText(work)
        XCTAssertTrue(workText.contains("Limit getting low") && workText.contains("Resets"), workText)
        XCTAssertFalse(workText.contains("High use") || workText.contains("Almost all used"), workText)
        let unknown = element(app, "plan-limits-preview-work-codex-cli")
        XCTAssertTrue(scrollUntilExists(unknown, in: app) && scrollTo(unknown, in: app))
        let unknownText = try descendantText(unknown)
        XCTAssertTrue(unknownText.contains("Couldn’t check") && unknownText.contains("unknown"), unknownText)
        XCTAssertFalse(unknownText.contains("0% used"), unknownText)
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
        XCTAssertEqual(studioBar.value as? String, "41% used")
        XCTAssertTrue(studioBar.label.contains("Resets"), studioBar.label)
    }

    func testUsageProviderTabShowsHistoryAndScopedRolesForTheSelectedPeriod() {
        let app = launchApp(["--companion-preview", "--companion-preview-auto-quota"])
        let link = element(app, "settings-plan-limits")
        waitAndTap(app.buttons["Settings"], until: link)
        let codexTab = app.buttons["usage-tab-preview-studio-codex-cli"]
        waitAndTap(link, until: codexTab)
        let week = app.buttons["7 days"]
        XCTAssertTrue(week.waitForExistence(timeout: 5))
        week.tap()
        let chart = element(app, "usage-burn-summary")
        waitAndTap(codexTab, until: chart)
        XCTAssertTrue(chart.label.contains("readings") && chart.label.contains("% used"), chart.label)
        let tokens = element(app, "usage-tokens-preview-studio-codex-cli")
        XCTAssertTrue(scrollUntilExists(tokens, in: app) && scrollTo(tokens, in: app))
        let scoped = element(app, "usage-role-preview-studio-dispatcher")
        XCTAssertTrue(scrollUntilExists(scoped, in: app) && scrollTo(scoped, in: app))
        XCTAssertTrue(scoped.label.contains("15 turns"), scoped.label)
        XCTAssertFalse(element(app, "usage-role-preview-studio-helper").exists)
    }

    func testPlanLimitsIncludesGenericQuotaGroupsForCLIsWithoutPresets() throws {
        let app = launchApp(["--companion-preview", "--companion-preview-auto-quota", "--companion-preview-generic-quotas"])
        let link = element(app, "settings-plan-limits")
        waitAndTap(app.buttons["Settings"], until: link)
        let antigravity = element(app, "plan-limits-preview-studio-antigravity-cli")
        waitAndTap(link, until: antigravity)
        // Gemini leads with count-up usage. Other pool readings start collapsed.
        let collapsedText = try descendantText(antigravity)
        XCTAssertTrue(collapsedText.contains("Antigravity CLI"), "Known provider id must use display label: \(collapsedText)")
        XCTAssertTrue(collapsedText.contains("Read at ") && !collapsedText.contains("as of "), "Missing serverTime must render only Read at, never as of: \(collapsedText)")
        XCTAssertTrue(collapsedText.contains("Gemini Models") && collapsedText.contains("4% used") && collapsedText.contains("Resets"), collapsedText)
        XCTAssertFalse(collapsedText.contains("100% used"), "Secondary model pool readings should start collapsed")
        XCTAssertFalse(antigravity.descendants(matching: .any).matching(identifier: "quota-bar-weekly").firstMatch.exists, "Buckets take precedence over duplicate top-level weekly window")
        XCTAssertFalse(antigravity.descendants(matching: .any).matching(identifier: "quota-bar-fiveHour").firstMatch.exists, "Buckets take precedence over duplicate top-level 5-hour window")
        XCTAssertFalse(antigravity.descendants(matching: .any).matching(identifier: "quota-bar-other:0").firstMatch.exists, "Buckets take precedence over duplicate otherWindows")
        let toggle = antigravity.buttons["quota-other-groups-toggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        assertMinimumTarget(toggle, "Claude and GPT models", width: 0)
        toggle.tap()
        XCTAssertTrue(waitFor(antigravity, NSPredicate { _, _ in (try? self.descendantText(antigravity))?.contains("100% used") == true }, timeout: Self.pinnedReviewReadinessBudget))
        let expandedText = try descendantText(antigravity)
        for text in ["Claude and GPT models", "100% used (Limit reached)", "Gemini Models", "Weekly", "Daily", "Hourly", "4% used", "25% used", "unknown"] {
            XCTAssertTrue(expandedText.contains(text), "Plan limits must retain \(text): \(expandedText)")
        }
        let missing = element(app, "plan-limits-preview-studio-unknown-cli")
        XCTAssertTrue(scrollUntilExists(missing, in: app) && scrollTo(missing, in: app))
        let missingText = try descendantText(missing)
        XCTAssertTrue(missingText.contains("unknown"), missingText)
        XCTAssertFalse(missingText.contains("0%") || missingText.contains("100%"), missingText)
    }

    func testSmartRoutingShowsPresetsAndBenchmarkComparison() {
        for (name, arguments) in [
            ("light", ["--companion-preview-light"]),
            ("dark", ["--companion-preview-dark"]),
            ("ax-xxxl", ["--companion-preview-light", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]),
        ] {
            let app = launchApp(["--companion-preview", "--companion-preview-helper-presets"] + arguments, attempts: 1)
            waitAndTap(app.buttons["Settings"], until: app.buttons["settings-close"])
            let link = element(app, "settings-helper-presets")
            XCTAssertTrue(scrollUntilExists(link, in: app) && scrollTo(link, in: app))
            let easy = element(app, "helper-preset-codex-cli-easy")
            waitAndTap(link, until: app.navigationBars["Smart routing"])
            XCTAssertTrue(scrollUntilExists(easy, in: app))
            XCTAssertTrue(easy.label.contains("gpt-6-luna, low effort"), easy.label)
            capture(app, "Smart routing presets - \(name) (preview)")

            let summary = element(app, "helper-pareto-summary")
            XCTAssertTrue(scrollUntilExists(summary, in: app, maxSwipes: 24) && scrollTo(summary, in: app, maxSwipes: 24))
            XCTAssertTrue(summary.label.contains("Highest rubric score"), summary.label)
            capture(app, "Smart routing chart - \(name) (preview)")
            let toggle = element(app, "helper-pareto-data-toggle")
            XCTAssertTrue(scrollUntilExists(toggle, in: app, maxSwipes: 24) && scrollTo(toggle, in: app, maxSwipes: 24))
            let row = element(app, "helper-pareto-row-codex-cli|easy")
            toggle.tap()
            XCTAssertTrue(scrollUntilExists(row, in: app, maxSwipes: 24) && scrollTo(row, in: app, maxSwipes: 24))
            XCTAssertTrue(row.label.contains("Rubric score 4%") && row.label.contains("$0.02"), row.label)
            capture(app, "Smart routing data - \(name) (preview)")
            app.terminate()
        }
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

    /// Clubhouse #5044 projections, worded exactly as the computer's Settings › Usage, on the computer's clock.
    func testPlanLimitsShowTheComputersBurnRateProjections() {
        let appearances: [(String, [String])] = [
            ("plan-limits-projections-light", ["--companion-preview-light"]),
            ("plan-limits-projections-ax-xxxl", ["--companion-preview-light", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]),
        ]
        for (name, flags) in appearances {
            let app = launchApp(["--companion-preview", "--companion-preview-auto-quota", "--companion-preview-quota-projections"] + flags, attempts: 1)
            let link = element(app, "settings-plan-limits")
            waitAndTap(app.buttons["Settings"], until: app.navigationBars["Settings"])
            XCTAssertTrue(scrollUntilExists(link, in: app) && scrollTo(link, in: app), "Plan limits row must be reachable in Settings")
            let studio = element(app, "plan-limits-preview-studio-claude-code")
            // At accessibility sizes the period picker and provider tabs stack (#1515), so the machine's row
            // can start below the fold of the lazy List and isn't in the hierarchy until it is scrolled to.
            waitAndTap(link, until: app.navigationBars["Plan limits"])
            XCTAssertTrue(scrollUntilExists(studio, in: app), "\(name): the studio's Claude Code limits must be reachable")
            let weekly = studio.descendants(matching: .any).matching(identifier: "quota-bar-weekly").firstMatch
            XCTAssertTrue(weekly.waitForExistence(timeout: 5))
            XCTAssertEqual(weekly.value as? String, "41% used")
            XCTAssertTrue(weekly.label.hasSuffix(", At the last 2 hours’ rate, weekly limit reached ~2 days early, At the last 24 hours’ rate, projected ~88% used at reset"),
                          weekly.label)
            let fable = studio.descendants(matching: .any).matching(identifier: "quota-bar-model:Fable").firstMatch
            XCTAssertTrue(fable.waitForExistence(timeout: 5))
            XCTAssertTrue(fable.label.hasSuffix(", At the last 2 hours’ rate, Fable weekly limit reached about when it resets"), fable.label)
            XCTAssertFalse(fable.label.contains("24 hours"), "A projection whose newest reading is over 30 minutes old must not show: \(fable.label)")
            _ = scrollTo(weekly, in: app)
            capture(app, name)
            app.terminate()
        }
    }

    func testPlanLimitsAppearancesAndAccessibilityXXXL() {
        let appearances: [(String, [String])] = [
            ("plan-limits-light", ["--companion-preview-light"]),
            ("plan-limits-ax-xxxl", ["--companion-preview-light", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]),
        ]
        for (name, flags) in appearances {
            let app = launchApp(["--companion-preview", "--companion-preview-auto-quota", "--companion-preview-generic-quotas"] + flags, attempts: 1)
            let settingsNav = app.navigationBars["Settings"]
            waitAndTap(app.buttons["Settings"], until: settingsNav)
            let link = element(app, "settings-plan-limits")
            XCTAssertTrue(scrollUntilExists(link, in: app) && scrollTo(link, in: app), "Plan limits row must be reachable in Settings")
            let first = element(app, "plan-limits-preview-studio-antigravity-cli")
            waitAndTap(link, until: app.navigationBars["Plan limits"])
            XCTAssertTrue(scrollUntilExists(first, in: app), "\(name): the studio's first limits row must be reachable")
            capture(app, name)
            app.terminate()
        }
    }
}
