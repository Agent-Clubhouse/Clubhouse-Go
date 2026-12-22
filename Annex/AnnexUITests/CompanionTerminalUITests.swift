import XCTest
import UIKit

/// Terminals (#182) against the preview desktop, whose fake shell echoes what's typed and answers `echo`, `pwd` and
/// `stty size`. Nothing reaches a desktop.
@MainActor
final class CompanionTerminalUITests: ReliableUITestCase {
    private func element(_ app: XCUIApplication, _ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private func screenshot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Waits for the terminal's text to contain `text`.
    @discardableResult
    private func waitForOutput(_ output: XCUIElement, containing text: String, timeout: TimeInterval = 10,
                               file: StaticString = #filePath, line: UInt = #line) -> Bool {
        let found = waitFor(output, NSPredicate(format: "value CONTAINS %@", text), timeout: timeout)
        XCTAssertTrue(found, "The terminal must show \"\(text)\"; it shows \(String(describing: output.value))", file: file, line: line)
        return found
    }

    private func openProjectTerminal(_ app: XCUIApplication) -> XCUIElement {
        let header = element(app, "open-project-preview-studio-clubhouse")
        scrollTo(header, in: app, maxSwipes: 4)
        let terminal = app.buttons["project-terminal"]
        waitAndTap(header, until: terminal, timeout: 10, "The project page must offer Terminal")
        let output = element(app, "terminal-output")
        waitAndTap(terminal, until: output, timeout: 10, "Terminal must open a full-screen terminal")
        return output
    }

    func testDoneHasAccessibleContrastOnDarkTerminal() throws {
        let app = launchApp(["--companion-preview"], attempts: 1)
        let output = openProjectTerminal(app)
        waitForOutput(output, containing: "clubhouse %")
        element(app, "terminal-keyboard").tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        screenshot(app, "Terminal Done contrast")
        try app.performAccessibilityAudit(for: .contrast) { issue in
            // Audit the reported navigation control, not selectable ANSI output.
            guard let element = issue.element else { return false }
            return element.identifier != "terminal-done" && element.label != "Close"
        }
    }

    func testCloseKeepsCustomTerminalForegroundContrast() throws {
        // A dark purple app accent deliberately differs from the terminal's bright green text.
        let colors = ##"{"base":"#05080b","text":"#b0ffb0","accent":"#27002f","surface0":"#101419"}"##
        let app = launchApp(["--companion-preview", "--companion-preview-dark"],
                            environment: ["CLUBHOUSE_PREVIEW_THEME": colors], attempts: 1)
        let output = openProjectTerminal(app)
        waitForOutput(output, containing: "clubhouse %")
        element(app, "terminal-keyboard").tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        let close = element(app, "terminal-done")
        XCTAssertEqual(close.label, "Close")
        XCTAssertGreaterThanOrEqual(close.frame.width, 44)
        XCTAssertGreaterThanOrEqual(close.frame.height, 44)
        if ProcessInfo.processInfo.environment["CLUBHOUSE_CAPTURE_SHEET_CHROME"] == "1" {
            screenshot(app, "Private custom terminal Close contrast")
        }
        try app.performAccessibilityAudit(for: .contrast) { issue in
            guard let element = issue.element else { return false }
            return element.identifier != "terminal-done" && element.label != "Close"
        }
        close.tap()
        XCTAssertTrue(output.waitForNonExistence(timeout: 5))
    }

    func testDraggingOutputDismissesKeyboardAndKeepsInputAndSelection() {
        let app = launchApp(["--companion-preview"], attempts: 1)
        let output = openProjectTerminal(app)
        waitForOutput(output, containing: "clubhouse %")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        app.typeText("echo before gesture\n")
        waitForOutput(output, containing: "\nbefore gesture\n")
        let start = output.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.92))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.1)
        screenshot(app, "Terminal swipe-down keyboard dismissal")
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), "Dragging terminal output dismisses its input keyboard")
        output.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        app.typeText("echo after gesture\n")
        waitForOutput(output, containing: "\nafter gesture\n")
        output.press(forDuration: 1.2)
        XCTAssertTrue(app.menuItems["Copy"].waitForExistence(timeout: 5) || app.buttons["Copy"].exists)
    }

    func testProjectTerminalEchoesTypingAndOffersTheKeyBar() {
        let app = launchApp(["--companion-preview"])
        let output = openProjectTerminal(app)
        XCTAssertTrue(app.navigationBars["Clubhouse"].waitForExistence(timeout: 5), "The terminal is titled with its project")
        waitForOutput(output, containing: "Preview shell")
        waitForOutput(output, containing: "clubhouse %")

        for key in ["esc", "tab", "ctrl", "interrupt", "left", "up", "down", "right", "|", "~", "/"] {
            XCTAssertTrue(element(app, "terminal-key-\(key)").exists, "The key bar offers \(key)")
        }
        XCTAssertTrue(element(app, "terminal-paste").exists, "The key bar offers Paste")
        let ctrl = element(app, "terminal-key-ctrl")
        ctrl.tap()
        XCTAssertTrue(ctrl.isSelected, "Ctrl stays down for the next key")
        ctrl.tap()
        XCTAssertFalse(ctrl.isSelected, "Tapping Ctrl again releases it")

        // The keyboard comes up with the terminal; typing goes straight to the shell, which echoes it.
        app.typeText("echo hello from the phone\n")
        // The echoed command may wrap at the phone's width; its output is on a line of its own.
        waitForOutput(output, containing: "\nhello from the phone\n")
        app.typeText("pwd\n")
        waitForOutput(output, containing: "/Users/river/clubhouse")

        // ⌃C interrupts the line, and symbols from the bar go in as typed.
        app.typeText("sleep")
        element(app, "terminal-key-interrupt").tap()
        waitForOutput(output, containing: "sleep^C")
        element(app, "terminal-key-~").tap()
        element(app, "terminal-key-|").tap()
        app.typeText("\n")
        waitForOutput(output, containing: "command not found: ~|")

        screenshot(app, "Project terminal")

        // Long-pressing selects the output for copying.
        output.press(forDuration: 1.2)
        XCTAssertTrue(app.menuItems["Copy"].waitForExistence(timeout: 5) || app.buttons["Copy"].exists, "The output can be selected and copied")

        waitAndTap(element(app, "terminal-menu"), until: app.buttons["Copy all"], timeout: 5)
        app.buttons["Copy all"].tap()
        waitAndTap(app.buttons["terminal-done"], untilGone: output, timeout: 5, "Done closes the terminal")
    }

    /// #1354: the drawn keys are compact, but each takes taps over at least 44 × 44 pt.
    func testEveryTerminalKeyHasAFullSizeHitArea() {
        let app = launchApp(["--companion-preview"], attempts: 1)
        let output = openProjectTerminal(app)
        waitForOutput(output, containing: "clubhouse %")
        let keys = ["esc", "tab", "ctrl", "interrupt", "left", "up", "down", "right", "|", "~", "/", "-", "*", "$", "&", ">"]
        for identifier in keys.map({ "terminal-key-\($0)" }) + ["terminal-paste", "terminal-keyboard"] {
            let key = element(app, identifier)
            XCTAssertTrue(key.exists, "The key bar offers \(identifier)")
            XCTAssertGreaterThanOrEqual(key.frame.width, 44, "\(identifier) is \(key.frame.size)")
            XCTAssertGreaterThanOrEqual(key.frame.height, 44, "\(identifier) is \(key.frame.size)")
        }
    }

    /// A login round trip with an invented address: the shell prints a long wrapped URL, Links lists it, Open shows it in
    /// the in-app browser, and Done returns to the same shell, which still echoes, with the keyboard and Paste usable.
    func testLinksOpenInTheInAppBrowserAndReturnToTheSameShell() {
        let app = launchApp(["--companion-preview"], attempts: 1)
        let output = openProjectTerminal(app)
        waitForOutput(output, containing: "clubhouse %")
        XCTAssertFalse(element(app, "terminal-links").exists, "No Links action before the terminal has shown a link")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        app.typeText("echo before login\n")
        waitForOutput(output, containing: "\nbefore login\n")
        app.typeText("links\n")
        waitForOutput(output, containing: "Paste code here")
        let links = element(app, "terminal-links")
        XCTAssertTrue(links.waitForExistence(timeout: 5), "A shown link adds the Links action")
        screenshot(app, "Terminal with Links action")
        links.tap()
        let open = element(app, "terminal-link-open-0")
        XCTAssertTrue(open.waitForExistence(timeout: 5), "Links offers Open for the address")
        XCTAssertTrue(element(app, "terminal-link-copy-0").exists, "Links offers Copy for the address")
        let shown = element(app, "terminal-link-text-0")
        XCTAssertTrue((shown.label).hasPrefix("https://claude.example.test/oauth/authorize?code=true&client_id=SYNTH"), "The address is shown as printed: \(shown.label)")
        XCTAssertTrue(shown.label.hasSuffix("SYNTHCHALLENGE0123456789abcdefghijklmnopqrs"), "The whole wrapped address is listed")
        screenshot(app, "Links sheet")
        open.tap()
        // The in-app browser covers the app; the page itself can't load an invented address, and that's fine.
        // Safari's own bar and Done button (identifier "Close"); the terminal's Done is a different control.
        XCTAssertTrue(element(app, "TopBrowserBar").waitForExistence(timeout: 15), "Open shows the address in the in-app browser")
        let done = element(app, "TopBrowserBar").buttons["Close"]
        XCTAssertTrue(done.waitForExistence(timeout: 5), "The in-app browser has its Done button")
        XCTAssertEqual(app.state, .runningForeground, "The app stays in the foreground")
        XCTAssertFalse(element(app, "terminal-output").isHittable, "The browser covers the terminal")
        screenshot(app, "In-app browser")
        done.tap()
        XCTAssertTrue(output.waitForExistence(timeout: 10), "Dismissing the browser returns to the terminal")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "The keyboard comes back with the terminal")
        XCTAssertTrue(element(app, "terminal-paste").isEnabled, "Paste is usable again")
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Reconnecting")).firstMatch.exists)
        // The same shell: it still has the earlier command's output and still takes input.
        waitForOutput(output, containing: "\nbefore login\n")
        app.typeText("echo SYNTH-CODE-1234\n")
        waitForOutput(output, containing: "\nSYNTH-CODE-1234\n")
        XCTAssertFalse((output.value as? String ?? "").contains("new shell"), "No new shell was started")
        screenshot(app, "Back in the same shell")
    }

    func testPasteButtonSendsBytesWithKeyboardShownAndHidden() {
        let app = launchApp(["--companion-preview", "--companion-preview-terminal-input-audit"])
        let output = openProjectTerminal(app)
        waitForOutput(output, containing: "clubhouse %")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        UIPasteboard.general.string = "A\nB\r\nC"
        let paste = element(app, "terminal-paste")
        XCTAssertTrue(waitFor(paste, NSPredicate(format: "enabled == true"), timeout: 5))
        XCTAssertTrue(paste.isHittable)
        screenshot(app, "Paste enabled with keyboard")
        paste.tap()
        waitForOutput(output, containing: "INPUT_BYTES=410d420d43")
        element(app, "terminal-keyboard").tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        UIPasteboard.general.string = "D\nE"
        XCTAssertTrue(paste.isEnabled && paste.isHittable)
        screenshot(app, "Paste enabled without keyboard")
        paste.tap()
        waitForOutput(output, containing: "INPUT_BYTES=440d45")
        XCTAssertFalse(app.alerts.firstMatch.exists, "System Paste must not ask for clipboard permission")
    }

    func testLongPressOffersPasteAndSendsBytes() {
        let app = launchApp(["--companion-preview", "--companion-preview-terminal-input-audit"])
        let output = openProjectTerminal(app)
        waitForOutput(output, containing: "clubhouse %")
        UIPasteboard.general.string = "menu\npaste"
        output.press(forDuration: 1.2)
        screenshot(app, "Terminal long press")
        let paste = app.menuItems["Paste"]
        XCTAssertTrue(paste.waitForExistence(timeout: 5), "Long-pressing terminal output offers Paste")
        XCTAssertEqual(app.menuItems.matching(identifier: "Paste").count, 1)
        paste.tap()
        waitForOutput(output, containing: "INPUT_BYTES=6d656e750d7061737465")
        XCTAssertFalse(app.alerts.firstMatch.exists, "The system Paste action grants clipboard access")
    }

    func testRefusedPasteExplainsAndLeavesTerminalUsable() {
        let app = launchApp(["--companion-preview", "--companion-preview-terminal-input-audit"])
        let output = openProjectTerminal(app)
        waitForOutput(output, containing: "clubhouse %")
        UIPasteboard.general.string = "REFUSE"
        element(app, "terminal-paste").tap()
        let status = element(app, "terminal-status")
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        XCTAssertTrue(status.label.contains("Some text may already have been sent"))
        screenshot(app, "Refused paste explains partial input")
        XCTAssertTrue(element(app, "terminal-paste").isEnabled)
        app.buttons["Dismiss"].tap()
        UIPasteboard.general.string = "fresh"
        element(app, "terminal-paste").tap()
        waitForOutput(output, containing: "INPUT_BYTES=6672657368")
    }

    func testTerminalFollowsRotation() {
        let app = launchApp(["--companion-preview"])
        let output = openProjectTerminal(app)
        waitForOutput(output, containing: "clubhouse %")
        app.typeText("stty size\n")
        waitForOutput(output, containing: "stty size\n")
        let portrait = String(describing: output.value)
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        // Let the rotation and the debounced resize settle before asking again.
        _ = waitFor(app.windows.firstMatch, NSPredicate(format: "frame.size.width > frame.size.height"), timeout: 5)
        sleep(1)
        app.typeText("stty size\n")
        let changed = waitFor(output, NSPredicate { value, _ in
            guard let text = (value as? XCUIElement)?.value as? String else { return false }
            let sizes = text.components(separatedBy: "\n").filter { $0.range(of: #"^\d+ \d+$"#, options: .regularExpression) != nil }
            return sizes.count >= 2 && sizes[0] != sizes[1]
        }, timeout: 10)
        XCTAssertTrue(changed, "Rotating resizes the shell; before: \(portrait), after: \(String(describing: output.value))")
        screenshot(app, "Terminal in landscape")
    }

    func testAgentMenusOpenItsShellAndATerminalAgentShowsItsOwnTerminal() {
        let app = launchApp(["--companion-preview", "--companion-preview-terminal-agent"])
        let river = element(app, "agent-preview-studio-river")
        XCTAssertTrue(scrollUntilExists(river, in: app) && scrollTo(river, in: app), "River's row must be on screen")
        let terminal = app.buttons["Terminal"]
        longPressUntilMenu(river, shows: terminal, "The long-press menu offers Terminal")
        let output = element(app, "terminal-output")
        waitAndTap(terminal, until: output, timeout: 10)
        waitForOutput(output, containing: "river %")
        app.typeText("pwd\n")
        waitForOutput(output, containing: "/Users/river/clubhouse/.clubhouse/agents/river")
        XCTAssertTrue(app.navigationBars["River"].exists, "An agent's shell is titled with the agent")
        waitAndTap(app.buttons["terminal-done"], untilGone: output, timeout: 5)

        // A terminal-mode agent's chat is its own terminal, not the "runs in a terminal" notice.
        for _ in 0..<3 { app.swipeDown(velocity: .fast) }
        let sequoia = element(app, "agent-preview-studio-sequoia")
        XCTAssertTrue(scrollUntilExists(sequoia, in: app) && scrollTo(sequoia, in: app), "Sequoia's row must be on screen")
        waitAndTap(sequoia, until: output, timeout: 10, "Sequoia's chat shows its terminal")
        waitForOutput(output, containing: "Welcome to Claude Code")
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "runs in a terminal on your desktop")).firstMatch.exists)
        XCTAssertTrue(element(app, "terminal-key-interrupt").exists, "The agent's terminal takes input")
        screenshot(app, "Terminal agent")

        // The chat ⋯ menu opens a shell in the agent's worktree.
        let actions = app.navigationBars.buttons["Conversation actions"]
        waitAndTap(actions, until: terminal, timeout: 5, "The chat menu offers Terminal")
    }
}
