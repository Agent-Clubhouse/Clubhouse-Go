import XCTest
import CryptoKit

@MainActor final class CompanionHTMLPreviewUITests: ReliableUITestCase {
    private func launchGallery() -> XCUIApplication {
        launchApp(["--companion-preview", "--companion-preview-html-sandbox", "--companion-preview-html-gallery"], attempts: 1)
    }
    private func open(_ name: String, app: XCUIApplication) {
        let link = app.buttons[name]
        XCTAssertTrue(link.waitForExistence(timeout: 10)); XCTAssertTrue(scrollTo(link, in: app))
        waitAndTap(link, until: app.segmentedControls["companion-html-mode"])
    }
    private func showInformation(_ app: XCUIApplication) {
        app.buttons["companion-html-info"].tap()
        XCTAssertTrue(app.staticTexts["companion-html-remote-disabled"].waitForExistence(timeout: 5))
    }
    private func safeChatBand(in app: XCUIApplication) -> (top: CGFloat, bottom: CGFloat) {
        let navMaxY = app.navigationBars.firstMatch.exists ? app.navigationBars.firstMatch.frame.maxY : 0
        let composer = app.descendants(matching: .any).matching(identifier: "companion-composer").firstMatch
        let composerMinY = composer.exists ? composer.frame.minY : app.frame.maxY
        return (navMaxY + 12, composerMinY - 12)
    }
    private func revealChatChip(_ chip: XCUIElement, in app: XCUIApplication) -> Bool {
        // Conversations open at the latest message (#959), so earlier HTML cards sit above the viewport
        // and cards near the bottom can be partially covered by the floating composer while still isHittable.
        func unobstructed(_ band: (top: CGFloat, bottom: CGFloat)) -> Bool {
            guard chip.exists && chip.isHittable else { return false }
            let frame = chip.frame
            guard !frame.isEmpty else { return false }
            return min(frame.maxY, band.bottom) - max(frame.minY, band.top) >= 44
                && frame.midY >= band.top && frame.midY <= band.bottom
        }
        for _ in 0..<12 {
            let band = safeChatBand(in: app)
            if unobstructed(band) { return true }
            let center = (band.top + band.bottom) / 2
            let dy: CGFloat
            if chip.exists && !chip.frame.isEmpty {
                dy = max(-220, min(220, center - chip.frame.midY))
            } else {
                dy = 200
            }
            guard abs(dy) >= 8 else { break }
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: dy)))
        }
        let band = safeChatBand(in: app)
        return chip.exists && chip.isHittable && min(chip.frame.maxY, band.bottom) - max(chip.frame.minY, band.top) >= 44
    }
    private func tapChatChip(_ chip: XCUIElement, until expected: XCUIElement, in app: XCUIApplication) {
        let band = safeChatBand(in: app)
        let frame = chip.frame
        let visibleTop = max(frame.minY, band.top)
        let visibleBottom = min(frame.maxY, band.bottom)
        if visibleBottom - visibleTop >= 24 {
            let point = CGPoint(x: frame.midX, y: (visibleTop + visibleBottom) / 2)
            for _ in 0..<3 {
                if expected.exists { return }
                app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x, dy: point.y)).tap()
                if expected.waitForExistence(timeout: 10) { return }
            }
        }
        waitAndTap(chip, until: expected)
    }
    func testRenderedHTMLCardsInLightDarkAndXXXL() {
        for extra in [["--companion-preview-light"], ["--companion-preview-theme-mocha"],
                      ["--companion-preview-light", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]] {
            let app = launchApp(["--companion-preview", "--companion-preview-content-acceptance", "--companion-preview-html-chat", "--companion-preview-html-sandbox"] + extra, attempts: 1)
            let river = app.descendants(matching: .any).matching(identifier: "agent-preview-studio-river").firstMatch
            XCTAssertTrue(scrollUntilExists(river, in: app) && scrollTo(river, in: app))
            waitAndTap(river, until: app.descendants(matching: .any).matching(identifier: "companion-composer").firstMatch)
            let card = app.buttons.matching(identifier: "companion-content-link").matching(NSPredicate(format: "label CONTAINS %@", "c-inline-report.html")).firstMatch
            XCTAssertTrue(card.waitForExistence(timeout: 10)); XCTAssertTrue(revealChatChip(card, in: app))
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Preview of c-inline-report.html"), object: card)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 15), .completed)
            assertMinimumTarget(card, "HTML card")
            capture(app, "Rendered HTML card \(extra.joined(separator: " "))")
            tapChatChip(card, until: app.segmentedControls["companion-html-mode"], in: app)
            XCTAssertTrue(app.webViews.firstMatch.staticTexts["Self-contained report"].waitForExistence(timeout: 10))
            app.terminate()
        }
    }
    func testCompactPreviewAreaAndAccessibleInfo() {
        XCUIDevice.shared.orientation = .portrait
        for extra in [[], ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]] {
            let app = launchApp(["--companion-preview", "--companion-preview-content-acceptance", "--companion-preview-html-chat", "--companion-preview-html-sandbox"] + extra, attempts: 1)
            let river = app.descendants(matching: .any).matching(identifier: "agent-preview-studio-river").firstMatch
            XCTAssertTrue(scrollUntilExists(river, in: app) && scrollTo(river, in: app))
            waitAndTap(river, until: app.descendants(matching: .any).matching(identifier: "companion-composer").firstMatch)
            let chip = app.buttons.matching(identifier: "companion-content-link").matching(NSPredicate(format: "label CONTAINS %@", "c-inline-report.html")).firstMatch
            XCTAssertTrue(chip.waitForExistence(timeout: 10)); XCTAssertTrue(revealChatChip(chip, in: app))
            tapChatChip(chip, until: app.navigationBars["c-inline-report.html"], in: app)
            let page = app.webViews.firstMatch
            XCTAssertTrue(page.waitForExistence(timeout: 10))
            XCTAssertTrue(page.staticTexts["Self-contained report"].waitForExistence(timeout: 15))
            let info = app.buttons["companion-html-info"]
            XCTAssertTrue(info.exists)
            XCTAssertEqual(info.label, "HTML preview information and actions")
            assertMinimumTarget(info, "HTML preview information")
            let contentHeight = app.windows.firstMatch.frame.maxY - app.navigationBars["c-inline-report.html"].frame.maxY - 34
            XCTAssertGreaterThanOrEqual(page.frame.height / contentHeight, 0.85)
            capture(app, "Compact HTML preview \(extra.isEmpty ? "default" : "XXXL")")
            info.tap()
            XCTAssertTrue(app.staticTexts["companion-html-remote-disabled"].waitForExistence(timeout: 5))
            let browser = app.buttons["companion-html-full-view"]
            XCTAssertTrue(scrollTo(browser, in: app))
            XCTAssertTrue(browser.label.contains("leaves the sandbox"))
            capture(app, "HTML information and actions")
            app.terminate()
        }
    }
    func testMatchingHTMLChatPreviewsAndExactSources() {
        let app = launchApp(["--companion-preview", "--companion-preview-content-acceptance", "--companion-preview-html-chat", "--companion-preview-html-sandbox"], attempts: 1)
        let river = app.descendants(matching: .any).matching(identifier: "agent-preview-studio-river").firstMatch
        XCTAssertTrue(river.waitForExistence(timeout: 15)); XCTAssertTrue(scrollTo(river, in: app))
        waitAndTap(river, until: app.descendants(matching: .any).matching(identifier: "companion-composer").firstMatch)
        let files = [
            ("a-cdn-chart.html", "0f03634ced5874587f1ed6ccb9a03d261677a400d610b4231e071c6a9b5311a6"),
            ("b-web-font-image.html", "55c2acf93ad3e276dbfa3bb86efb20a9c0546c6c2700b35290339fc4dc43925b"),
            ("c-inline-report.html", "c295632f70320b1dd4db54421035a30acbce72aaf692a31f5323e29ffc550795"),
            ("d-agent-dashboard.html", "27ff53d73b824dc964e09db538144f8e69ccd461f502dee0546629e7df2fc0fc")
        ]
        for (name, digest) in files {
            let chip = app.buttons.matching(identifier: "companion-content-link").matching(NSPredicate(format: "label == %@ OR label == %@", name, "Preview of " + name)).firstMatch
            XCTAssertTrue(chip.waitForExistence(timeout: 10)); XCTAssertTrue(revealChatChip(chip, in: app))
            // Rendering can grow this card and move it out of the tap area during the first reveal.
            let rendered = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Preview of " + name), object: chip)
            XCTAssertEqual(XCTWaiter.wait(for: [rendered], timeout: 15), .completed)
            XCTAssertTrue(revealChatChip(chip, in: app))
            tapChatChip(chip, until: app.navigationBars[name], in: app)
            let headings = ["a-cdn-chart.html": "Quarterly chart", "b-web-font-image.html": "A page with a web font and an image", "c-inline-report.html": "Self-contained report", "d-agent-dashboard.html": "Operations dashboard"]
            XCTAssertTrue(app.webViews.firstMatch.staticTexts[headings[name]!].waitForExistence(timeout: 10))
            showInformation(app)
            XCTAssertTrue(app.staticTexts["companion-html-remote-disabled"].exists)
            XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "companion-html-remote").firstMatch.exists)
            capture(app, "After sample desktop \(name)")
            app.buttons["companion-html-info-done"].tap()
            app.segmentedControls["companion-html-mode"].buttons["Source"].tap()
            let source = app.textViews["companion-file-source"]
            XCTAssertTrue(source.waitForExistence(timeout: 10))
            let received = source.value as? String ?? ""
            XCTAssertEqual(SHA256.hash(data: Data(received.utf8)).map { String(format: "%02x", $0) }.joined(), digest)
            XCTAssertEqual(app.webViews.count, 0)
            showInformation(app)
            XCTAssertEqual(app.staticTexts["companion-content-origin"].label, "Studio Mac • River")
            app.buttons["companion-html-info-done"].tap()
            app.buttons["companion-preview-done"].tap()
        }
    }
    func testTappedLinksBesideASavedPageOpenInTheAppAndReturnToIt() {
        let app = launchApp(["--companion-preview", "--companion-preview-content-acceptance", "--companion-preview-html-siblings", "--companion-preview-html-sandbox"], attempts: 1)
        let river = app.descendants(matching: .any).matching(identifier: "agent-preview-studio-river").firstMatch
        XCTAssertTrue(scrollUntilExists(river, in: app) && scrollTo(river, in: app))
        waitAndTap(river, until: app.descendants(matching: .any).matching(identifier: "companion-composer").firstMatch)
        let chip = app.buttons.matching(identifier: "companion-content-link").matching(NSPredicate(format: "label CONTAINS %@", "report.html")).firstMatch
        XCTAssertTrue(chip.waitForExistence(timeout: 10)); XCTAssertTrue(revealChatChip(chip, in: app))
        let report = app.navigationBars["report.html"]
        tapChatChip(chip, until: report, in: app)
        let page = app.webViews.firstMatch
        XCTAssertTrue(page.staticTexts["Picture loaded"].waitForExistence(timeout: 15))
        capture(app, "Saved page with its picture")
        for (link, file) in [("Read verification", "verification.txt"), ("Download positions", "positions.json"), ("Original picture", "open.png"), ("Appendix", "appendix.html")] {
            let element = page.links[link]
            XCTAssertTrue(element.waitForExistence(timeout: 15), link)
            element.tap()
            let opened = app.navigationBars[file]
            XCTAssertTrue(opened.waitForExistence(timeout: 10), "\(link) should open \(file)")
            if file == "appendix.html" { XCTAssertTrue(app.webViews.staticTexts["Appendix page"].waitForExistence(timeout: 15)) }
            capture(app, "Opened \(file)")
            opened.buttons.element(boundBy: 0).tap()
            XCTAssertTrue(report.waitForExistence(timeout: 10))
            XCTAssertTrue(page.staticTexts["Picture loaded"].waitForExistence(timeout: 15), "The page is still there after \(file)")
            XCTAssertFalse(app.staticTexts["companion-html-unavailable"].exists)
        }
        page.links["Outside"].tap()
        XCTAssertTrue(app.alerts["Couldn't open this link"].waitForExistence(timeout: 10))
        app.alerts.buttons["OK"].tap()
        XCTAssertTrue(report.exists)
    }
    func testOpenPreviewReturnsWorkingAfterTheAppIsBackgrounded() {
        let app = launchApp(["--companion-preview", "--companion-preview-content-acceptance", "--companion-preview-html-siblings", "--companion-preview-html-sandbox"], attempts: 1)
        let river = app.descendants(matching: .any).matching(identifier: "agent-preview-studio-river").firstMatch
        XCTAssertTrue(scrollUntilExists(river, in: app) && scrollTo(river, in: app))
        waitAndTap(river, until: app.descendants(matching: .any).matching(identifier: "companion-composer").firstMatch)
        let chip = app.buttons.matching(identifier: "companion-content-link").matching(NSPredicate(format: "label CONTAINS %@", "report.html")).firstMatch
        XCTAssertTrue(chip.waitForExistence(timeout: 10)); XCTAssertTrue(revealChatChip(chip, in: app))
        let report = app.navigationBars["report.html"]
        tapChatChip(chip, until: report, in: app)
        let page = app.webViews.firstMatch, stopped = app.staticTexts["companion-html-unavailable"]
        XCTAssertTrue(page.staticTexts["Picture loaded"].waitForExistence(timeout: 15))
        for round in 1...2 {
            XCUIDevice.shared.press(.home)
            XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10) || app.state == .runningBackgroundSuspended)
            // Longer than the page's five-second limit, which must not count time away.
            Thread.sleep(forTimeInterval: round == 1 ? 7 : 1)
            app.activate()
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
            XCTAssertTrue(page.staticTexts["Picture loaded"].waitForExistence(timeout: 15), "The page and its picture load again, round \(round)")
            XCTAssertTrue(report.exists)
            XCTAssertFalse(stopped.exists)
        }
        capture(app, "Saved page after returning to the app")
        Thread.sleep(forTimeInterval: 6)
        XCTAssertFalse(stopped.exists, "The reloaded page keeps answering")
        page.links["Read verification"].tap()
        XCTAssertTrue(app.navigationBars["verification.txt"].waitForExistence(timeout: 10), "The reloaded page is interactive")
    }
    func testFileInputNeverOpensTheNativeFileChooser() {
        let app = launchGallery(); open("file-input-probe.html", app: app)
        let file = app.webViews.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Choose file for probe")).firstMatch
        XCTAssertTrue(file.waitForExistence(timeout: 10)); file.tap()
        let unavailable = app.staticTexts["companion-html-unavailable"]
        XCTAssertTrue(unavailable.waitForExistence(timeout: 5))
        XCTAssertTrue(unavailable.label.contains("File selection is unavailable"))
        app.segmentedControls["companion-html-mode"].buttons["Source"].tap()
        XCTAssertTrue(app.textViews["companion-file-source"].waitForExistence(timeout: 5))
        capture(app, "Native file chooser denied with Source retained")
    }
    func testLinkLongPressOffersNoOpenOrShareMenu() {
        let app = launchGallery(); open("interaction-probe.html", app: app)
        let link = app.webViews.links["Blocked preview link"]
        XCTAssertTrue(link.waitForExistence(timeout: 10)); link.press(forDuration: 1.2)
        XCTAssertFalse(app.menuItems["Share"].exists); XCTAssertFalse(app.buttons["Share"].exists)
        XCTAssertFalse(app.menuItems["Open Link"].exists); XCTAssertFalse(app.buttons["Open Link"].exists)
        XCTAssertFalse(app.buttons["Close"].exists)
        XCTAssertTrue(app.segmentedControls["companion-html-mode"].exists)
        capture(app, "Native link preview and context menu suppressed")
    }
    func testExplicitFullViewShowsInlineReportAndReturnsToSource() {
        let app = launchGallery(); open("c-inline-report.html", app: app)
        XCTAssertTrue(app.webViews.firstMatch.staticTexts["Total: 80"].waitForExistence(timeout: 10))
        showInformation(app)
        let notice = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Full view leaves the preview sandbox")).firstMatch
        XCTAssertTrue(notice.exists)
        app.buttons["companion-html-full-view"].tap()
        let done = app.buttons["Close"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 15))
        let browser = app.webViews.firstMatch
        XCTAssertTrue(browser.staticTexts["Self-contained report"].waitForExistence(timeout: 15))
        XCTAssertTrue(browser.staticTexts["Total: 80"].waitForExistence(timeout: 10))
        capture(app, "Explicit full view outside the preview sandbox")
        done.tap()
        XCTAssertTrue(browser.waitForNonExistence(timeout: 5))
        app.buttons["companion-html-info-done"].tap()
        XCTAssertTrue(app.textViews["companion-file-source"].waitForExistence(timeout: 5))
        showInformation(app)
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "companion-html-remote").firstMatch.exists)
        app.buttons["companion-html-info-done"].tap()
    }
    func testSharedAcceptancePagesWithRemoteLoadingUnavailable() {
        let app = launchGallery()
        for (name, heading) in [("a-cdn-chart.html", "Quarterly chart"), ("b-web-font-image.html", "A page with a web font and an image"),
                                ("c-inline-report.html", "Self-contained report"), ("d-agent-dashboard.html", "Operations dashboard")] {
            open(name, app: app)
            XCTAssertTrue(app.webViews.firstMatch.staticTexts[heading].waitForExistence(timeout: 10), name)
            if name == "a-cdn-chart.html" { XCTAssertTrue(app.webViews.firstMatch.staticTexts["Chart library blocked until remote content is allowed."].exists) }
            if name == "b-web-font-image.html" { XCTAssertTrue(app.webViews.firstMatch.staticTexts["Web font blocked"].waitForExistence(timeout: 10)) }
            if name == "c-inline-report.html" { XCTAssertTrue(app.webViews.firstMatch.staticTexts["Total: 80"].waitForExistence(timeout: 10)) }
            if name == "d-agent-dashboard.html" {
                XCTAssertTrue(app.webViews.firstMatch.staticTexts["3 example tasks"].waitForExistence(timeout: 10))
                app.webViews.firstMatch.buttons["Show active only"].tap()
                XCTAssertTrue(app.webViews.firstMatch.staticTexts["2 example tasks"].waitForExistence(timeout: 5))
            }
            capture(app, "Shared fixture \(name) default")
            showInformation(app)
            XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "companion-html-remote").firstMatch.exists)
            XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "companion-html-remember").firstMatch.exists)
            XCTAssertTrue(app.staticTexts["companion-html-remote-disabled"].exists)
            XCTAssertTrue(app.buttons["Open in browser (leaves the sandbox)"].exists)
            capture(app, "Shared fixture \(name) remote unavailable by policy")
            app.buttons["companion-html-info-done"].tap()
            app.navigationBars.buttons.element(boundBy: 0).tap()
        }
    }
    func testRemoteStaysUnavailableSourceIsExactAndBusyLoopKeepsNativeControlsResponsive() {
        let app = launchGallery(); open("c-inline-report.html", app: app)
        showInformation(app)
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "companion-html-remote").firstMatch.exists)
        app.buttons["companion-html-info-done"].tap()
        app.segmentedControls["companion-html-mode"].buttons["Source"].tap()
        let source = app.textViews["companion-file-source"]
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        let exactSource = source.value as? String ?? ""
        XCTAssertEqual(SHA256.hash(data: Data(exactSource.utf8)).map { String(format: "%02x", $0) }.joined(), "c295632f70320b1dd4db54421035a30acbce72aaf692a31f5323e29ffc550795")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        open("c-inline-report.html", app: app)
        showInformation(app)
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "companion-html-remote").firstMatch.exists)
        XCTAssertTrue(app.staticTexts["companion-html-remote-disabled"].exists)
        app.buttons["companion-html-info-done"].tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()
        open("busy-loop.html", app: app)
        let stopped = app.staticTexts["companion-html-unavailable"]
        XCTAssertTrue(stopped.waitForExistence(timeout: 9))
        XCTAssertTrue(stopped.label.contains("5 seconds"))
        app.segmentedControls["companion-html-mode"].buttons["Source"].tap()
        XCTAssertTrue(app.textViews["companion-file-source"].waitForExistence(timeout: 5))
        capture(app, "Busy-loop native watchdog stopped page with Source available")
    }
}
