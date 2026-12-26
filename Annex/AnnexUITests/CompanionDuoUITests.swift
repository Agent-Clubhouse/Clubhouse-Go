import XCTest
import UIKit

@MainActor final class CompanionDuoUITests: ReliableUITestCase {
    /// Report all the shortfalls in a pane together. Gesture and navigation
    /// failures still stop the test before interacting with the wrong screen.
    private func checkTargets(_ controls: [(XCUIElement, String)]) {
        let previous = continueAfterFailure
        continueAfterFailure = true
        defer { continueAfterFailure = previous }
        for (element, name) in controls { assertMinimumTarget(element, name) }
    }

    /// Compare the actual glyph and its backing inside the glass rim. The
    /// center crop is independent of the active display's scale and rotation.
    private func checkContrast(_ button: XCUIElement) throws {
        let image = try XCTUnwrap(button.screenshot().image.cgImage)
        let pixels = try XCTUnwrap(HeaderContrastPixels(image))
        let radius = CGFloat(min(image.width, image.height)) / 4
        let center = CGRect(x: CGFloat(image.width) / 2 - radius, y: CGFloat(image.height) / 2 - radius,
                            width: radius * 2, height: radius * 2)
        let sample = try XCTUnwrap(pixels.sample(center, scale: 1, lightLabels: true))
        let measurement = XCTAttachment(string: "\(button.label) glyph contrast \(sample.contrast)")
        measurement.lifetime = .keepAlways
        add(measurement)
        XCTAssertGreaterThanOrEqual(sample.contrast, 3, button.label)
    }

    func testHomeScopeSurvivesFoldingAndProjectBrowsingKeepsOneChat() throws {
        #if compiler(>=6.4.4) && targetEnvironment(simulator)
        guard #available(iOS 27.3, *), let hinge = XCUIDevice.shared.hinge else {
            throw XCTSkip("Requires an iPhone Duo simulator")
        }
        let initial = hinge.angle
        defer { hinge.angle = initial }
        hinge.angle = .pi
        let app = launchApp(["--companion-preview", "--companion-preview-start-home", "--companion-preview-hide-banner",
                             "--companion-preview-light"], attempts: 1)
        let offline = app.buttons["desktop-chip-host-preview-laptop"]
        let newAgent = app.navigationBars.buttons["New agent"]
        XCTAssertTrue(offline.waitForExistence(timeout: 15))
        offline.tap()
        XCTAssertTrue(newAgent.wait(for: \.isEnabled, toEqual: false, timeout: 5))
        capture(app, "11-unfolded-offline")
        // Home owns this selection as local @State. A replacement TabView
        // would silently revert it to All even with the same navigation path.
        let chip = app.buttons["desktop-chip-host-preview-studio"]
        XCTAssertTrue(chip.waitForExistence(timeout: 15))
        chip.tap()
        XCTAssertTrue(chip.isSelected)
        XCTAssertTrue(newAgent.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        let wide = app.frame.width
        hinge.angle = 0
        XCTAssertTrue(waitFor(app, NSPredicate { _, _ in app.frame.width < wide && chip.exists && chip.isSelected }, timeout: 15))
        hinge.angle = .pi
        XCTAssertTrue(waitFor(app, NSPredicate { _, _ in app.frame.width == wide && chip.exists && chip.isSelected }, timeout: 15))
        let river = element(app, "agent-preview-studio-river")
        let composer = element(app, "companion-composer")
        waitAndTap(river, until: composer)
        river.tap()
        XCTAssertTrue(river.isHittable)
        XCTAssertTrue(composer.isHittable)
        XCTAssertEqual(app.buttons.matching(identifier: "companion-chat-header").count, 1)
        let project = element(app, "open-project-preview-studio-clubhouse")
        if !project.exists || !project.isHittable { river.swipeUp(velocity: .slow) }
        let options = app.buttons["project-page-options"]
        waitAndTap(project, until: options)
        XCTAssertTrue(composer.isHittable)
        XCTAssertLessThan(options.frame.maxX, composer.frame.minX)
        capture(app, "08-unfolded-project-chat")

        // A project shell is a full-screen cover, distinct from an inline
        // agent shell in the selected conversation.
        let output = element(app, "terminal-output")
        waitAndTap(app.buttons["project-terminal"], until: output)
        XCTAssertTrue(waitFor(output, NSPredicate(format: "value CONTAINS %@", "clubhouse %"), timeout: 10))
        capture(app, "12-unfolded-project-terminal")
        XCTAssertGreaterThan(output.frame.width, wide * 0.75)
        XCTAssertFalse(options.exists && options.isHittable)
        waitAndTap(app.buttons["terminal-done"], untilGone: output)
        XCTAssertTrue(options.isHittable && composer.isHittable)
        #else
        throw XCTSkip("Requires Xcode 27.3 and an iPhone Duo simulator")
        #endif
    }

    func testDispatcherAndReviewOwnTheUnfoldedScene() throws {
        #if compiler(>=6.4.4) && targetEnvironment(simulator)
        guard #available(iOS 27.3, *), let hinge = XCUIDevice.shared.hinge else {
            throw XCTSkip("Requires an iPhone Duo simulator")
        }
        let initial = hinge.angle
        defer { hinge.angle = initial }
        hinge.angle = .pi
        let app = launchApp(["--companion-preview", "--companion-preview-dispatcher", "--companion-preview-start-home",
                             "--companion-preview-hide-banner"], attempts: 1)
        let home = app.buttons["desktop-chip-all"]
        XCTAssertTrue(home.waitForExistence(timeout: 15))
        // XCTest can report the application's unrotated frame for the inner
        // display. The book posture uses the longer edge for each full page.
        let sceneWidth = max(app.frame.width, app.frame.height)
        let close = app.buttons["companion-dispatcher-close"]
        waitAndTap(companionDispatcherLauncher(in: app), until: close)
        XCTAssertTrue(close.wait(for: \.isHittable, toEqual: true, timeout: 10))
        let transcript = app.scrollViews.matching(identifier: "companion-transcript").firstMatch
        XCTAssertTrue(transcript.waitForExistence(timeout: 10))
        XCTAssertGreaterThan(transcript.frame.width, sceneWidth * 0.95)
        XCTAssertFalse(home.exists && home.isHittable)
        XCTAssertFalse(app.tabBars.firstMatch.exists && app.tabBars.firstMatch.isHittable)
        XCTAssertTrue(element(app, "companion-composer").isHittable)
        capture(app, "09-unfolded-dispatcher")
        waitAndTap(close, untilGone: close)
        XCTAssertTrue(home.wait(for: \.isHittable, toEqual: true, timeout: 10))

        let done = app.buttons["review-done"]
        waitAndTap(element(app, "companion-open-review"), until: done)
        XCTAssertTrue(done.wait(for: \.isHittable, toEqual: true, timeout: 10))
        // Measure the presented content. The system can inset or reposition
        // toolbar items independently of the full-screen presentation.
        XCTAssertTrue(transcript.waitForExistence(timeout: 10))
        capture(app, "10-unfolded-review")
        XCTAssertGreaterThan(transcript.frame.width, sceneWidth * 0.95)
        XCTAssertFalse(home.exists && home.isHittable)
        waitAndTap(done, untilGone: done)
        XCTAssertTrue(home.wait(for: \.isHittable, toEqual: true, timeout: 10))
        #else
        throw XCTSkip("Requires Xcode 27.3 and an iPhone Duo simulator")
        #endif
    }

    func testFoldUnfoldAndInspectWithoutLosingChat() throws {
        #if compiler(>=6.4.4) && targetEnvironment(simulator)
        guard #available(iOS 27.3, *), let hinge = XCUIDevice.shared.hinge else {
            throw XCTSkip("Requires an iPhone Duo simulator")
        }
        let initial = hinge.angle
        defer { hinge.angle = initial }
        hinge.angle = 0
        let app = launchApp(["--companion-preview", "--companion-preview-light", "--companion-preview-hide-banner",
                             "--companion-preview-start-home"], attempts: 1)
        let river = element(app, "agent-preview-studio-river")
        let composer = element(app, "companion-composer")
        XCTAssertTrue(river.waitForExistence(timeout: 15))
        XCTAssertTrue(scrollTo(river, in: app))
        waitAndTap(river, until: composer)
        XCTAssertTrue(element(app, "companion-transcript").waitForExistence(timeout: 10))
        let foldedWidth = app.frame.width
        capture(app, "01-folded-chat")
        XCTAssertFalse(river.exists && river.isHittable)
        hinge.angle = .pi
        XCTAssertTrue(waitFor(app, NSPredicate { _, _ in
            app.frame.width > foldedWidth && river.exists && river.isHittable && composer.exists && composer.isHittable
        }, timeout: 20))
        capture(app, "02-unfolded-conversation")
        XCTAssertLessThan(river.frame.maxX, composer.frame.minX)
        let header = element(app, "companion-chat-header")
        let actions = element(app, "conversation-actions-menu")
        XCTAssertTrue(header.isHittable && actions.isHittable)
        checkTargets([(river, "Agent"), (header, "Chat header"), (actions, "Chat actions"),
                      (app.navigationBars.buttons["Settings"], "Settings"),
                      (app.navigationBars.buttons["New agent"], "New agent"),
                      (element(app, "companion-open-review"), "Review"),
                      (element(app, "project-sort-menu"), "Sort projects"),
                      (app.buttons["Review details"], "Approval details")])
        XCTAssertGreaterThan(header.frame.width, 44, "Leave space for the River name pill")
        XCTAssertLessThan(header.frame.maxX, actions.frame.minX)
        try checkContrast(app.navigationBars.buttons["New agent"])
        app.scrollViews["companion-transcript"].swipeDown(velocity: .slow)
        capture(app, "06-unfolded-transcript")

        hinge.angle = .pi * 0.72
        XCTAssertTrue(actions.wait(for: \.isHittable, toEqual: true, timeout: 10))
        let terminal = app.buttons["Terminal"]
        waitAndTap(actions, until: terminal)
        let output = element(app, "terminal-output")
        waitAndTap(terminal, until: output)
        XCTAssertTrue(waitFor(output, NSPredicate(format: "value CONTAINS %@", "river %"), timeout: 10))
        // The preview service handles these locally. A restarted session
        // would lose the directory listing on the next fold.
        app.typeText("pwd\nls\n")
        let listing = NSPredicate(format: "value CONTAINS %@", "Package.swift")
        XCTAssertTrue(waitFor(output, listing, timeout: 10))
        if app.keyboards.firstMatch.exists {
            element(app, "terminal-keyboard").tap()
            XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        }
        capture(app, "03-partial-terminal")
        XCTAssertLessThan(output.frame.maxX, composer.frame.minX)
        let close = element(app, "terminal-done")
        checkTargets([(close, "Close"), (element(app, "terminal-menu"), "Terminal actions"),
                      (element(app, "terminal-keyboard"), "Terminal keyboard"),
                      (element(app, "terminal-key-esc"), "Terminal Escape")])
        try checkContrast(close)
        hinge.angle = 0
        XCTAssertTrue(waitFor(app, NSPredicate { _, _ in app.frame.width == foldedWidth && close.isHittable }, timeout: 20))
        XCTAssertTrue(waitFor(output, listing, timeout: 10))
        hinge.angle = .pi
        XCTAssertTrue(waitFor(app, NSPredicate { _, _ in app.frame.width > foldedWidth && composer.isHittable }, timeout: 20))
        XCTAssertTrue(waitFor(output, listing, timeout: 10))
        waitAndTap(close, untilGone: output)
        XCTAssertTrue(river.isHittable && composer.isHittable)
        hinge.angle = 0
        XCTAssertTrue(waitFor(app, NSPredicate { _, _ in app.frame.width == foldedWidth && composer.exists && composer.isHittable }, timeout: 20))
        XCTAssertFalse(river.exists && river.isHittable)
        #else
        throw XCTSkip("Requires Xcode 27.3 and an iPhone Duo simulator")
        #endif
    }

    func testArtifactInspectorKeepsWorksheetAcrossRotationAndFold() throws {
        #if compiler(>=6.4.4) && targetEnvironment(simulator)
        guard #available(iOS 27.3, *), let hinge = XCUIDevice.shared.hinge else {
            throw XCTSkip("Requires an iPhone Duo simulator")
        }
        let initial = hinge.angle
        defer { hinge.angle = initial }
        hinge.angle = .pi
        let app = launchApp(["--companion-preview", "--companion-preview-start-home", "--companion-preview-hide-banner",
                             "--companion-preview-dark"], attempts: 1)
        let river = element(app, "agent-preview-studio-river")
        XCTAssertTrue(river.waitForExistence(timeout: 15))
        XCTAssertTrue(scrollTo(river, in: app))
        let composer = element(app, "companion-composer")
        waitAndTap(river, until: composer)
        let artifacts = app.buttons["Artifacts"]
        waitAndTap(element(app, "conversation-actions-menu"), until: artifacts)
        let tides = app.buttons["artifact-row-tides"]
        waitAndTap(artifacts, until: tides)
        let close = app.buttons["artifact-list-close"]
        XCTAssertTrue(close.wait(for: \.isHittable, toEqual: true, timeout: 5))
        assertMinimumTarget(close, "Close artifacts")
        try checkContrast(close)
        XCTAssertLessThan(tides.frame.maxX, composer.frame.minX)
        waitAndTap(tides, until: app.staticTexts["Worksheet connected · Ready to save"], timeout: 20)
        XCTAssertTrue(composer.isHittable)
        let title = app.buttons["artifact-title"]
        XCTAssertLessThan(title.frame.maxX, composer.frame.minX)
        let shot = XCTAttachment(data: XCUIScreen.main.screenshot().pngRepresentation, uniformTypeIdentifier: "public.png")
        shot.name = "09-duo-artifact-split"
        shot.lifetime = .keepAlways
        add(shot)

        // An unsaved change lives only in the mounted web view.
        let time = app.staticTexts["1 PM"]
        let later = app.buttons["Later"]
        if !later.isHittable { app.webViews["agent-artifact-web"].swipeUp(velocity: .slow) }
        XCTAssertTrue(later.wait(for: \.isHittable, toEqual: true, timeout: 5))
        waitAndTap(later, until: time)
        let wide = app.frame.width
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        XCTAssertTrue(waitFor(app, NSPredicate { _, _ in app.frame.height > app.frame.width && time.exists }, timeout: 15))
        XCTAssertLessThan(title.frame.maxY, composer.frame.minY)
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(waitFor(app, NSPredicate { _, _ in app.frame.width == wide && time.exists }, timeout: 15))
        hinge.angle = 0
        XCTAssertTrue(waitFor(app, NSPredicate { _, _ in app.frame.width < wide && time.exists }, timeout: 20))
        hinge.angle = .pi
        XCTAssertTrue(waitFor(app, NSPredicate { _, _ in app.frame.width == wide && time.exists && composer.isHittable }, timeout: 20))
        waitAndTap(app.buttons["Back to artifacts"], until: close)
        waitAndTap(close, untilGone: tides)
        XCTAssertTrue(river.isHittable && composer.isHittable)
        #else
        throw XCTSkip("Requires Xcode 27.3 and an iPhone Duo simulator")
        #endif
    }

    func testFileInspectorAcrossDivision() throws {
        #if compiler(>=6.4.4) && targetEnvironment(simulator)
        guard #available(iOS 27.3, *), let hinge = XCUIDevice.shared.hinge else {
            throw XCTSkip("Requires an iPhone Duo simulator")
        }
        let initial = hinge.angle
        defer { hinge.angle = initial }
        hinge.angle = .pi
        let app = launchApp(["--companion-preview", "--companion-preview-hide-banner", "--companion-preview-content-acceptance",
                             "--companion-preview-markdown-files"], attempts: 1)
        let river = element(app, "agent-preview-studio-river")
        XCTAssertTrue(river.waitForExistence(timeout: 15))
        XCTAssertTrue(scrollTo(river, in: app))
        let composer = element(app, "companion-composer")
        waitAndTap(river, until: composer)
        let file = app.buttons.matching(identifier: "companion-content-link").matching(NSPredicate(format: "label == 'phone-notes.md'")).firstMatch
        XCTAssertTrue(file.waitForExistence(timeout: 10))
        waitAndTap(file, until: app.staticTexts["Phone notes"])
        capture(app, "04-unfolded-file")
        XCTAssertLessThan(app.staticTexts["Phone notes"].frame.maxX, composer.frame.minX)
        XCTAssertFalse(river.exists && river.isHittable)
        let close = element(app, "companion-preview-done")
        checkTargets([(close, "Close"), (element(app, "companion-markdown-file-copy"), "Copy preview"),
                      (app.buttons.matching(identifier: "companion-content-details").firstMatch, "Load file details")])
        let wide = app.frame.width
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        XCTAssertTrue(waitFor(app, NSPredicate { _, _ in app.frame.height > app.frame.width && close.exists }, timeout: 15))
        capture(app, "07-stacked-file")
        XCTAssertLessThan(app.staticTexts["Phone notes"].frame.maxY, composer.frame.minY)
        XCTAssertTrue(close.isHittable)
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(waitFor(app, NSPredicate { _, _ in app.frame.width == wide }, timeout: 15))
        hinge.angle = 0
        XCTAssertTrue(waitFor(app, NSPredicate { _, _ in app.frame.width < wide && close.exists }, timeout: 20))
        capture(app, "05-folded-file")
        XCTAssertTrue(close.isHittable)
        XCTAssertTrue(app.staticTexts["Phone notes"].exists)
        waitAndTap(close, untilGone: close)
        XCTAssertTrue(composer.wait(for: \.isHittable, toEqual: true, timeout: 10))
        hinge.angle = .pi
        XCTAssertTrue(river.waitForExistence(timeout: 15))
        XCTAssertTrue(river.isHittable && composer.isHittable)
        #else
        throw XCTSkip("Requires Xcode 27.3 and an iPhone Duo simulator")
        #endif
    }
}
