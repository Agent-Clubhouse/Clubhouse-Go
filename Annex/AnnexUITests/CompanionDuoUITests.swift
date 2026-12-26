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
