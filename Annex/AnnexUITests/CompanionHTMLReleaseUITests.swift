import XCTest
import CryptoKit

/// Exercises the real Release welcome-demo chat route, with no Debug launch arguments or app-side test switch.
@MainActor final class CompanionHTMLReleaseUITests: XCTestCase {
    override func setUpWithError() throws {
        #if DEBUG
        // Normal hosted CI builds Debug; these acceptance cases require the actual Release gate.
        // Keep them discoverable, with an explicit skip rather than a selected class with no results.
        throw XCTSkip("Requires the actual Release configuration; exercised by the exact-head Release proof.")
        #endif
    }
    func testReleaseChatRendersInlinePagesWithoutPreviewFlagsAndKeepsRemoteOff() {
        let app = openDemoAgent()
        let cases = [
            ("a-cdn-chart.html", "Quarterly chart", "0f03634ced5874587f1ed6ccb9a03d261677a400d610b4231e071c6a9b5311a6"),
            ("b-web-font-image.html", "A page with a web font and an image", "55c2acf93ad3e276dbfa3bb86efb20a9c0546c6c2700b35290339fc4dc43925b"),
            ("c-inline-report.html", "Self-contained report", "c295632f70320b1dd4db54421035a30acbce72aaf692a31f5323e29ffc550795"),
            ("d-agent-dashboard.html", "Operations dashboard", "27ff53d73b824dc964e09db538144f8e69ccd461f502dee0546629e7df2fc0fc")
        ]
        for (name, heading, digest) in cases {
            let chip = app.buttons.matching(identifier: "companion-content-link").matching(NSPredicate(format: "label == %@ OR label == %@", name, "Preview of " + name)).firstMatch
            reveal(chip, app: app, direction: .down)
            XCTAssertTrue(chip.isHittable); chip.tap()
            XCTAssertTrue(app.segmentedControls["companion-html-mode"].waitForExistence(timeout: 10))
            let page = app.webViews.firstMatch
            XCTAssertTrue(page.staticTexts[heading].waitForExistence(timeout: 10))
            switch name {
            case "a-cdn-chart.html": XCTAssertTrue(page.staticTexts["Chart library blocked until remote content is allowed."].waitForExistence(timeout: 10))
            case "b-web-font-image.html": XCTAssertTrue(page.staticTexts["Web font blocked"].waitForExistence(timeout: 10))
            case "c-inline-report.html": XCTAssertTrue(page.staticTexts["Total: 80"].waitForExistence(timeout: 10))
            default:
                page.buttons["Show active only"].tap()
                XCTAssertTrue(page.staticTexts["2 example tasks"].waitForExistence(timeout: 5))
            }
            app.buttons["companion-html-info"].tap()
        XCTAssertTrue(app.staticTexts["companion-html-remote-disabled"].waitForExistence(timeout: 5))
            XCTAssertTrue(app.buttons["Open in browser (leaves the sandbox)"].exists)
            XCTAssertTrue(app.staticTexts["companion-html-remote-disabled"].exists)
            for identifier in ["companion-html-remote", "companion-html-remember"] {
                XCTAssertFalse(app.descendants(matching: .any).matching(identifier: identifier).firstMatch.exists)
            }
            let capture = XCTAttachment(screenshot: app.screenshot())
            capture.name = "Release chat \(name) no preview flags"; capture.lifetime = .keepAlways; add(capture)
            app.buttons["companion-html-info-done"].tap()
            app.segmentedControls["companion-html-mode"].buttons["Source"].tap()
            let source = app.textViews["companion-file-source"]
            XCTAssertTrue(source.waitForExistence(timeout: 5))
            XCTAssertEqual(SHA256.hash(data: Data((source.value as? String ?? "").utf8)).map { String(format: "%02x", $0) }.joined(), digest)
            app.buttons["companion-preview-done"].tap()
        }
    }
    func testReleaseBrowserFallbackLeavesSandboxAndReturnsToExactSource() {
        let app = openDemoAgent()
        let chip = app.buttons.matching(identifier: "companion-content-link").matching(NSPredicate(format: "label == %@ OR label == %@", "c-inline-report.html", "Preview of c-inline-report.html")).firstMatch
        reveal(chip, app: app, direction: .down)
        XCTAssertTrue(chip.isHittable); chip.tap()
        XCTAssertTrue(app.webViews.firstMatch.staticTexts["Total: 80"].waitForExistence(timeout: 10))
        app.buttons["companion-html-info"].tap()
        XCTAssertTrue(app.staticTexts["companion-html-remote-disabled"].waitForExistence(timeout: 5))
        app.buttons["Open in browser (leaves the sandbox)"].tap()
        let close = app.buttons.matching(NSPredicate(format: "label == %@", "Close")).firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 15))
        let browser = app.webViews.firstMatch
        XCTAssertTrue(browser.staticTexts["Total: 80"].waitForExistence(timeout: 15))
        let capture = XCTAttachment(screenshot: app.screenshot())
        capture.name = "Release explicit Safari outside sandbox"; capture.lifetime = .keepAlways; add(capture)
        // Safari's circular Close control can expose an AX hit point in its transparent corner.
        // Tap its center so the underlying preview's Done control cannot receive that event.
        XCTAssertTrue(close.isHittable)
        let fallbackCloseTime = Date().timeIntervalSince1970
        close.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(browser.waitForNonExistence(timeout: 5))
        assertExactSourceAndObserveCleanup(app, requestedAt: fallbackCloseTime, action: "Close")
    }
    func testReleaseBrowserSwipeDismissAndReopenKeepExactSource() {
        let app = openDemoAgent()
        let chip = app.buttons.matching(identifier: "companion-content-link").matching(NSPredicate(format: "label == %@ OR label == %@", "c-inline-report.html", "Preview of c-inline-report.html")).firstMatch
        reveal(chip, app: app, direction: .down)
        XCTAssertTrue(chip.isHittable); chip.tap()
        XCTAssertTrue(app.webViews.firstMatch.staticTexts["Total: 80"].waitForExistence(timeout: 10))
        app.buttons["companion-html-info"].tap()
        XCTAssertTrue(app.staticTexts["companion-html-remote-disabled"].waitForExistence(timeout: 5))
        app.buttons["Open in browser (leaves the sandbox)"].tap()
        let close = app.buttons.matching(NSPredicate(format: "label == %@", "Close")).firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 15))
        XCTAssertTrue(app.webViews.firstMatch.staticTexts["Total: 80"].waitForExistence(timeout: 15))
        let swipeTime = Date().timeIntervalSince1970
        let header = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: close.frame.midY))
        header.press(forDuration: 0.05, thenDragTo: header.withOffset(CGVector(dx: 0, dy: app.frame.height * 0.65)))
        XCTAssertTrue(close.waitForNonExistence(timeout: 10), "The native page sheet must support its offered swipe dismissal")
        assertExactSourceAndObserveCleanup(app, requestedAt: swipeTime, action: "Swipe")
        let capture = XCTAttachment(screenshot: app.screenshot())
        capture.name = "Release exact Source after native Safari swipe dismissal"; capture.lifetime = .keepAlways; add(capture)
        // A completed presentation must release its state so the same file can open a fresh owned session.
        app.buttons["companion-html-info"].tap()
        XCTAssertTrue(app.staticTexts["companion-html-remote-disabled"].waitForExistence(timeout: 5))
        app.buttons["Open in browser (leaves the sandbox)"].tap()
        XCTAssertTrue(close.waitForExistence(timeout: 15))
        XCTAssertTrue(app.webViews.firstMatch.staticTexts["Total: 80"].waitForExistence(timeout: 15))
        let reopenCloseTime = Date().timeIntervalSince1970
        close.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 10))
        assertExactSourceAndObserveCleanup(app, requestedAt: reopenCloseTime, action: "Reopen then Close")
    }
    private func assertExactSourceAndObserveCleanup(_ app: XCUIApplication, requestedAt: TimeInterval, action: String) {
        app.buttons["companion-html-info-done"].tap()
        let source = app.textViews["companion-file-source"]
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        XCTAssertEqual(SHA256.hash(data: Data((source.value as? String ?? "").utf8)).map { String(format: "%02x", $0) }.joined(), "c295632f70320b1dd4db54421035a30acbce72aaf692a31f5323e29ffc550795")
        // Keep the live app available for the host's native listener/owned-copy cleanup observer.
        let nativeCleanupWindow = XCTNSPredicateExpectation(predicate: NSPredicate(value: false), object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [nativeCleanupWindow], timeout: 2), .timedOut)
        let receipt = XCTAttachment(string: "Safari \(action) requested: \(requestedAt); exact Source retained: \(Date().timeIntervalSince1970)")
        receipt.name = "Release Safari \(action) return native observation window"; receipt.lifetime = .keepAlways; add(receipt)
    }
    func testReleaseTallReportKeepsScrollPositionInSandboxAndBrowser() {
        checkTallReport("e-tall-report.html", pageDrivenReset: false)
    }
    func testReleasePageCodeCanResetSandboxAndBrowser() {
        checkTallReport("f-page-reset-control.html", pageDrivenReset: true)
    }
    private func checkTallReport(_ name: String, pageDrivenReset: Bool) {
        for browserMode in [false, true] {
            let app = openDemoAgent()
            let chip = app.buttons.matching(identifier: "companion-content-link").matching(NSPredicate(format: "label == %@ OR label == %@", name, "Preview of " + name)).firstMatch
            reveal(chip, app: app, direction: .down); XCTAssertTrue(chip.isHittable); chip.tap()
            XCTAssertTrue(app.webViews.firstMatch.staticTexts["Tall sample report"].waitForExistence(timeout: 15))
            if browserMode {
                app.buttons["companion-html-info"].tap()
                XCTAssertTrue(app.buttons["companion-html-full-view"].waitForExistence(timeout: 5))
                app.buttons["companion-html-full-view"].tap()
                XCTAssertTrue(app.buttons["Close"].waitForExistence(timeout: 15))
            }
            let page = app.webViews.firstMatch
            XCTAssertTrue(page.staticTexts["Section 1"].waitForExistence(timeout: 15))
            for _ in 0..<5 {
                page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85)).press(forDuration: 0.05,
                    thenDragTo: page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)))
            }
            let visible = page.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Section ")).allElementsBoundByIndex.filter { $0.isHittable && page.frame.intersects($0.frame) }
            XCTAssertFalse(visible.isEmpty)
            guard let anchor = visible.first else { return }
            let section = Int(anchor.label.replacingOccurrences(of: "Section ", with: "")) ?? 0
            XCTAssertGreaterThanOrEqual(section, 3, "Scroll more than two screens")
            let before = anchor.frame.minY
            if pageDrivenReset { page.buttons["Start page refresh"].tap() }
            let idle = XCTNSPredicateExpectation(predicate: NSPredicate(value: false), object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [idle], timeout: 6), .timedOut)
            if pageDrivenReset {
                XCTAssertTrue(page.staticTexts["Section 1"].waitForExistence(timeout: 5))
                XCTAssertTrue(page.staticTexts["Section 1"].isHittable, "The page's own redraw clamps its scroll offset")
                XCTAssertFalse(anchor.isHittable)
            } else {
                XCTAssertTrue(anchor.isHittable, "The same scrolled section stays visible")
                XCTAssertEqual(anchor.frame.minY, before, accuracy: 120, "Scrolling must not reload the page or reset its offset")
            }
            let evidence = XCTAttachment(screenshot: app.screenshot()); evidence.name = browserMode ? "Tall browser after three screens" : "Tall sandbox after three screens"; evidence.lifetime = .keepAlways; add(evidence)
            print("HTML_SCROLL mode=\(browserMode ? "browser" : "sandbox") section=\(section) beforeY=\(before) afterY=\(anchor.frame.minY)")
            app.terminate()
        }
    }
    /// Simulator-only observation after the host opens a private loopback page in Safari.
    /// No page text or screenshots are attached; only positions and element counts are logged.
    func testObserveLocalPrivateSafariScroll() throws {
        guard ProcessInfo.processInfo.environment["GO_HTML_PRIVATE_BASE_URL"] != nil else {
            throw XCTSkip("Requires local private Safari diagnosis")
        }
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        safari.activate()
        let page = safari.webViews.firstMatch
        let ready = page.waitForExistence(timeout: 20) && page.staticTexts.element(boundBy: 0).waitForExistence(timeout: 20)
        if ready {
            let rectPattern = try NSRegularExpression(pattern: #"\{\{(-?[0-9.]+), (-?[0-9.]+)\}, \{([0-9.]+), ([0-9.]+)\}\}"#)
            for step in 0..<24 {
                let x: CGFloat = ProcessInfo.processInfo.environment["GO_HTML_TOUCH_EDGE"] == "1" ? 0.02 : 0.5
                page.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.85)).press(forDuration: 0.05,
                    thenDragTo: page.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.25)))
                // The first text can belong to a sticky header. Use flow-node ordinals,
                // and log only numbers; never print or attach the private text tree.
                let lines = page.debugDescription.components(separatedBy: "\n").filter { $0.contains("StaticText,") }
                var visible = -1
                var visibleY: Double = -1
                var lastVisible = -1
                let viewport = page.frame
                for (index, line) in lines.enumerated() {
                    guard let match = rectPattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                          let range = Range(match.range(at: 2), in: line), let y = Double(line[range]),
                          y > viewport.minY + 160, y < viewport.maxY - 20 else { continue }
                    lastVisible = index
                    if visible == -1 && index >= 10 { visible = index; visibleY = y }
                }
                print("PRIVATE_SAFARI t=\(Date().timeIntervalSince1970) step=\(step) firstVisibleFlowOrdinal=\(visible) flowY=\(visibleY) lastVisible=\(lastVisible) viewport=\(viewport.height) textCount=\(lines.count)")
            }
        }
        safari.terminate()
        XCTAssertTrue(ready, "Private Safari measurement requires a real loaded page")
    }
    func testImmediateLocalReportTouch() throws {
        guard let base = ProcessInfo.processInfo.environment["GO_HTML_PRIVATE_BASE_URL"],
              let name = ProcessInfo.processInfo.environment["GO_HTML_DIAG_CASE"] else { throw XCTSkip("Local touch diagnosis only") }
        let app = XCUIApplication()
        app.launchEnvironment = ["GO_HTML_PRIVATE_BASE_URL": base, "GO_HTML_DIAG_CASE": name]
        app.launch()
        let demo = app.buttons["Look around first"]
        XCTAssertTrue(demo.waitForExistence(timeout: 20)); demo.tap()
        let river = app.descendants(matching: .any).matching(identifier: "agent-preview-studio-river").firstMatch
        reveal(river, app: app, direction: .up); river.tap()
        let chip = app.buttons.matching(identifier: "companion-content-link").matching(NSPredicate(format: "label == %@ OR label == %@", name + ".html", "Preview of " + name + ".html")).firstMatch
        reveal(chip, app: app, direction: .down)
        let edge = ProcessInfo.processInfo.environment["GO_HTML_TOUCH_EDGE"] == "1"
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: edge ? 0.02 : 0.5, dy: 0.82))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: edge ? 0.02 : 0.5, dy: 0.24))
        print("TOUCH_INPUT t=\(Date().timeIntervalSince1970) case=\(name) event=open edge=\(edge)")
        chip.tap()
        // Intentionally no DOM/readiness query before the first real touch.
        for step in 0..<12 {
            print("TOUCH_INPUT t=\(Date().timeIntervalSince1970) case=\(name) event=drag step=\(step)")
            start.press(forDuration: 0.01, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)
        }
        app.terminate()
    }
    private func openDemoAgent() -> XCUIApplication {
        continueAfterFailure = false
        executionTimeAllowance = 240
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = []
        app.launch()
        let demo = app.buttons["Look around first"]
        XCTAssertTrue(demo.waitForExistence(timeout: 20)); demo.tap()
        let river = app.descendants(matching: .any).matching(identifier: "agent-preview-studio-river").firstMatch
        reveal(river, app: app, direction: .up)
        XCTAssertTrue(river.isHittable); river.tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "companion-composer").firstMatch.waitForExistence(timeout: 10))
        return app
    }
    private enum Direction: Equatable { case up, down }
    private func reveal(_ element: XCUIElement, app: XCUIApplication, direction: Direction) {
        let transcript = app.otherElements["companion-transcript"].firstMatch
        if element.identifier == "companion-content-link", transcript.exists {
            // AX can report rows behind the floating approval/composer footer as hittable.
            // Use the native transcript's clipped viewport and keep the WHOLE chip inside it.
            for _ in 0..<16 {
                let viewport = transcript.frame.insetBy(dx: 0, dy: 10)
                if element.exists && element.isHittable && viewport.contains(element.frame) { return }
                let distance = min(180, viewport.height * 0.35)
                let dy = element.exists && element.frame.midY < viewport.midY ? distance : -distance
                let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: viewport.midX, dy: viewport.midY))
                start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: dy)))
            }
            XCTFail("The entire file chip must be clear of native chrome before tapping")
            return
        }
        for search in [direction, direction == .up ? .down : .up] {
            for _ in 0..<8 {
                if element.exists && element.isHittable { return }
                if search == .up { app.swipeUp() } else { app.swipeDown() }
            }
        }
    }
}
