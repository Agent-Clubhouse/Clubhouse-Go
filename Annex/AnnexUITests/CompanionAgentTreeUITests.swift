import XCTest

@MainActor
final class CompanionAgentTreeUITests: ReliableUITestCase {
    private let arguments = ["--companion-preview", "--companion-preview-helper-tree"]
    private var completedMilestones: [String] = []
    private var phaseTimeline: [String] = []
    private var startedAt: TimeInterval = 0

    private func requireMilestones(_ milestones: [String], caseID: String = #function) {
        completedMilestones = []
        phaseTimeline = []
        startedAt = ProcessInfo.processInfo.systemUptime
        addTeardownBlock { @MainActor [self] in
            let attachment = XCTAttachment(string: phaseTimeline.joined(separator: "\n"))
            attachment.name = "AgentTree phase timeline"
            attachment.lifetime = .keepAlways
            add(attachment)
            XCTAssertEqual(completedMilestones, milestones, "\(caseID) must complete every behavior phase")
        }
    }

    private func phase(_ name: String) {
        let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
        let entry = "\(String(format: "%.3f", elapsed))s \(name)"
        phaseTimeline.append(entry)
        // stdout survives an allowance-killed runner that cannot finish its attachments.
        print("AGENT_TREE_PHASE \(entry)")
        XCTContext.runActivity(named: "AgentTree phase: \(name)") { _ in }
    }

    private func completeMilestone(_ phase: String) {
        completedMilestones.append(phase)
        self.phase("completed: \(phase)")
        XCTContext.runActivity(named: "AgentTree completed: \(phase)") { _ in }
    }

    func testNestedRowsCollapseRollupAndNeedsYouNavigation() {
        requireMilestones(["initial tree assertions", "Needs you navigation and return"])
        phase("initial launch")
        let app = launchApp(arguments, attempts: 1)
        phase("initial tree lookup and geometry")
        let parent = element(app, "helpers-toggle-preview-studio-cedar")
        let child = element(app, "helpers-toggle-preview-studio-river")
        let nested = element(app, "agent-preview-studio-juniper")
        XCTAssertTrue(scrollTo(parent, in: app))
        XCTAssertEqual(parent.value as? String, "Expanded")
        assertMinimumTarget(parent, "Parent row")
        let parentNameX = app.staticTexts["Cedar"].firstMatch.frame.minX
        XCTAssertTrue(scrollUntilExists(child, in: app), "An awake helper keeps sleeping Cedar out of the sleeping fold")
        XCTAssertTrue(scrollTo(nested, in: app), "Taller metadata rows may place the grandchild below the viewport")
        let permissionLabel = element(app, "agent-preview-studio-river").label
        XCTAssertTrue(permissionLabel.contains("Needs permission"), permissionLabel)
        XCTAssertFalse(permissionLabel.contains("Needs you, Needs permission"), permissionLabel)
        XCTAssertTrue(element(app, "agent-preview-studio-cedar").label.contains("Permissions: Auto"),
                      "VoiceOver retains access when it is different or the default is unknown")
        XCTAssertEqual(nested.value as? String, "Helper of River")
        XCTAssertGreaterThan(app.staticTexts["Juniper"].firstMatch.frame.minX, parentNameX)
        capture(app, "Home nested helpers expanded")
        phase("collapse and helper rollup")
        parent.tap()
        XCTAssertTrue(child.waitForNonExistence(timeout: 5))
        XCTAssertFalse(nested.exists)
        XCTAssertEqual(parent.value as? String, "Collapsed")
        let rollup = element(app, "agent-preview-studio-cedar").label
        XCTAssertTrue(app.staticTexts["Cedar"].firstMatch.exists, "The rollup leaves the agent name readable")
        XCTAssertTrue(rollup.contains("2 helpers") && rollup.localizedCaseInsensitiveContains("needs you"), rollup)
        capture(app, "Home collapsed parent with helper rollup")
        completeMilestone("initial tree assertions")

        // Needs you is a flat destination and still opens River while Cedar is folded.
        phase("Needs you row lookup and navigation")
        let river = element(app, "agent-preview-studio-river")
        let composer = element(app, "companion-composer")
        XCTAssertTrue(scrollTo(river, in: app, up: false))
        tapVisibleRow(river, in: app, until: composer)
        XCTAssertTrue(app.navigationBars["River"].exists)
        phase("return from River and verify disclosure")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(scrollTo(parent, in: app))
        XCTAssertEqual(parent.value as? String, "Collapsed", "Direct navigation preserves disclosure")
        completeMilestone("Needs you navigation and return")
    }

    // The preference relaunch alone took 90s on CI (#1482). Exercise the real restart independently
    // of geometry, screenshots and the round trip to River, with fresh preferences in each test.
    func testCollapsedHelpersAndExpandedQuietFoldSurviveRelaunch() {
        requireMilestones(["saved tree preferences", "persisted tree assertions"])
        phase("initial launch")
        let app = launchApp(arguments, attempts: 1)
        phase("collapse helpers and expand the quiet fold")
        let parent = element(app, "helpers-toggle-preview-studio-cedar")
        let child = element(app, "helpers-toggle-preview-studio-river")
        XCTAssertTrue(scrollTo(parent, in: app))
        XCTAssertEqual(parent.value as? String, "Expanded")
        parent.tap()
        XCTAssertEqual(parent.value as? String, "Collapsed")

        let quiet = element(app, "fold-quiet-preview-studio-clubhouse")
        let moss = element(app, "agent-preview-studio-moss")
        let quick = element(app, "finished-preview-studio-clubhouse-quick-willow")
        XCTAssertTrue(scrollTo(quiet, in: app))
        XCTAssertEqual(quiet.value as? String, "Collapsed")
        tapToExpand(quiet)
        XCTAssertTrue(scrollTo(moss, in: app))
        XCTAssertTrue(scrollTo(quick, in: app))
        completeMilestone("saved tree preferences")
        phase("terminate before preference relaunch")
        app.terminate()
        app.launchArguments = arguments + ["--ui-testing-fast", "--companion-preview-keep-preferences"]
        phase("preference relaunch")
        app.launch()
        phase("persisted tree lookup")
        XCTAssertTrue(scrollTo(parent, in: app))
        XCTAssertEqual(parent.value as? String, "Collapsed")
        XCTAssertFalse(child.exists)
        XCTAssertTrue(scrollUntilExists(moss, in: app))
        XCTAssertTrue(scrollUntilExists(quick, in: app))
        completeMilestone("persisted tree assertions")
    }

    func testProjectUsesSameTreeAndCrossProjectCaption() {
        requireMilestones(["project tree assertions", "shared disclosure and cross-project caption"])
        phase("initial launch")
        let app = launchApp(arguments, attempts: 1)
        phase("project navigation and tree lookup")
        let project = element(app, "open-project-preview-studio-clubhouse")
        let toggle = element(app, "helpers-toggle-preview-studio-cedar")
        XCTAssertTrue(scrollUntilExists(project, in: app) && scrollTo(project, in: app))
        waitAndTap(project, until: element(app, "project-new-agent"))
        XCTAssertTrue(scrollUntilExists(toggle, in: app) && scrollTo(toggle, in: app))
        XCTAssertTrue(element(app, "agent-preview-studio-juniper").exists)
        capture(app, "Project nested helpers expanded")
        toggle.tap()
        XCTAssertTrue(element(app, "helpers-toggle-preview-studio-river").waitForNonExistence(timeout: 5))
        XCTAssertTrue(element(app, "agent-preview-studio-cedar").label.contains("2 helpers"))
        completeMilestone("project tree assertions")
        phase("return home and verify shared disclosure")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertEqual(toggle.value as? String, "Collapsed", "Home and project share disclosure")
        selectCompanionRootTab("Search", in: app)
        phase("cross-project helper lookup")
        let maple = element(app, "agent-preview-studio-maple")
        XCTAssertTrue(scrollUntilExists(maple, in: app) && scrollTo(maple, in: app))
        XCTAssertTrue(maple.label.contains("Helper of Cedar in Clubhouse"), maple.label)
        completeMilestone("shared disclosure and cross-project caption")
    }
}
