import XCTest
import UIKit

/// Clubhouse Go against a real Clubhouse desktop: `scripts/e2e-live.sh` (nightly in `.github/workflows/e2e-nightly.yml`).
///
/// The script launches the desktop as an isolated fixture (loopback-only, ephemeral Annex, a disposable profile) with
/// its scripted fake Claude CLI, so every reply is deterministic and no model is called. The fixture has one git
/// project with two sleeping chat agents, Echo (project folder) and Builder (own worktree). Each test launches the app
/// with a fresh one-use invitation from the fixture, which pairs it for that session only.
///
/// The fake CLI's scripted turns: `hello` streams "Hello"; `tool` asks to run `ls` and replies `allowed:…` or
/// `denied:…`; `ask` asks "Which DB?"; a message with images replies
/// `echo:<text>|…|images:<n>:<types>`.
///
/// Tests share the desktop and run in order (`test0…` before `test1…`), but each one copes with what an earlier one
/// left, so a retry or `--only` run still works.
@MainActor
final class CompanionLiveE2ETests: ReliableUITestCase {
    private var env: [String: String] { ProcessInfo.processInfo.environment }
    private var echoID: String { env["CLUBHOUSE_E2E_ECHO_AGENT"] ?? "" }
    private var builderID: String { env["CLUBHOUSE_E2E_BUILDER_AGENT"] ?? "" }
    private var projectName: String { env["CLUBHOUSE_E2E_PROJECT"] ?? "Phone Fixture" }

    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(env["CLUBHOUSE_RUN_LIVE_E2E"] == "1" && env["CLUBHOUSE_E2E_FIXTURE_DIR"] != nil,
                          "Run through scripts/e2e-live.sh, which launches the desktop fixture")
        // Also run before retries/--only: a failed test may have left the Dispatcher on.
        try resetDispatcherGates()
    }

    override func tearDownWithError() throws {
        try super.tearDownWithError()
        guard env["CLUBHOUSE_RUN_LIVE_E2E"] == "1",
              env["CLUBHOUSE_E2E_FIXTURE_DIR"] != nil else { return }
        // XCTest runs teardown after an assertion/budget failure; body-local cleanup is not sufficient.
        try resetDispatcherGates()
    }

    private func resetDispatcherGates() throws {
        let state = try XCTUnwrap(try dispatcherFixture("resetGates") as? [String: Any])
        // The Clubhouse MCP always runs and the Dispatcher flag graduated (Clubhouse #2901): only its switch gates it.
        XCTAssertEqual(state["dispatcherFlag"] as? Bool, true)
        XCTAssertEqual(state["dispatcherEnabled"] as? Bool, false)
    }

    // MARK: - Helpers

    /// Launches the app paired, in memory, with the fixture desktop, and waits for its project.
    private func launchPaired(_ extra: [String] = [], allowance: TimeInterval = 300,
                              file: StaticString = #filePath, line: UInt = #line) throws -> XCUIApplication {
        var pairingExpiresAt = Date.distantPast
        func checkPairingExpiry() throws {
            guard Date() < pairingExpiresAt else {
                throw NSError(domain: "LiveE2EFixture", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Fixture pairing PIN expired before its project appeared; request a fresh invitation and retry the launch."
                ])
            }
        }
        let launched = try launchApp(extra, allowance: allowance, file: file, line: line) {
            let prepared = try XCTUnwrap(try self.dispatcherFixture("preparePairing", file: file, line: line) as? [String: Any])
            let expiresAt = try XCTUnwrap(prepared["expiresAt"] as? Double)
            pairingExpiresAt = Date(timeIntervalSince1970: expiresAt / 1000)
            try checkPairingExpiry()
            let dir = URL(fileURLWithPath: try XCTUnwrap(self.env["CLUBHOUSE_E2E_FIXTURE_DIR"]))
            let invitation = try String(contentsOf: dir.appending(path: "invitation.json"), encoding: .utf8)
            return ["CLUBHOUSE_COMPANION_TEST_INVITATION": invitation, "CLUBHOUSE_E2E_CONNECTION_TRACE": "1"]
        }
        try checkPairingExpiry()
        // Home coverage is explicit, independent of the last tab restored on launch.
        let home = launched.tabBars.buttons["Home"]
        let homeAppeared = home.waitForExistence(timeout: min(30, max(0, pairingExpiresAt.timeIntervalSinceNow)))
        if !homeAppeared { try checkPairingExpiry() }
        XCTAssertTrue(homeAppeared, file: file, line: line)
        home.tap()
        // An inactive project folds into the idle section.
        let listed = any(launched).matching(NSPredicate(format: "(identifier BEGINSWITH 'open-project-' AND label == %@) OR identifier == 'idle-projects-fold'",
                                                        "Open \(projectName)")).firstMatch
        let projectAppeared = listed.waitForExistence(timeout: min(60, max(0, pairingExpiresAt.timeIntervalSinceNow)))
        if !projectAppeared { try checkPairingExpiry() }
        XCTAssertTrue(projectAppeared,
                      "Pairing with the fixture desktop must list its project", file: file, line: line)
        return launched
    }

    private func any(_ app: XCUIApplication) -> XCUIElementQuery { app.descendants(matching: .any) }
    private func element(_ app: XCUIApplication, _ identifier: String) -> XCUIElement { any(app).matching(identifier: identifier).firstMatch }
    private func projectHeader(_ app: XCUIApplication) -> XCUIElement {
        any(app).matching(NSPredicate(format: "identifier BEGINSWITH 'open-project-' AND label == %@", "Open \(projectName)")).firstMatch
    }
    private func openProjectMenu(_ app: XCUIApplication, until item: XCUIElement,
                                 file: StaticString = #filePath, line: UInt = #line) {
        revealProject(app, file: file, line: line)
        let header = projectHeader(app)
        XCTAssertTrue(scrollTo(header, in: app, file: file, line: line), file: file, line: line)
        longPressUntilMenu(header, shows: item, attempts: 1, "The project header offers its actions", file: file, line: line)
    }
    private func agentRow(_ app: XCUIApplication, _ agentID: String) -> XCUIElement {
        any(app).matching(NSPredicate(format: "identifier BEGINSWITH 'agent-' AND identifier ENDSWITH %@", "-\(agentID)")).firstMatch
    }
    private func text(_ app: XCUIApplication, beginsWith prefix: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
    }
    private func composer(_ app: XCUIApplication) -> XCUIElement { element(app, "companion-composer") }

    private func screenshot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// SwiftUI may call an offscreen caption hittable. Drag inside the transcript, above the composer dock.
    private func bringRoutedCaptionIntoView(_ caption: XCUIElement, in app: XCUIApplication) {
        let height = app.windows.firstMatch.frame.height
        let top = max(app.navigationBars.firstMatch.frame.maxY + 64, height * 0.20)
        let bottom = composer(app).frame.minY - 72 // Stay above the model/level controls and composer dock.
        for _ in 0..<20 {
            checkTimeLeft("bringing a routed caption into view")
            if caption.exists && caption.frame.minY > top && caption.frame.maxY < bottom { return }
            let older = caption.exists && caption.frame.minY <= top
            let high = (top + (bottom - top) * 0.25) / height
            let low = (top + (bottom - top) * 0.75) / height
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: older ? high : low))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: older ? low : high))
            start.press(forDuration: 0.05, thenDragTo: end)
        }
        XCTFail("Routed caption must be inside the transcript: \(caption.frame)")
    }

    /// Opens Home's idle section if an earlier test left the project inactive.
    private func revealProject(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let idle = element(app, "idle-projects-fold")
        if !projectHeader(app).exists && idle.exists { tapToExpand(idle, file: file, line: line) }
        XCTAssertTrue(projectHeader(app).waitForExistence(timeout: 10), "The project must be on Home", file: file, line: line)
    }

    /// Shows an agent's row on Home, opening its parent's helper disclosure or the sleeping fold.
    private func revealAgent(_ app: XCUIApplication, _ agentID: String, parentID: String? = nil,
                             file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        revealProject(app, file: file, line: line)
        if let parentID {
            _ = revealAgent(app, parentID, file: file, line: line)
            let disclosure = any(app).matching(NSPredicate(format: "identifier BEGINSWITH 'helpers-toggle-' AND identifier ENDSWITH %@", "-\(parentID)")).firstMatch
            XCTAssertTrue(disclosure.waitForExistence(timeout: 15), "A parent with a real helper has a disclosure", file: file, line: line)
            XCTAssertTrue(scrollTo(disclosure, in: app, file: file, line: line), file: file, line: line)
            tapToExpand(disclosure, file: file, line: line)
        }
        let row = agentRow(app, agentID)
        if row.waitForExistence(timeout: 3) { scrollTo(row, in: app, file: file, line: line); return row }
        let fold = any(app).matching(NSPredicate(format: "identifier BEGINSWITH 'fold-quiet-'")).firstMatch
        XCTAssertTrue(fold.waitForExistence(timeout: 10), "The agent must be on Home or in the sleeping fold", file: file, line: line)
        expandFold(fold, revealing: row, in: app, file: file, line: line)
        XCTAssertTrue(row.waitForExistence(timeout: 10), "The agent's row must show", file: file, line: line)
        return row
    }

    /// Opens an agent's chat from Home and wakes it with a new session if it sleeps, so the composer can send.
    private func openAwakeChat(_ app: XCUIApplication, _ agentID: String, file: StaticString = #filePath, line: UInt = #line) {
        let row = revealAgent(app, agentID, file: file, line: line)
        let composer = composer(app)
        waitAndTap(row, until: composer, timeout: 15, "Selecting the agent must open its chat", file: file, line: line)
        let fresh = app.buttons["companion-wake-newSession"], wake = app.buttons["companion-wake"]
        let controls = app.buttons["companion-level-menu"], recovery = app.buttons["companion-recovery-details"]
        // The composer shell appears before history gives a sleeping agent its Wake capability.
        let ready = waitFor(app, NSPredicate { _, _ in
            !recovery.exists && ((fresh.exists && fresh.isEnabled) || (wake.exists && wake.isEnabled)
                                || (controls.exists && controls.isEnabled))
        }, timeout: 30)
        if !ready { captureChatReadiness(app, file: file, line: line) }
        XCTAssertTrue(ready, "Initial history must settle into an enabled Wake or live chat control", file: file, line: line)
        if fresh.exists { fresh.tap() } else if wake.exists { wake.tap() }
        let awake = waitFor(app, NSPredicate { _, _ in
            !fresh.exists && !wake.exists && !recovery.exists && controls.exists && controls.isEnabled
        }, timeout: 30)
        if !awake { captureChatReadiness(app, file: file, line: line) }
        XCTAssertTrue(awake,
                      "The desktop must wake the agent", file: file, line: line)
        // A request an earlier, failed attempt left waiting would hold the next turn.
        let leftover = app.buttons["Deny"]
        if leftover.waitForExistence(timeout: 3) { leftover.tap(); _ = leftover.waitForNonExistence(timeout: 15) }
    }

    /// Types into the composer and sends once the desktop says the agent can take a message.
    private func send(_ app: XCUIApplication, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        let composer = composer(app)
        XCTAssertTrue(composer.waitForExistence(timeout: 15), file: file, line: line)
        composer.tap()
        let before = composer.value as? String ?? ""
        let expected = before == composer.placeholderValue ? message : before + message
        composer.typeText(message)
        let send = app.buttons["companion-send"]
        // Draft commitment and command readiness share the existing Send budget; neither retries the input.
        let enabled = waitFor(app, NSPredicate { _, _ in
            composer.value as? String == expected && send.isEnabled
        }, timeout: 30)
        if !enabled { captureChatReadiness(app, file: file, line: line) }
        XCTAssertEqual(composer.value as? String, expected, "The typed draft must be committed before Send", file: file, line: line)
        XCTAssertTrue(enabled, "Send must enable for a live agent", file: file, line: line)
        send.tap()
    }

    private func captureChatReadiness(_ app: XCUIApplication, file: StaticString, line: UInt) {
        func state(_ identifier: String) -> String {
            let control = element(app, identifier)
            return "exists=\(control.exists), enabled=\(control.exists && control.isEnabled)"
        }
        let attachment = XCTAttachment(string: """
            capturedAt=\(Date().timeIntervalSince1970)
            app.state=\(String(describing: app.state))
            draftLength=\((composer(app).value as? String)?.utf16.count ?? 0)
            Send: \(state("companion-send"))
            Wake: \(state("companion-wake"))
            NewSession: \(state("companion-wake-newSession"))
            LiveControls: \(state("companion-level-menu"))
            Recovery: \(state("companion-recovery-details"))
            PendingDecision: \(state("companion-pinned-decision"))
            """)
        attachment.name = "Chat readiness evidence"
        attachment.lifetime = .keepAlways
        add(attachment)
        do {
            let evidence = try dispatcherFixture("historyEvidence", file: file, line: line)
            let data = try JSONSerialization.data(withJSONObject: evidence, options: [.sortedKeys])
            let fixture = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
            fixture.name = "Fixture chat-history requests and responses (opaque IDs)"
            fixture.lifetime = .keepAlways
            add(fixture)
        } catch {
            XCTFail("Could not capture fixture history evidence: \(error)", file: file, line: line)
        }
    }

    /// Clears from the end, verifies emptiness, then types the replacement.
    private func replaceText(_ app: XCUIApplication, in field: XCUIElement, with text: String,
                             file: StaticString = #filePath, line: UInt = #line) {
        field.tap()
        let placeholder = field.placeholderValue
        let raw = field.value as? String
        let old = raw == placeholder ? "" : (raw ?? "")
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).tap()
        if !old.isEmpty {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: old.count))
        }
        guard waitFor(field, NSPredicate(format: "value == '' OR value == nil OR value == %@", placeholder ?? ""), timeout: 5) else {
            XCTFail("The field must be empty before typing a replacement; found \(String(describing: field.value))",
                    file: file, line: line)
            return
        }
        field.typeText(text)
    }

    /// Waits until `query` has more than `count` matches.
    private func waitForMore(_ query: XCUIElementQuery, than count: Int, timeout: TimeInterval = 30) -> Bool {
        query.element(boundBy: count).waitForExistence(timeout: timeout)
    }

    // #522 keeps keyboard-up decisions in Review; opening it does not answer the request.
    private func approvalReview(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let review = app.buttons["companion-review-approval"]
        XCTAssertTrue(review.waitForExistence(timeout: 30), "The fresh permission request must arrive", file: file, line: line)
        let sheet = app.scrollViews["companion-approval-review-scroll"]
        waitAndTap(review, until: sheet, timeout: 10, attempts: 1, file: file, line: line)
        return sheet
    }

    private func closeApprovalReview(_ app: XCUIApplication, resolution: String,
                                     file: StaticString = #filePath, line: UInt = #line) {
        let title = app.scrollViews["companion-approval-review-scroll"].staticTexts["companion-approval-title"]
        XCTAssertTrue(waitFor(title, NSPredicate(format: "label == %@", resolution), timeout: 30),
                      "The review must acknowledge the decision before closing", file: file, line: line)
        let close = app.buttons["companion-approval-review-close"]
        waitAndTap(close, untilGone: close, attempts: 1, file: file, line: line)
    }

    private func answerSQLiteQuestion(_ app: XCUIApplication) {
        // #448 names the same read-only-to-actionable transition Answer. Static migration; live fixture not run here.
        let review = app.buttons["companion-decision-answer"]
        XCTAssertTrue(review.waitForExistence(timeout: 30), "The structured question must arrive")
        let sheet = app.scrollViews["companion-approval-review-scroll"]
        waitAndTap(review, until: sheet, timeout: 30, attempts: 1)
        let sqlite = sheet.buttons["SQLite"]
        XCTAssertTrue(sqlite.waitForExistence(timeout: 30), "Review offers the structured SQLite choice")
        XCTAssertTrue(scrollTo(sqlite, in: app, maxSwipes: 3))
        sqlite.tap()
        let answers = sheet.buttons["Send answers"]
        XCTAssertTrue(scrollTo(answers, in: app, maxSwipes: 3))
        XCTAssertTrue(answers.isEnabled, "The selected structured answer can be sent")
        answers.tap()
        XCTAssertTrue(sheet.staticTexts["Answered"].waitForExistence(timeout: 30), "The review acknowledges the answer")
        let close = app.buttons["companion-approval-review-close"]
        waitAndTap(close, untilGone: close, attempts: 1)
    }

    private func backToHome(_ app: XCUIApplication) {
        let home = app.tabBars.buttons["Home"]
        if home.exists && home.isHittable { home.tap() }
        let newAgent = app.navigationBars.buttons["New agent"]
        for _ in 0..<4 where !newAgent.exists {
            let back = app.navigationBars.buttons.element(boundBy: 0)
            guard back.exists else { break }
            back.tap()
            _ = newAgent.waitForExistence(timeout: 3)
        }
    }

    /// Requests desktop actions through the owned fixture. Replies carry an id so a stale reply cannot pass a retry.
    @discardableResult
    private func dispatcherFixture(_ op: String, _ fields: [String: Any] = [:],
                                   file: StaticString = #filePath, line: UInt = #line) throws -> Any {
        let dir = URL(fileURLWithPath: try XCTUnwrap(env["CLUBHOUSE_E2E_FIXTURE_DIR"]))
        let id = UUID().uuidString
        var request = fields
        request["op"] = op; request["id"] = id
        try JSONSerialization.data(withJSONObject: request).write(to: dir.appending(path: "dispatcher-request.json"), options: .atomic)
        let done = dir.appending(path: "dispatcher-done.json")
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline {
            if let data = try? Data(contentsOf: done), let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any], reply["id"] as? String == id {
                if op == "phoneDisconnected", let diagnostic = try? String(contentsOf: dir.appending(path: "phone-disconnect.json"), encoding: .utf8) {
                    let attachment = XCTAttachment(string: diagnostic)
                    attachment.name = "Fixture socket-disconnect evidence (opaque peer IDs)"
                    attachment.lifetime = .keepAlways
                    add(attachment)
                }
                XCTAssertNil(reply["error"], "Fixture \(op): \(reply["error"] ?? "")", file: file, line: line)
                let result = reply["result"] ?? NSNull()
                if op == "command", let response = result as? [String: Any],
                   let status = response["status"] as? Int, status >= 400 {
                    // Preserve refusal evidence for every update path without attaching the response body,
                    // agent identity, command fields or desktop-provided prose. Unknown codes stay redacted.
                    let body = response["body"] as? [String: Any]
                    let error = body?["error"] as? [String: Any]
                    let rawCode = error?["code"] as? String ?? body?["code"] as? String
                    let knownCodes: Set<String> = ["dispatcher_off", "dispatcher_locked", "managed_agent",
                        "orchestration_has_helpers", "orchestration_refused", "agent_not_found", "agent_running",
                        "agent_creating", "invalid_command", "not_found", "authorization_revoked", "too_large"]
                    let code = rawCode.flatMap { knownCodes.contains($0) ? $0 : nil } ?? "unknown"
                    let attachment = XCTAttachment(string: "HTTP \(status); errorCode=\(code)")
                    attachment.name = "Mobile command refusal (code only)"
                    attachment.lifetime = .keepAlways
                    add(attachment)
                }
                return result
            }
            sleep(1)
        }
        XCTFail("Fixture \(op) did not answer", file: file, line: line)
        return NSNull()
    }

    private func dispatcherRow(_ app: XCUIApplication) -> XCUIElement {
        any(app).matching(NSPredicate(format: "identifier BEGINSWITH 'dispatcher-row-' AND NOT identifier BEGINSWITH 'dispatcher-row-pending-'")).firstMatch
    }

    private func dispatcherSwitch(_ app: XCUIApplication) -> XCUIElement {
        app.switches.matching(NSPredicate(format: "identifier BEGINSWITH 'dispatcher-enabled-'")).firstMatch
    }

    private func openDispatcherSettings(_ app: XCUIApplication) {
        let settings = app.buttons["Agent settings"]
        waitAndTap(app.navigationBars.buttons["Conversation actions"], until: settings, timeout: 10)
        waitAndTap(settings, until: element(app, "agent-settings-summary"), timeout: 15)
        XCTAssertTrue(scrollUntilExists(element(app, "dispatcher-behavior-standard"), in: app, maxSwipes: 8),
                      "Settings > Dispatcher loads its Behavior section")
    }

    private func dispatcherChatID() throws -> String {
        // The desktop IPC state's agentId is the hidden worker; mobile routes take the chat's id (#3036).
        let response = try XCTUnwrap(try dispatcherFixture("dispatcherSettings") as? [String: Any])
        XCTAssertEqual(response["status"] as? Int, 200)
        let body = try XCTUnwrap(response["body"] as? [String: Any])
        return try XCTUnwrap(body["agentId"] as? String)
    }

    /// Toggle once and wait for the authoritative setting, without retrying the gesture.
    private func setSwitch(_ control: XCUIElement, on: Bool, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(scrollUntilExists(control, in: app, maxSwipes: 8, file: file, line: line), file: file, line: line)
        // A Form can expose an offscreen switch as hittable. Coordinate taps do not scroll it into view.
        let window = app.windows.firstMatch
        let top = app.navigationBars.firstMatch.frame.maxY + 12
        let bottom = window.frame.maxY - 60
        for _ in 0..<10 {
            checkTimeLeft("bringing the settings switch inside the sheet", file: file, line: line)
            let frame = control.frame
            if frame.minY >= top && frame.maxY <= bottom { break }
            let above = frame.minY < top
            let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: above ? 0.4 : 0.7))
            let end = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: above ? 0.7 : 0.4))
            start.press(forDuration: 0.05, thenDragTo: end)
        }
        XCTAssertGreaterThanOrEqual(control.frame.minY, top, file: file, line: line)
        XCTAssertLessThanOrEqual(control.frame.maxY, bottom, file: file, line: line)
        XCTAssertTrue(control.isHittable, file: file, line: line)
        XCTAssertTrue(control.wait(for: \.isEnabled, toEqual: true, timeout: 20), file: file, line: line)
        if (control.value as? String == "1") != on {
            control.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        }
        XCTAssertTrue(waitFor(control, NSPredicate(format: "value == %@", on ? "1" : "0"), timeout: 30), file: file, line: line)
    }

    // MARK: - Tests

    /// Pairing, the catalog with the desktop's status words, and a foreground reconnect.
    func test1PairingCatalogAndReconnect() throws {
        let app = try launchPaired()
        let builder = revealAgent(app, builderID)
        XCTAssertTrue(builder.label.contains("Builder"), builder.label)
        XCTAssertTrue(agentRow(app, echoID).exists, "Both fixture agents are listed")
        screenshot(app, "Home paired with the fixture desktop")

        openAwakeChat(app, echoID)
        send(app, "hello")
        XCTAssertTrue(app.staticTexts["Hello"].waitForExistence(timeout: 30), "The desktop must stream the CLI's reply")
        backToHome(app)
        let echo = revealAgent(app, echoID)
        let done = NSPredicate(format: "label CONTAINS 'Done'")
        XCTAssertTrue(waitFor(echo, done, timeout: 30), "An awake agent between turns reads Done, as on the desktop: \(echo.label)")
        XCTAssertTrue(builder.label.contains("Sleeping") || !builder.exists, "Builder still sleeps: \(builder.label)")

        XCUIDevice.shared.press(.home)
        sleep(2)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30))
        openAwakeChat(app, echoID)
        // The fake's replies reuse message ids, so count a fresh approval round trip instead of a second "Hello".
        let denials = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'denied:'"))
        let before = denials.count
        send(app, "tool")
        let deny = approvalReview(app).buttons["Deny"]
        XCTAssertTrue(deny.waitForExistence(timeout: 30), "Coming back to the foreground must reconnect and stream a new request")
        deny.tap()
        closeApprovalReview(app, resolution: "Denied")
        XCTAssertTrue(waitForMore(denials, than: before), "The answer must reach the desktop after the reconnect")
        screenshot(app, "Chat after a foreground reconnect")
    }

    /// Chat streaming, then approvals: Deny, Allow, Always allow, and a structured question.
    func test2ChatStreamApprovalsAndQuestion() throws {
        let app = try launchPaired()
        openAwakeChat(app, echoID)
        send(app, "hello")
        XCTAssertTrue(app.staticTexts["Hello"].waitForExistence(timeout: 30), "The streamed reply must arrive")

        let denials = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'denied:'"))
        let allowed = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'allowed:'"))
        let rules = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'allowed:' AND label CONTAINS 'addRules'"))
        var before = denials.count
        send(app, "tool")
        let deny = approvalReview(app).buttons["Deny"]
        XCTAssertTrue(deny.waitForExistence(timeout: 30), "The desktop's permission request must show")
        screenshot(app, "Live approval")
        deny.tap()
        closeApprovalReview(app, resolution: "Denied")
        XCTAssertTrue(waitForMore(denials, than: before), "Deny must reach the CLI")

        before = allowed.count
        let rulesBefore = rules.count
        send(app, "tool")
        let allow = approvalReview(app).buttons["Allow"]
        XCTAssertTrue(allow.waitForExistence(timeout: 30), "Allow is offered")
        allow.tap()
        closeApprovalReview(app, resolution: "Allowed")
        XCTAssertTrue(waitForMore(allowed, than: before), "Allow must reach the CLI")
        XCTAssertEqual(rules.count, rulesBefore, "Allow once adds no rule")

        send(app, "tool")
        // #392 moved persistent decisions out of transcript cards into Review request.
        let review = app.buttons["companion-decision-show-in-chat"]
        let always = app.buttons["companion-approval-option-allow_always"]
        XCTAssertTrue(review.waitForExistence(timeout: 30), "The fresh permission request must arrive before opening its review")
        openPinnedDecisionReview(in: app, until: app.scrollViews["companion-approval-review-scroll"])
        XCTAssertTrue(always.waitForExistence(timeout: 30), "Allow and don't ask again is offered for the CLI's suggested rule")
        scrollTo(always, in: app, maxSwipes: 3)
        always.tap()
        // The phone may confirm a persistent rule first.
        let confirm = app.buttons.matching(NSPredicate(format: "(label == 'Always allow' OR label BEGINSWITH 'Allow and don') AND NOT (identifier BEGINSWITH 'companion-approval-option')")).firstMatch
        if confirm.waitForExistence(timeout: 5) { confirm.tap() }
        let reviewTitle = app.scrollViews["companion-approval-review-scroll"].staticTexts["companion-approval-title"]
        XCTAssertTrue(waitFor(reviewTitle, NSPredicate(format: "label == 'Allowed'"), timeout: 30),
                      "The review must acknowledge the persistent decision before closing")
        let closeReview = app.buttons["companion-approval-review-close"]
        waitAndTap(closeReview, untilGone: closeReview)
        XCTAssertTrue(waitForMore(rules, than: rulesBefore), "Always allow must send the rule to the CLI")
        screenshot(app, "Always allow reached the CLI")

        send(app, "ask")
        answerSQLiteQuestion(app)
        let answered = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'answers:' AND label CONTAINS 'SQLite'")).firstMatch
        XCTAssertTrue(answered.waitForExistence(timeout: 30), "The answer must reach the CLI")
    }

    /// An image picked on the phone is uploaded, attached to the message, and reaches the CLI.
    func test3ImageUploadReachesTheCLI() throws {
        let app = try launchPaired(["--companion-sample-images"])
        openAwakeChat(app, echoID)
        let attach = app.buttons["companion-attach"]
        XCTAssertTrue(attach.waitForExistence(timeout: 15), "The desktop advertises image attachments")
        XCTAssertTrue(attach.wait(for: \.isEnabled, toEqual: true, timeout: 30))
        attach.tap()
        XCTAssertTrue(app.images.matching(identifier: "companion-attachment-thumbnail").firstMatch.waitForExistence(timeout: 10))
        send(app, "picture")
        let echoed = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'echo:picture' AND label CONTAINS 'images:1:image/png'")).firstMatch
        XCTAssertTrue(echoed.waitForExistence(timeout: 30), "The CLI must receive the uploaded image")
        XCTAssertTrue(app.buttons.matching(identifier: "companion-message-image").firstMatch.exists, "The sent message shows its image")
        screenshot(app, "Image upload echoed by the CLI")
    }

    /// The composer's model and level menus switch the live session.
    func test4ModelAndLevelSwitch() throws {
        let app = try launchPaired()
        openAwakeChat(app, echoID)
        send(app, "hello")
        XCTAssertTrue(app.staticTexts["Hello"].waitForExistence(timeout: 30), "A first turn reports the session's model")

        let controls = element(app, "companion-level-menu")
        XCTAssertTrue(controls.waitForExistence(timeout: 15), "The desktop offers chat controls")
        let model = element(app, "companion-model-menu")
        waitAndTap(controls, until: model, timeout: 15, "The desktop offers model switching")
        let haiku = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Haiku'")).firstMatch
        waitAndTap(model, until: haiku, timeout: 10, "The session's models are offered")
        haiku.tap()
        XCTAssertTrue(waitFor(controls, NSPredicate(format: "label CONTAINS 'Model: Haiku'"), timeout: 30), "Chat controls show the new model: \(controls.label)")
        XCTAssertEqual(controls.value as? String, "Default effort", "The model's default effort remains in the accessibility value")

        let level = element(app, "companion-permissions-menu")
        waitAndTap(controls, until: level, timeout: 10, "The desktop offers level switching")
        let plan = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Plan'")).firstMatch
        waitAndTap(level, until: plan, timeout: 10, "The live levels are offered")
        plan.tap()
        let header = element(app, "companion-chat-header")
        XCTAssertTrue(waitFor(header, NSPredicate(format: "label CONTAINS 'Plan'"), timeout: 30), "The header shows the new level: \(header.label)")
        screenshot(app, "Model and level switched")

        // Back to Ask first, so later tests still get permission prompts.
        let ask = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Ask first'")).firstMatch
        waitAndTap(controls, until: level, timeout: 10)
        waitAndTap(level, until: ask, timeout: 10)
        ask.tap()
        XCTAssertTrue(waitFor(header, NSPredicate(format: "label CONTAINS 'Ask first'"), timeout: 30))
    }

    /// New agent creates a durable agent on the desktop, and its settings change there.
    func test5CreateDurableAgentAndSettings() throws {
        let app = try launchPaired()
        let name = "phone-\(Int(Date().timeIntervalSince1970) % 100000)"
        let newAgent = app.navigationBars.buttons["New agent"]
        let nameField = element(app, "new-agent-name")
        waitAndTap(newAgent, until: nameField, timeout: 15, "The desktop's create options must load")
        replaceText(app, in: nameField, with: name)
        let keyboard = app.keyboards.firstMatch
        let submit = keyboard.buttons["Return"]
        XCTAssertTrue(submit.exists, "The name field offers the keyboard's Return key")
        submit.tap()
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5), "Finish editing the name before opening form options")
        XCTAssertTrue(app.navigationBars["New agent"].exists, "Submitting the name keeps the new-agent sheet open")
        // #466 defaults to templates; this case exercises plain durable/worktree settings.
        let managed = app.switches["new-agent-managed"]
        XCTAssertTrue(scrollTo(managed, in: app, maxSwipes: 4), "The desktop offers the managed/plain creation choice")
        setSwitch(managed, on: false, in: app)
        let workspace = app.buttons["new-agent-workspace-tools"]
        XCTAssertTrue(scrollTo(workspace, in: app, maxSwipes: 4))
        workspace.tap()
        let worktree = app.switches["new-agent-worktree"]
        if scrollUntilExists(worktree, in: app, maxSwipes: 4, wait: 0.5), worktree.value as? String == "1" {
            scrollTo(worktree, in: app)
            worktree.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        }
        app.navigationBars["Workspace and tools"].buttons.firstMatch.tap()
        let create = app.buttons["new-agent-create"]
        XCTAssertTrue(create.wait(for: \.isEnabled, toEqual: true, timeout: 10))
        create.tap()
        let created = element(app, "companion-created-agent")
        XCTAssertTrue(created.waitForExistence(timeout: 30), "The desktop must create the agent")
        screenshot(app, "Durable agent created on the desktop")
        let sheet = app.navigationBars["New agent"]
        for close in [app.buttons["Done"], sheet.buttons["Cancel"]] where sheet.exists && close.exists { close.tap() }
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 10), "The New agent sheet closes")
        backToHome(app)
        revealProject(app)

        // The desktop's snapshot lists it, asleep; its settings open from the row and change on the desktop.
        func row(_ label: String) -> XCUIElement {
            any(app).matching(NSPredicate(format: "identifier BEGINSWITH 'agent-' AND label BEGINSWITH %@", "\(label),")).firstMatch
        }
        let fold = any(app).matching(NSPredicate(format: "identifier BEGINSWITH 'fold-quiet-'")).firstMatch
        XCTAssertTrue(fold.waitForExistence(timeout: 20))
        expandFold(fold, revealing: row(name), in: app)
        XCTAssertTrue(row(name).waitForExistence(timeout: 20), "Home lists the new agent from the desktop")
        let settings = app.buttons["Agent settings"]
        longPressUntilMenu(row(name), shows: settings, "The new agent's menu offers its settings")
        let nameSetting = app.textFields["agent-settings-name"]
        waitAndTap(settings, until: element(app, "agent-settings-summary"), timeout: 15, "The desktop's agent settings must load")
        XCTAssertTrue(scrollUntilExists(nameSetting, in: app, maxSwipes: 8), "The new agent's Name is below the lazy settings sections")
        XCTAssertEqual(nameSetting.value as? String, name)
        XCTAssertTrue(nameSetting.isEnabled, "A sleeping agent's settings can change")
        replaceText(app, in: nameSetting, with: "\(name)-renamed\n")
        XCTAssertTrue(waitFor(nameSetting, NSPredicate(format: "value == %@", "\(name)-renamed"), timeout: 20))
        element(app, "agent-color-amber").tap()
        XCTAssertTrue(waitFor(element(app, "agent-color-amber"), NSPredicate(format: "selected == true"), timeout: 20),
                      "The desktop must apply the new colour")
        XCTAssertFalse(element(app, "agent-settings-error").exists, "The desktop accepted every change")
        screenshot(app, "New agent's settings")
        waitAndTap(app.buttons["Done"], untilGone: nameSetting)
        if !row("\(name)-renamed").waitForExistence(timeout: 20) { expandFold(fold, revealing: row("\(name)-renamed"), in: app) }
        XCTAssertTrue(row("\(name)-renamed").waitForExistence(timeout: 20), "Home shows the name the desktop now has")
    }

    /// Pinning and marking a project inactive go to the desktop, so a fresh pairing sees them. It runs first, while every
    /// agent sleeps: Home never folds a project with an awake agent into the idle section, and the phone can't put one
    /// to sleep. A later run (`--only`, a retry) still checks the desktop's mark through the menu.
    func test0ProjectPinAndIdleSync() throws {
        var app = try launchPaired()
        revealProject(app)
        // A failed earlier attempt may have left it inactive.
        let markActive = app.buttons["Mark active"]
        let anyItem = app.buttons.matching(NSPredicate(format: "label IN {'Pin to top of Home', 'Unpin from Home'}")).firstMatch
        openProjectMenu(app, until: anyItem)
        if markActive.exists {
            markActive.tap()
            XCTAssertTrue(element(app, "idle-projects-fold").waitForNonExistence(timeout: 20))
        } else {
            app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08)).tap()
            XCTAssertTrue(anyItem.waitForNonExistence(timeout: 5))
        }
        let pin = app.buttons["Pin to top of Home"], unpin = app.buttons["Unpin from Home"]
        let either = app.buttons.matching(NSPredicate(format: "label IN {'Pin to top of Home', 'Unpin from Home'}")).firstMatch
        openProjectMenu(app, until: either)
        if unpin.exists { unpin.tap(); openProjectMenu(app, until: pin) }
        pin.tap()
        openProjectMenu(app, until: unpin)
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08)).tap()  // close the menu
        XCTAssertTrue(unpin.waitForNonExistence(timeout: 5))
        // Relaunching pairs again from scratch, so only the desktop can remember the pin.
        app.terminate()
        app = try launchPaired()
        openProjectMenu(app, until: app.buttons["Unpin from Home"])
        screenshot(app, "Pin kept by the desktop")
        app.buttons["Unpin from Home"].tap()

        openProjectMenu(app, until: app.buttons["Mark inactive"])
        // Awake agents show as rows on Home; sleeping ones are folded away.
        let awake = any(app).matching(NSPredicate(format: "identifier BEGINSWITH 'agent-'")).firstMatch.exists
        app.buttons["Mark inactive"].tap()
        let idleFold = element(app, "idle-projects-fold")
        if !awake { XCTAssertTrue(idleFold.waitForExistence(timeout: 20), "An inactive project folds into the idle section") }
        app.terminate()
        app = try launchPaired()
        let fold = element(app, "idle-projects-fold")
        if !awake { XCTAssertTrue(fold.waitForExistence(timeout: 20), "The desktop must keep the inactive mark") }
        revealProject(app)
        openProjectMenu(app, until: app.buttons["Mark active"])
        screenshot(app, "Inactive mark kept by the desktop")
        app.buttons["Mark active"].tap()
        XCTAssertTrue(fold.waitForNonExistence(timeout: 20), "Mark active brings the project back")
        openProjectMenu(app, until: app.buttons["Mark inactive"])
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08)).tap()
    }

    /// A quick agent started from the phone finishes on the desktop and shows under "Finished, waiting on you",
    /// where Dismiss removes it on the desktop. Its task is the fake CLI's `crash`, which exits at once. It runs last.
    func test7FinishedQuickAgent() throws {
        let app = try launchPaired()
        let newAgent = app.navigationBars.buttons["New agent"]
        let kind = element(app, "new-agent-kind")
        waitAndTap(newAgent, until: kind, timeout: 15)
        kind.buttons["Quick"].tap()
        let task = app.textFields["Agent task"].exists ? app.textFields["Agent task"] : app.textViews["Agent task"]
        XCTAssertTrue(task.waitForExistence(timeout: 10))
        task.tap()
        task.typeText("crash")
        app.buttons["Start agent"].tap()
        XCTAssertTrue(kind.waitForNonExistence(timeout: 30), "The desktop must start the quick agent")
        backToHome(app)

        revealProject(app)
        let header = projectHeader(app)
        scrollTo(header, in: app)
        waitAndTap(header, until: app.buttons["project-terminal"], timeout: 15, "The project page opens")
        let finished = any(app).matching(NSPredicate(format: "identifier BEGINSWITH 'finished-' AND label CONTAINS 'crash'")).firstMatch
        XCTAssertTrue(scrollUntilExists(finished, in: app, maxSwipes: 6, wait: 10), "The finished quick agent must be listed from the desktop")
        screenshot(app, "Finished quick agent")
        scrollTo(finished, in: app)
        finished.swipeLeft()
        let dismiss = app.buttons["Dismiss"]
        XCTAssertTrue(dismiss.waitForExistence(timeout: 5))
        dismiss.tap()
        XCTAssertTrue(finished.waitForNonExistence(timeout: 20), "Dismiss must clear it on the desktop")
    }

    /// Terminals: the project root shell and Builder's worktree shell spawn, echo, resize with rotation, and close.
    func test6ProjectAndAgentTerminals() throws {
        let app = try launchPaired()
        let output = element(app, "terminal-output")
        func waitForOutput(_ text: String, timeout: TimeInterval = 20, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertTrue(waitFor(output, NSPredicate(format: "value CONTAINS %@", text), timeout: timeout),
                          "The terminal must show \"\(text)\"; it shows \(String(describing: output.value))", file: file, line: line)
        }

        revealProject(app)
        let header = projectHeader(app)
        scrollTo(header, in: app)
        let terminal = app.buttons["project-terminal"]
        waitAndTap(header, until: terminal, timeout: 15)
        waitAndTap(terminal, until: output, timeout: 20, "The desktop must spawn the project shell")
        app.typeText("echo phone-$((6*7))\n")
        waitForOutput("phone-42")
        // Short markers: a long line wraps at the phone's width.
        app.typeText("echo \"dir=$(basename \"$PWD\")\"\n")
        waitForOutput("dir=\(projectName)")
        app.typeText("stty size\n")
        sleep(1)
        XCUIDevice.shared.orientation = .landscapeLeft
        _ = waitFor(app.windows.firstMatch, NSPredicate(format: "frame.size.width > frame.size.height"), timeout: 10)
        sleep(2)
        app.typeText("stty size\n")
        let resized = waitFor(output, NSPredicate { value, _ in
            guard let text = (value as? XCUIElement)?.value as? String else { return false }
            let sizes = text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { $0.range(of: #"^\d+ \d+$"#, options: .regularExpression) != nil }
            return sizes.count >= 2 && sizes[0] != sizes[sizes.count - 1]
        }, timeout: 20)
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(resized, "Rotating must resize the desktop's pty: \(String(describing: output.value))")
        screenshot(app, "Project terminal")
        waitAndTap(app.buttons["terminal-done"], untilGone: output, timeout: 10, "Done closes the shell")

        backToHome(app)
        let builder = revealAgent(app, builderID)
        let agentTerminal = app.buttons["Terminal"]
        longPressUntilMenu(builder, shows: agentTerminal, "Builder's menu offers its shell")
        waitAndTap(agentTerminal, until: output, timeout: 20, "The desktop must spawn the agent's shell")
        app.typeText("echo \"dir=$(basename \"$PWD\")\"\n")
        waitForOutput("dir=Builder")
        app.typeText("echo \"br=$(git branch --show-current)\"\n")
        waitForOutput("br=Builder/standby")
        screenshot(app, "Agent worktree terminal")
        waitAndTap(app.buttons["terminal-done"], untilGone: output, timeout: 10)
    }

    /// An agent awake when the phone went to the background, put to sleep on the desktop meanwhile, reads Sleeping
    /// when the phone comes back, on Home, without opening its chat.
    func test8AgentThatSleptWhileAwayReadsSleepingAfterForeground() throws {
        let fixtureDir = try XCTUnwrap(env["CLUBHOUSE_E2E_FIXTURE_DIR"], "Run through scripts/e2e-live.sh, which passes the fixture folder")
        let app = try launchPaired()
        openAwakeChat(app, echoID)
        send(app, "hello")
        XCTAssertTrue(app.staticTexts["Hello"].waitForExistence(timeout: 30), "The desktop must stream the CLI's reply")
        backToHome(app)
        let echo = revealAgent(app, echoID)
        XCTAssertTrue(waitFor(echo, NSPredicate(format: "label CONTAINS 'Done'"), timeout: 30), "Echo is awake between turns: \(echo.label)")

        XCUIDevice.shared.press(.home)
        let done = URL(fileURLWithPath: fixtureDir).appending(path: "sleep-done")
        try? FileManager.default.removeItem(at: done)
        try echoID.write(to: URL(fileURLWithPath: fixtureDir).appending(path: "sleep-request"), atomically: true, encoding: .utf8)
        let deadline = Date().addingTimeInterval(60)
        while !FileManager.default.fileExists(atPath: done.path), Date() < deadline { sleep(1) }
        let answer = (try? String(contentsOf: done, encoding: .utf8)) ?? "no answer"
        XCTAssertTrue(answer.contains("ok"), "The fixture desktop must put Echo to sleep: \(answer)")
        sleep(2)

        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30))
        let row = revealAgent(app, echoID)
        XCTAssertTrue(waitFor(row, NSPredicate(format: "label CONTAINS 'Sleeping'"), timeout: 30),
                      "An agent that slept while the phone was away must read Sleeping after it comes back: \(row.label)")
        screenshot(app, "Home after an agent slept while the phone was away")
    }
    /// Runs after the existing tests: the Dispatcher is disabled until this point so test0's idle rules still hold.
    func test9aDispatcherPhoneSwitchDesktopChangesAndReplay() throws {
        try dispatcherFixture("setEnabled", ["enabled": false])
        let app = try launchPaired()
        let row = dispatcherRow(app)
        XCTAssertFalse(row.exists)
        let toggle = dispatcherSwitch(app)
        waitAndTap(app.buttons["Settings"], until: toggle, timeout: 15)
        XCTAssertTrue(toggle.isEnabled, "The fixture must seed the New layout")
        setSwitch(toggle, on: true, in: app)
        let state = try XCTUnwrap(try dispatcherFixture("state") as? [String: Any])
        XCTAssertEqual(state["enabled"] as? Bool, true, "The phone command must change the desktop")
        waitAndTap(app.buttons["settings-close"], untilGone: toggle)
        XCTAssertTrue(row.waitForExistence(timeout: 30), "The phone toggle's snapshot must add the pinned row")
        XCTAssertLessThan(row.frame.minY, projectHeader(app).frame.minY)
        waitAndTap(app.buttons["Settings"], until: toggle, timeout: 15)
        setSwitch(toggle, on: false, in: app)
        XCTAssertEqual((try dispatcherFixture("state") as? [String: Any])?["enabled"] as? Bool, false)
        waitAndTap(app.buttons["settings-close"], untilGone: toggle)
        XCTAssertFalse(row.exists)

        // A change made on desktop while connected must arrive without reopening or refreshing Home.
        try dispatcherFixture("setEnabled", ["enabled": true])
        XCTAssertTrue(row.waitForExistence(timeout: 30), "dispatcher:changed and its snapshot must add the row")
        XCTAssertLessThan(row.frame.minY, projectHeader(app).frame.minY, "Dispatcher is pinned above projects")
        screenshot(app, "Dispatcher enabled on desktop while phone connected")
        try dispatcherFixture("setEnabled", ["enabled": false])
        XCTAssertTrue(row.waitForNonExistence(timeout: 30))

        let pressedHomeAt = Date().timeIntervalSince1970
        var backgroundObservedAt: TimeInterval?
        var disconnectObservedAt: TimeInterval?
        func attachBackgroundEvidence() {
            let attachment = XCTAttachment(string: """
                app.state=\(String(describing: app.state))
                timestampUnit=Unix seconds
                PressHome=\(pressedHomeAt)
                runningBackgroundObserved=\(backgroundObservedAt.map(String.init(describing:)) ?? "not observed")
                disconnectObserved=\(disconnectObservedAt.map(String.init(describing:)) ?? "not observed")
                capturedAt=\(Date().timeIntervalSince1970)
                """)
            attachment.name = "Phone background lifecycle evidence"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        defer { attachBackgroundEvidence() }
        XCUIDevice.shared.press(.home)
        let backgrounded = app.wait(for: .runningBackground, timeout: 30)
        if backgrounded { backgroundObservedAt = Date().timeIntervalSince1970 }
        attachBackgroundEvidence()
        XCTAssertTrue(backgrounded, "The phone must really enter background before checking disconnection")
        let disconnected = try XCTUnwrap(try dispatcherFixture("phoneDisconnected") as? [String: Any])
        disconnectObservedAt = try XCTUnwrap(disconnected["observedAt"] as? Double)
        attachBackgroundEvidence()
        // Stopping an agent cleans its interior replay entries. As in test9c, checkpoint after the final cleanup;
        // all five live changes and their follow-up snapshots are still checked independently below.
        let checkpoint = try XCTUnwrap(try dispatcherFixture("checkpoint") as? Int)
        try dispatcherFixture("setEnabled", ["enabled": true])
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30))
        XCTAssertTrue(row.waitForExistence(timeout: 30), "The background change must catch up after reconnect")
        let frames = try XCTUnwrap(try dispatcherFixture("wire", ["since": checkpoint]) as? [[String: Any]])
        let changes = frames.enumerated().filter { $0.element["type"] as? String == "dispatcher:changed" && $0.element["replayed"] as? Bool != true }
        XCTAssertGreaterThanOrEqual(changes.count, 5, "Observe both phone and desktop changes on the real wire")
        for change in changes {
            let enabled = (change.element["payload"] as? [String: Any])?["enabled"] as? Bool
            let snapshot = try XCTUnwrap(frames.dropFirst(change.offset + 1).first { frame in
                frame["type"] as? String == "snapshot" && frame["replayed"] as? Bool != true
            }, "Every change must have a follow-up snapshot")
            let payload = try XCTUnwrap(snapshot["payload"] as? [String: Any])
            // Agent-Clubhouse/Clubhouse#3514: null before first creation; retained with enabled:false while off.
            let snapshotEnabled: Bool
            if payload["dispatcher"] is NSNull {
                snapshotEnabled = false
            } else {
                let dispatcher = try XCTUnwrap(payload["dispatcher"] as? [String: Any])
                snapshotEnabled = try XCTUnwrap(dispatcher["enabled"] as? Bool)
            }
            XCTAssertEqual(enabled, snapshotEnabled, "The first follow-up snapshot must match the change")
        }
        XCTAssertTrue(frames.contains { $0["type"] as? String == "dispatcher:changed" && $0["replayed"] as? Bool == true },
                      "The actual desktop replay buffer must retain Dispatcher changes")
        screenshot(app, "Dispatcher after phone reconnect")
    }

    func test9bDispatcherChatSettingsSleepWakeAndResume() throws {
        try dispatcherFixture("setEnabled", ["enabled": true])
        let id = try dispatcherChatID()
        let app = try launchPaired()
        let row = dispatcherRow(app)
        waitAndTap(row, until: composer(app), timeout: 20)
        let wake = app.buttons["companion-wake"]
        if wake.waitForExistence(timeout: 3) { wake.tap() }
        XCTAssertTrue(wake.waitForNonExistence(timeout: 30))
        send(app, "hello")
        XCTAssertTrue(app.staticTexts["Hello"].waitForExistence(timeout: 30), "Dispatcher must stream the scripted CLI reply")
        XCTAssertTrue(element(app, "companion-chat-header").label.contains("/ Dispatcher"))
        openDispatcherSettings(app)
        // Agent-Clubhouse/Clubhouse#3228's notHonored contract was deliberately adopted in Go #358:
        // Behavior and Dispatcher-owned sections replace raw Model, Runtime and Access.
        for identifier in ["dispatcher-behavior-standard", "dispatcher-models-by-hand", "dispatcher-name", "dispatcher-emoji",
                           "dispatcher-personality", "dispatcher-usage-conversations", "dispatcher-usage-background",
                           "dispatcher-clear-chat", "dispatcher-forget-everything"] {
            XCTAssertTrue(scrollUntilExists(element(app, identifier), in: app, maxSwipes: 8), "Settings > Dispatcher exposes \(identifier)")
        }
        for field in ["model", "runtime", "free-agent-mode"] {
            XCTAssertFalse(element(app, "agent-settings-\(field)").exists, "notHonored deliberately hides raw \(field)")
        }
        // providerControlV2 replaces the raw orchestrator menu with the guided Runs on owner.
        for identifier in ["agent-settings-provider-flow", "agent-settings-auto-sleep"] {
            let control = element(app, identifier)
            XCTAssertTrue(scrollUntilExists(control, in: app, maxSwipes: 8), "Dispatcher exposes \(identifier)")
            XCTAssertTrue(control.isEnabled, "Dispatcher \(identifier) remains available while awake")
        }
        for field in ["name", "emoji", "orchestrate"] {
            XCTAssertFalse(element(app, "agent-settings-\(field)").exists, "Dispatcher \(field) is locked")
        }
        // Identity is editable through dispatcher-name/emoji/color, not the locked raw agent.update fields.
        let response = try XCTUnwrap(try dispatcherFixture("settings", ["agentId": id]) as? [String: Any])
        XCTAssertEqual(response["status"] as? Int, 200)
        let body = try XCTUnwrap(response["body"] as? [String: Any])
        let settings = try XCTUnwrap(body["settings"] as? [String: Any])
        for field in ["orchestrator", "model", "runtime", "freeAgentMode", "idleSleep"] {
            XCTAssertEqual((settings[field] as? [String: Any])?["editable"] as? String, "always", field)
        }
        for field in ["name", "color", "emoji"] {
            XCTAssertEqual((settings[field] as? [String: Any])?["editable"] as? String, "never", field)
        }
        let dispatcherResponse = try XCTUnwrap(try dispatcherFixture("dispatcherSettings") as? [String: Any])
        XCTAssertEqual(dispatcherResponse["status"] as? Int, 200)
        let dispatcherSettings = try XCTUnwrap(dispatcherResponse["body"] as? [String: Any])
        let hidden = try XCTUnwrap(dispatcherSettings["notHonored"] as? [[String: Any]])
        for field in ["model", "runtime", "access", "freeAgentMode"] {
            XCTAssertTrue(hidden.contains { $0["setting"] as? String == field }, "Desktop explicitly marks \(field) notHonored")
        }
        screenshot(app, "Real Dispatcher settings while awake")
        // A lazy summary may already be offscreen; only the sheet-owned Done proves dismissal.
        let done = app.buttons["Done"]
        waitAndTap(done, untilGone: done, attempts: 1)
        // There is no phone Sleep action. Stop through the desktop's real mobile command, as a desktop stop would.
        let stop = try XCTUnwrap(try dispatcherFixture("command", ["fields": ["type": "agent.stop", "agentId": id]]) as? [String: Any])
        XCTAssertEqual(stop["status"] as? Int, 200)
        XCTAssertTrue(wake.waitForExistence(timeout: 30), "The phone sees the Dispatcher sleep")
        XCUIDevice.shared.press(.home)
        sleep(3)
        app.activate()
        XCTAssertTrue(wake.waitForExistence(timeout: 30))
        XCTAssertTrue(wake.label.contains("Resume"), "A Dispatcher with a saved session offers resume: \(wake.label)")
        XCTAssertTrue(wake.isHittable, "The resumed chat's Wake control is not covered by Settings")
        wake.tap()
        XCTAssertTrue(wake.waitForNonExistence(timeout: 30))
        // The fake emits assistant text only for its scripted turns (an arbitrary text gets a result only).
        // A fresh question/answer round trip proves resume without relying on its reused Hello message id.
        let replies = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'answers:' AND label CONTAINS 'SQLite'"))
        let before = replies.count
        send(app, "ask")
        answerSQLiteQuestion(app)
        XCTAssertTrue(waitForMore(replies, than: before), "The resumed Dispatcher's answer round trip reaches the CLI")
        screenshot(app, "Dispatcher resumed after phone reconnect")
    }

    func test9cAgentDispatcherSwitchesAndRealMCPDelivery() throws {
        let state = try XCTUnwrap(try dispatcherFixture("setEnabled", ["enabled": true]) as? [String: Any])
        let id = try XCTUnwrap(state["agentId"] as? String)
        let app = try launchPaired()
        // Start Dispatcher when running this test alone; the fake wrapper records its bridge credentials.
        waitAndTap(dispatcherRow(app), until: composer(app), timeout: 20)
        if app.buttons["companion-wake"].waitForExistence(timeout: 3) { app.buttons["companion-wake"].tap() }
        XCTAssertTrue(app.buttons["companion-wake"].waitForNonExistence(timeout: 30))
        backToHome(app)
        let row = revealAgent(app, echoID)
        let settingsAction = app.buttons["Agent settings"]
        longPressUntilMenu(row, shows: settingsAction)
        let orchestrate = app.switches["agent-settings-orchestrate"]
        waitAndTap(settingsAction, until: element(app, "agent-settings-name"), timeout: 15)
        XCTAssertTrue(scrollUntilExists(orchestrate, in: app, maxSwipes: 6))
        scrollTo(orchestrate, in: app)
        setSwitch(orchestrate, on: true, in: app)
        let connect = app.switches["agent-settings-orchestrate-dispatcher"]
        XCTAssertTrue(scrollUntilExists(connect, in: app, maxSwipes: 5))
        scrollTo(connect, in: app)
        setSwitch(connect, on: false, in: app)
        var policy = try XCTUnwrap(try dispatcherFixture("policy") as? [String: Any])
        XCTAssertEqual((policy["policy"] as? [String: Any])?["connectToDispatcher"] as? Bool, false)
        setSwitch(connect, on: true, in: app)
        policy = try XCTUnwrap(try dispatcherFixture("policy") as? [String: Any])
        XCTAssertEqual((policy["policy"] as? [String: Any])?["connectToDispatcher"] as? Bool, true)
        XCTAssertTrue((policy["bindings"] as? [[String: Any]])?.contains { $0["agentId"] as? String == id && $0["targetId"] as? String == echoID } == true)
        // Reset Echo asleep so wake_agent really starts it, then let the real Dispatcher tool drive its lifecycle.
        waitAndTap(app.buttons["Done"], untilGone: orchestrate)
        try dispatcherFixture("command", ["fields": ["type": "agent.stop", "agentId": echoID]])
        try dispatcherFixture("mcp", ["agentId": id, "target": "echo", "tool": "wake_agent", "args": ["message": "PHONE_DISPATCHER_WAKE"]])
        let awake = revealAgent(app, echoID)
        XCTAssertTrue(waitFor(awake, NSPredicate(format: "NOT label CONTAINS 'Sleeping'"), timeout: 30))
        // Cleanup drops exited agents' events from desktop replay. Check only the delivery phase after that cleanup.
        let checkpoint = try XCTUnwrap(try dispatcherFixture("checkpoint") as? Int)
        let deliveryText = "[FROM:Inline] PHONE_DISPATCHER_DELIVERY \(UUID().uuidString)"
        try dispatcherFixture("mcp", ["agentId": id, "target": "echo", "tool": "send_message", "args": ["message": deliveryText, "task_id": "phone-live-dispatcher"]])
        waitAndTap(awake, until: composer(app), timeout: 15)
        let delivered = any(app).matching(NSPredicate(format: "identifier BEGINSWITH 'companion-routed-' AND label CONTAINS %@", deliveryText)).firstMatch
        XCTAssertTrue(delivered.waitForExistence(timeout: 30), "Real MCP send_message must render as a structured routed part")
        bringRoutedCaptionIntoView(delivered, in: app)
        XCTAssertTrue(delivered.label.hasPrefix("Dispatcher"), "The routed caption uses the real sender: \(delivered.label)")
        XCTAssertTrue(delivered.label.hasSuffix(": \(deliveryText)"), "The exact body keeps inline tags and excludes CLI reply instructions: \(delivered.label)")
        let avatarID = delivered.identifier.replacingOccurrences(of: "companion-routed-", with: "companion-sender-avatar-")
        let avatar = element(app, avatarID)
        XCTAssertTrue(avatar.exists, "A real routed sender has its avatar")
        XCTAssertEqual(avatar.label, "Dispatcher avatar")
        screenshot(app, "Real MCP delivery from Dispatcher")
        let frames = try XCTUnwrap(try dispatcherFixture("wire", ["since": checkpoint]) as? [[String: Any]])
        let deliveredEvent = try XCTUnwrap(frames.compactMap { frame -> [String: Any]? in
            guard let sequence = frame["seq"] as? Int, sequence > checkpoint,
                  let payload = frame["payload"] as? [String: Any], let event = payload["event"] as? [String: Any],
                  let data = event["data"] as? [String: Any], data["source"] as? String == "mcp",
                  String(describing: data["content"]).contains(deliveryText) else { return nil }
            return data
        }.first, "The delivered message must be a real MCP user_message on the wire")
        let routed = try XCTUnwrap(deliveredEvent["routed"] as? [[String: Any]], "This real send_message carries routed attribution")
        XCTAssertEqual(routed.first?["text"] as? String, deliveryText)
        XCTAssertEqual((routed.first?["sender"] as? [String: Any])?["name"] as? String, "Dispatcher")
        XCTAssertEqual((routed.first?["sender"] as? [String: Any])?["agentId"] as? String, id)

        let longMarker = "PHONE_DISPATCHER_LONG \(UUID().uuidString)"
        let longText = longMarker + "\n" + (1...20).map { "Live line \($0): the real Dispatcher delivered this routed message." }.joined(separator: "\n")
        try dispatcherFixture("mcp", ["agentId": id, "target": "echo", "tool": "send_message",
            "args": ["message": longText, "task_id": "phone-live-long"]])
        let longFrames = try XCTUnwrap(try dispatcherFixture("wire", ["since": checkpoint]) as? [[String: Any]])
        let longEvent = try XCTUnwrap(longFrames.compactMap { frame -> [String: Any]? in
            guard let sequence = frame["seq"] as? Int, sequence > checkpoint,
                  let data = ((frame["payload"] as? [String: Any])?["event"] as? [String: Any])?["data"] as? [String: Any],
                  String(describing: data["content"]).contains(longMarker) else { return nil }
            return data
        }.first)
        let longID = try XCTUnwrap(longEvent["messageId"] as? String)
        XCTAssertEqual((longEvent["routed"] as? [[String: Any]])?.first?["text"] as? String, longText)
        let long = app.buttons["companion-routed-\(longID)-0"]
        XCTAssertTrue(long.waitForExistence(timeout: 30), "A real long MCP message remains an individual message")
        bringRoutedCaptionIntoView(long, in: app)
        let longBodyID = long.identifier.replacingOccurrences(of: "companion-routed-", with: "companion-routed-body-")
        let longBody = element(app, longBodyID)
        XCTAssertTrue((long.value as? String)?.hasPrefix("Expanded") == true, "Helper contents start visible without opening a card")
        XCTAssertTrue(longBody.exists)
        XCTAssertTrue(long.label.hasSuffix(": \(longText)"), "Expanding preserves the complete delivered text")
        screenshot(app, "Real long routed delivery expanded")
        bringRoutedCaptionIntoView(long, in: app)
        long.tap()
        XCTAssertTrue(waitFor(long, NSPredicate(format: "value == 'Collapsed'"), timeout: 15))
        XCTAssertFalse(longBody.exists)
        screenshot(app, "Real long routed delivery collapsed")

        backToHome(app)
        try dispatcherFixture("mcp", ["agentId": id, "target": "echo", "tool": "sleep_agent", "args": ["force": true]])
        let asleep = revealAgent(app, echoID)
        XCTAssertTrue(waitFor(asleep, NSPredicate(format: "label CONTAINS 'Sleeping'"), timeout: 30))
        longPressUntilMenu(asleep, shows: settingsAction)
        waitAndTap(settingsAction, until: element(app, "agent-settings-name"), timeout: 15)
        scrollTo(orchestrate, in: app)
        setSwitch(orchestrate, on: false, in: app)
        XCTAssertEqual(((try dispatcherFixture("policy") as? [String: Any])?["policy"] as? [String: Any])?["orchestrate"] as? Bool, false)
        setSwitch(orchestrate, on: true, in: app)
        waitAndTap(app.buttons["Done"], untilGone: orchestrate)
        // The Clubhouse MCP always runs (Clubhouse #2901): the settings route never reports it off.
        let settings = try XCTUnwrap(try dispatcherFixture("settings", ["agentId": echoID]) as? [String: Any])
        let settingsBody = try XCTUnwrap(settings["body"] as? [String: Any])
        XCTAssertEqual((settingsBody["orchestration"] as? [String: Any])?["mcpEnabled"] as? Bool, true)
        // Dispatcher off rejects writes even if an older settings sheet still offered Connect.
        try dispatcherFixture("setEnabled", ["enabled": false])
        let refusal = try XCTUnwrap(try dispatcherFixture("command", ["fields": ["type": "agent.update", "agentId": echoID, "orchestration": ["connectToDispatcher": true]]]) as? [String: Any])
        XCTAssertEqual(refusal["status"] as? Int, 409)
        XCTAssertTrue(String(describing: refusal["body"]).contains("dispatcher_off"))
        // The flag graduated: with the Dispatcher off, only its own switch stands between the phone and turning it on.
        let toggle = dispatcherSwitch(app)
        waitAndTap(app.buttons["Settings"], until: toggle, timeout: 15)
        XCTAssertTrue(toggle.wait(for: \.isEnabled, toEqual: true, timeout: 20), "No experimental flag or MCP setting gates the switch")
        waitAndTap(app.buttons["settings-close"], untilGone: toggle)
    }

    func test9dDispatcherSettingsSaveAndLockedFieldsRefuse() throws {
        try dispatcherFixture("setEnabled", ["enabled": true])
        let id = try dispatcherChatID()
        let app = try launchPaired()
        waitAndTap(dispatcherRow(app), until: composer(app), timeout: 20)
        openDispatcherSettings(app)
        func pick(_ field: String, _ option: String) {
            let control = element(app, "agent-settings-\(field)")
            scrollTo(control, in: app)
            let choice = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", option)).firstMatch
            waitAndTap(control, until: choice, timeout: 10)
            choice.tap()
            XCTAssertTrue(choice.waitForNonExistence(timeout: 15))
        }
        // Agent-Clubhouse/Clubhouse#3228 and Go #358: save through the owning Dispatcher controls, not notHonored rows.
        let thorough = element(app, "dispatcher-behavior-thorough")
        XCTAssertTrue(scrollTo(thorough, in: app))
        thorough.tap()
        XCTAssertTrue(thorough.wait(for: \.isSelected, toEqual: true, timeout: 15), "Behavior saves authoritatively")
        pick("auto-sleep", "After 15 min idle")
        for field in ["model", "runtime", "free-agent-mode"] {
            XCTAssertFalse(element(app, "agent-settings-\(field)").exists, "notHonored deliberately hides raw \(field)")
        }
        let saved = try XCTUnwrap(try dispatcherFixture("settings", ["agentId": id]) as? [String: Any])
        XCTAssertEqual(saved["status"] as? Int, 200)
        let savedBody = try XCTUnwrap(saved["body"] as? [String: Any])
        let settings = try XCTUnwrap(savedBody["settings"] as? [String: Any])
        XCTAssertEqual((settings["idleSleep"] as? [String: Any])?["value"] as? Int, 15,
                       "The visible Dispatcher's idle-sleep choice persists on desktop")
        let response = try XCTUnwrap(try dispatcherFixture("dispatcherSettings") as? [String: Any])
        XCTAssertEqual(response["status"] as? Int, 200)
        let body = try XCTUnwrap(response["body"] as? [String: Any])
        XCTAssertEqual((body["behavior"] as? [String: Any])?["value"] as? String, "thorough")
        XCTAssertFalse(element(app, "agent-settings-error").exists)
        XCTAssertFalse(element(app, "dispatcher-settings-save-error").exists)
        screenshot(app, "Dispatcher settings saved on real desktop")
        waitAndTap(app.buttons["Done"], untilGone: element(app, "agent-settings-summary"))
        // Persona and Clubhouse Mode were retired (Clubhouse #2901); the phone never sends them, so they aren't checked here.
        for fields: [String: Any] in [["name": "renamed"], ["color": "blue"], ["emoji": "X"], ["orchestration": ["orchestrate": true]]] {
            var command = fields
            command["type"] = "agent.update"; command["agentId"] = id
            let result = try XCTUnwrap(try dispatcherFixture("command", ["fields": command]) as? [String: Any])
            XCTAssertEqual(result["status"] as? Int, 409)
            let refusal = try XCTUnwrap(result["body"] as? [String: Any])
            let error = try XCTUnwrap(refusal["error"] as? [String: Any])
            XCTAssertEqual(error["code"] as? String, "dispatcher_locked", "Locked write: \(fields)")
        }
        let resetBehavior = try XCTUnwrap(try dispatcherFixture("command", ["fields": ["type": "dispatcher.update", "behavior": "standard"]]) as? [String: Any])
        XCTAssertEqual(resetBehavior["status"] as? Int, 200)
        // Restore supported next-start settings without writing the deliberately unoffered raw rows.
        let reset = try XCTUnwrap(try dispatcherFixture("command", ["fields": ["type": "agent.update", "agentId": id,
            "orchestrator": "claude-code", "idleSleep": "never"]]) as? [String: Any])
        XCTAssertEqual(reset["status"] as? Int, 200)
    }

    /// A genuine helper, created through Echo's real MCP tool, so resolved helper policy can be checked on screen.
    func test9eDispatcherInspectsARealHelper() throws {
        let state = try XCTUnwrap(try dispatcherFixture("setEnabled", ["enabled": true]) as? [String: Any])
        let dispatcherID = try XCTUnwrap(state["agentId"] as? String)
        let policy = try XCTUnwrap(try dispatcherFixture("command", ["fields": ["type": "agent.update", "agentId": echoID,
            "orchestration": ["orchestrate": true, "control": "hands-off", "connectToDispatcher": true]]]) as? [String: Any])
        XCTAssertEqual(policy["status"] as? Int, 200)
        let app = try launchPaired()
        waitAndTap(dispatcherRow(app), until: composer(app), timeout: 20)
        let wake = app.buttons["companion-wake"]
        if wake.waitForExistence(timeout: 3) { wake.tap() }
        XCTAssertTrue(wake.waitForNonExistence(timeout: 30))
        backToHome(app)
        openAwakeChat(app, echoID)
        let created = try XCTUnwrap(try dispatcherFixture("helper") as? [String: Any])
        let helperID = try XCTUnwrap(created["agentId"] as? String)
        let inspected = try XCTUnwrap(try dispatcherFixture("mcp", ["agentId": dispatcherID, "target": "", "tool": "inspect_helper",
            "args": ["helper": helperID]]) as? [String: Any])
        let content = try XCTUnwrap(inspected["content"] as? [[String: Any]])
        let bodyText = try XCTUnwrap(content.first?["text"] as? String)
        let inspection = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(bodyText.utf8)) as? [String: Any])
        XCTAssertEqual((inspection["parent"] as? [String: Any])?["id"] as? String, echoID)
        XCTAssertEqual(inspection["runtime"] as? String, "chat")
        let configured = try XCTUnwrap(try dispatcherFixture("command", ["fields": ["type": "agent.update", "agentId": helperID,
            "orchestration": ["orchestrate": true]]]) as? [String: Any])
        XCTAssertEqual(configured["status"] as? Int, 200)
        backToHome(app)
        _ = revealAgent(app, echoID)
        let parentDisclosure = any(app).matching(NSPredicate(format: "identifier BEGINSWITH 'helpers-toggle-' AND identifier ENDSWITH %@", "-\(echoID)")).firstMatch
        XCTAssertTrue(parentDisclosure.waitForExistence(timeout: 15))
        XCTAssertTrue(scrollTo(parentDisclosure, in: app))
        if parentDisclosure.value as? String == "Expanded" { parentDisclosure.tap() }
        XCTAssertEqual(parentDisclosure.value as? String, "Collapsed")
        XCTAssertFalse(agentRow(app, helperID).exists, "#208 nests the real helper beneath its collapsed parent")
        let helper = revealAgent(app, helperID, parentID: echoID)
        XCTAssertEqual(helper.value as? String, "Helper of Echo")
        let settings = app.buttons["Agent settings"]
        longPressUntilMenu(helper, shows: settings)
        waitAndTap(settings, until: element(app, "agent-settings-summary"), timeout: 15)
        XCTAssertTrue(scrollUntilExists(element(app, "agent-settings-name"), in: app, maxSwipes: 8),
                      "The helper's Name is below the lazy Context and Helpers sections")
        let connect = app.switches["agent-settings-orchestrate-dispatcher"]
        let crossProject = app.switches["agent-settings-orchestrate-cross-project"]
        XCTAssertTrue(scrollUntilExists(crossProject, in: app, maxSwipes: 6), "Other helper orchestration controls remain available")
        XCTAssertFalse(connect.exists, "Known durable helpers talk to their parent and have no Dispatcher connection switch")
        let response = try XCTUnwrap(try dispatcherFixture("settings", ["agentId": helperID]) as? [String: Any])
        XCTAssertEqual((response["body"] as? [String: Any])?["parentAgentId"] as? String, echoID)
        // The raw contract still accepts true, even though the phone correctly offers no such gesture on helpers.
        let sent = try XCTUnwrap(try dispatcherFixture("command", ["fields": ["type": "agent.update", "agentId": helperID,
            "orchestration": ["connectToDispatcher": true]]]) as? [String: Any])
        XCTAssertEqual(sent["status"] as? Int, 200)
        let receipt = try XCTUnwrap(sent["body"] as? [String: Any])
        let result = try XCTUnwrap(receipt["result"] as? [String: Any])
        XCTAssertEqual((result["orchestration"] as? [String: Any])?["connectToDispatcher"] as? Bool, false,
                       "The desktop returns false for a helper even when the request sends true")
        let saved = try XCTUnwrap(try dispatcherFixture("policy", ["agentId": helperID]) as? [String: Any])
        XCTAssertEqual((saved["policy"] as? [String: Any])?["connectToDispatcher"] as? Bool, false)
        XCTAssertFalse(connect.exists)
        screenshot(app, "Genuine helper hides Dispatcher connection after a true request resolves false")
    }

    /// Real TLS/WS evidence and actual avatar pixels, separately from the scripted CLI flows.
    /// Opt in with E2E_ICON_FIXTURE=1 and --only CompanionLiveE2ETests/test9fRealIconsAndDiskReuse.
    func test9fRealIconsAndDiskReuse() throws {
        try XCTSkipUnless(env["CLUBHOUSE_E2E_ICON_FIXTURE"] == "1", "Needs the iconRefs desktop fixture")
        try dispatcherFixture("setEnabled", ["enabled": true])
        func state() throws -> [String: Any] {
            try XCTUnwrap(try dispatcherFixture("iconsState") as? [String: Any])
        }
        func downloads(_ value: [String: Any]) -> [[String: Any]] { value["downloads"] as? [[String: Any]] ?? [] }
        func snapshot(_ value: [String: Any]) -> [String: Any] { (value["snapshots"] as? [[String: Any]])?.last ?? [:] }
        func refs(_ value: [String: Any], _ kind: String) -> [String: Any] {
            (snapshot(value)["refs"] as? [String: Any])?[kind] as? [String: Any] ?? [:]
        }
        func waitState(_ ready: ([String: Any]) -> Bool) throws -> [String: Any] {
            var value = try state()
            for _ in 0..<30 {
                if ready(value) { return value }
                checkTimeLeft("waiting for real icon traffic")
                sleep(1); value = try state()
            }
            XCTFail("Real icon snapshot/download did not arrive: \(value)"); return value
        }
        func assertEvidence(_ value: [String: Any]) throws {
            XCTAssertTrue((value["errors"] as? [String] ?? []).isEmpty)
            let connects = try XCTUnwrap(value["connects"] as? [[String: Any]])
            XCTAssertFalse(connects.isEmpty)
            XCTAssertTrue(connects.allSatisfy { $0["mobile"] as? Bool == true && $0["iconRefs"] as? Bool == true }, "Every real phone connection opts in")
            XCTAssertEqual((snapshot(value)["agentIcons"] as? [String: Any])?.count, 0)
            XCTAssertEqual((snapshot(value)["projectIcons"] as? [String: Any])?.count, 0)
            for response in downloads(value) {
                XCTAssertEqual(response["status"] as? Int, 200)
                let hash = try XCTUnwrap(response["sha"] as? String)
                XCTAssertEqual(response["version"] as? String, hash)
                XCTAssertEqual(response["etag"] as? String, "\"\(hash)\"")
                XCTAssertTrue(["image/png", "image/jpeg", "image/gif"].contains(response["type"] as? String ?? ""))
                XCTAssertTrue((1...73728).contains(response["bytes"] as? Int ?? 0))
            }
        }
        func assertReferences(_ value: [String: Any]) throws {
            let metadata = try XCTUnwrap(value["expected"] as? [String: Any])
            for (kind, idKey) in [("agents", "agentId"), ("projects", "projectId")] {
                let id = try XCTUnwrap(value[idKey] as? String)
                let actual = try XCTUnwrap(refs(value, kind)[id] as? [String: Any])
                for field in ["version", "type"] { XCTAssertEqual(actual[field] as? String, metadata[field] as? String) }
                for field in ["bytes", "width", "height"] { XCTAssertEqual(actual[field] as? Int, metadata[field] as? Int) }
            }
            let dispatcher = try XCTUnwrap(refs(value, "agents")[try XCTUnwrap(value["dispatcherId"] as? String)] as? [String: Any])
            XCTAssertEqual(dispatcher["version"] as? String, (value["dispatcherExpected"] as? [String: Any])?["version"] as? String)
        }
        var app = try launchPaired(allowance: 600)
        // Sample the center of the avatar, excluding its status dot and clipping shape.
        func sample(_ element: XCUIElement, project: Bool = false, half: Int = 0) throws -> [String: Int] {
            let frame = element.frame
            // A tree parent’s link sits directly beside its disclosure. Standalone links have a 16pt inset.
            var avatarX = frame.minX + 32
            if element.identifier.hasPrefix("agent-") {
                let disclosure = self.element(app, "helpers-toggle-\(element.identifier.dropFirst("agent-".count))")
                if disclosure.exists { avatarX = disclosure.frame.maxX + 16 }
            }
            let center = CGPoint(x: project ? frame.minX - 17 : avatarX, y: frame.midY)
            var rect = CGRect(x: center.x - 8, y: center.y - 8, width: 16, height: 16)
            if half != 0 { rect.size.height = 8; if half > 0 { rect.origin.y += 8 } }
            let shot = try XCTUnwrap(app.screenshot().image.cgImage), window = app.windows.firstMatch.frame
            let scale = CGFloat(shot.width) / window.width
            let crop = try XCTUnwrap(shot.cropping(to: CGRect(x: rect.minX * scale, y: rect.minY * scale,
                                                          width: rect.width * scale, height: rect.height * scale)))
            let context = try XCTUnwrap(CGContext(data: nil, width: 24, height: 24, bitsPerComponent: 8, bytesPerRow: 96,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(crop, in: CGRect(x: 0, y: 0, width: 24, height: 24))
            let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            var counts = ["red": 0, "green": 0, "blue": 0, "yellow": 0, "ink": 0]
            for pixel in 0..<576 {
                let r = Int(bytes[pixel * 4]), g = Int(bytes[pixel * 4 + 1]), b = Int(bytes[pixel * 4 + 2])
                if r > 180 && g < 100 && b < 100 { counts["red", default: 0] += 1 }
                if g > 150 && r < 100 && b < 100 { counts["green", default: 0] += 1 }
                if b > 180 && r < 100 && g < 100 { counts["blue", default: 0] += 1 }
                if r > 180 && g > 140 && b < 100 { counts["yellow", default: 0] += 1 }
                if (r < 80 && g < 80 && b < 80) || (r > 220 && g > 220 && b > 220) { counts["ink", default: 0] += 1 }
            }
            return counts
        }
        func painted(_ target: XCUIElement, _ color: String, project: Bool = false, half: Int = 0) throws {
            var counts = try sample(target, project: project, half: half)
            for _ in 0..<15 {
                if counts[color, default: 0] > (color == "ink" ? 10 : 400) { return }
                sleep(1); counts = try sample(target, project: project, half: half)
            }
            screenshot(app, "Unexpected \(color) avatar pixels")
            XCTFail("Avatar should draw \(color), saw \(counts)")
        }
        try painted(dispatcherRow(app), "red")
        _ = revealAgent(app, echoID)
        var audit = try waitState { downloads($0).count == 3 }
        try assertEvidence(audit); try assertReferences(audit)
        try painted(agentRow(app, echoID), "red"); try painted(projectHeader(app), "red", project: true)
        screenshot(app, "Real PNG agent and project icons")

        let count = downloads(audit).count, connects = (audit["connects"] as? [Any])?.count ?? 0
        app.terminate(); app = try launchPaired(allowance: 600)
        try painted(dispatcherRow(app), "red"); _ = revealAgent(app, echoID)
        try painted(agentRow(app, echoID), "red"); try painted(projectHeader(app), "red", project: true)
        audit = try state()
        XCTAssertGreaterThan((audit["connects"] as? [Any])?.count ?? 0, connects)
        XCTAssertEqual(downloads(audit).count, count, "Relaunch uses validated disk bytes, no HTTP re-download")
        try assertEvidence(audit)

        // A direct same-name replacement does not broadcast. Keep displaying the prior version until a snapshot.
        let beforeSnapshot = (audit["snapshots"] as? [Any])?.count
        try dispatcherFixture("iconsChange", ["image": "bluePNG", "broadcast": false])
        sleep(2)
        audit = try state()
        XCTAssertEqual((audit["snapshots"] as? [Any])?.count, beforeSnapshot)
        XCTAssertEqual(downloads(audit).count, count)
        try painted(agentRow(app, echoID), "red"); try painted(projectHeader(app), "red", project: true)
        try dispatcherFixture("iconsSnapshot")
        audit = try waitState { downloads($0).count == count + 2 }
        try assertReferences(audit)
        try painted(agentRow(app, echoID), "blue"); try painted(projectHeader(app), "blue", project: true)

        for (image, color) in [("greenJPEG", "green"), ("rotatedJPEG", "red"), ("yellowGIF", "yellow")] {
            let before = downloads(audit).count
            try dispatcherFixture("iconsChange", ["image": image, "broadcast": true])
            audit = try waitState { downloads($0).count == before + 2 }
            try assertReferences(audit); try assertEvidence(audit)
            if image == "rotatedJPEG" {
                for project in [false, true] {
                    let target = project ? projectHeader(app) : agentRow(app, echoID)
                    try painted(target, "red", project: project, half: -1)
                    try painted(target, "blue", project: project, half: 1)
                }
            } else {
                try painted(agentRow(app, echoID), color); try painted(projectHeader(app), color, project: true)
            }
            screenshot(app, "Real \(image) avatars")
        }
        let beforeRemoval = downloads(audit).count
        try dispatcherFixture("iconsRemove")
        audit = try waitState { value in
            refs(value, "agents")[echoID] == nil && refs(value, "projects")[value["projectId"] as? String ?? ""] == nil
        }
        try painted(agentRow(app, echoID), "ink"); try painted(projectHeader(app), "ink", project: true)
        for project in [false, true] {
            let pixels = try sample(project ? projectHeader(app) : agentRow(app, echoID), project: project)
            for color in ["red", "green", "blue", "yellow"] { XCTAssertLessThan(pixels[color, default: 0], 40, "Removed icons draw initials") }
        }
        XCTAssertEqual(downloads(audit).count, beforeRemoval)
        XCTAssertNotNil(refs(audit, "agents")[try XCTUnwrap(audit["dispatcherId"] as? String)], "Removal preserves the Dispatcher's own association")
        try assertEvidence(audit)
        screenshot(app, "Removed real icons fall back to initials")
    }
    func test9gTelemetryArrivesAtTheFixtureDesktopCollector() throws {
        continueAfterFailure = false
        let app = try launchPaired()
        let dir = URL(fileURLWithPath: try XCTUnwrap(env["CLUBHOUSE_E2E_FIXTURE_DIR"]))
        let address = try XCTUnwrap((JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("otlp-endpoint.json"))) as? [String: String])?["endpoint"])
        app.buttons["Settings"].tap()
        let diagnostics = app.buttons["settings-connection-diagnostics"]
        XCTAssertTrue(scrollUntilExists(diagnostics, in: app, maxSwipes: 8))
        diagnostics.tap()
        let capture = element(app, "diagnostics.capture")
        XCTAssertTrue(capture.waitForExistence(timeout: 10))
        capture.tap(); app.buttons["This session"].tap()
        app.buttons["Tracing destination"].tap()
        let field = app.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap(); field.typeText(address)
        app.buttons["Save destination without enabling"].tap()
        let enable = app.buttons["Enable reviewed collector export"]
        XCTAssertTrue(scrollUntilExists(enable, in: app, maxSwipes: 6))
        enable.tap()
        app.buttons["I verified this collector — enable export"].tap()
        XCTAssertTrue(app.buttons["Disable collector export"].waitForExistence(timeout: 10))
        app.navigationBars["Tracing destination"].buttons["Diagnostics"].tap()
        app.navigationBars["Diagnostics"].buttons["Settings"].tap()
        app.navigationBars["Settings"].buttons["settings-close"].tap()
        openAwakeChat(app, echoID)
        send(app, "hello")
        XCTAssertTrue(app.staticTexts["Hello"].waitForExistence(timeout: 30))
        let dropped = try XCTUnwrap(try dispatcherFixture("dropPhoneSockets") as? [String: Any])
        XCTAssertGreaterThan(dropped["closed"] as? Int ?? 0, 0)
        let deadline = Date().addingTimeInterval(95)
        var evidence: [String: Any] = [:]
        while Date() < deadline {
            evidence = try XCTUnwrap(try dispatcherFixture("telemetryEvidence") as? [String: Any])
            let spans = evidence["spans"] as? [[String: Any]] ?? []
            let operations = Set(spans.compactMap { $0["operation"] as? String })
            if operations.isSuperset(of: ["http", "websocket", "uiAction"]) { break }
            Thread.sleep(forTimeInterval: 2)
        }
        let spans = try XCTUnwrap(evidence["spans"] as? [[String: Any]])
        let requests = try XCTUnwrap(evidence["requests"] as? [[String: Any]])
        let operations = Set(spans.compactMap { $0["operation"] as? String })
        XCTAssertTrue(operations.isSuperset(of: ["http", "websocket", "uiAction"]), "\(operations)")
        XCTAssertTrue(spans.contains { $0["parentID"] as? String != nil }, "Received spans retain parent linkage")
        for kind in ["http", "websocket"] {
            XCTAssertTrue(requests.contains { request in
                request["kind"] as? String == kind && spans.contains { span in
                    span["traceID"] as? String == request["traceID"] as? String
                        && span["spanID"] as? String == request["spanID"] as? String
                }
            }, "Desktop received \(kind) with the same exported trace/span IDs")
        }
        let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: evidence, options: [.sortedKeys]),
                                      uniformTypeIdentifier: "public.json")
        attachment.name = "Fixture desktop received OTLP spans"
        attachment.lifetime = .keepAlways; add(attachment)
    }

}
