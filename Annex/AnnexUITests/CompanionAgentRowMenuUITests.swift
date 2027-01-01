import XCTest

/// Native system-menu proof is deliberately live Home only. Frozen Home is behind a
/// pushed route. Hosted OCR proves its actual content; the unchanged callback tests
/// prove live guards. Hosted native button activation and telemetry are not claimed.
@MainActor final class CompanionAgentRowMenuUITests: ReliableUITestCase {
    private struct MenuMetrics {
        let menu: XCUIElement
        let appFrame: CGRect
        var viewport: CGRect
        let tallestItem: CGFloat
    }

    private var activeApp: XCUIApplication?
    private var failureCaptured = false
    private var lastGeometry = ""

    override func setUp() {
        super.setUp()
        activeApp = nil
        failureCaptured = false
        lastGeometry = ""
    }

    override func tearDown() {
        if let app = activeApp, (testRun?.failureCount ?? 0) > 0, !failureCaptured {
            captureFailure(app, "Agent row menu failure", geometry: lastGeometry)
        }
        activeApp = nil
        super.tearDown()
    }

    // iOS draws the menu, and nothing here depends on its colours, so each text size runs in one appearance.
    func testNativeHomeAgentMenuAtDefaultType() {
        checkNativeMenu(scheme: "light", accessibility: false)
    }

    func testNativeHomeAgentMenuAtAccessibilityXXXLDark() {
        checkNativeMenu(scheme: "dark", accessibility: true)
    }

    private func checkNativeMenu(scheme: String, accessibility: Bool) {
        let flags = ["--companion-preview", "--companion-preview-" + scheme]
            + (accessibility ? ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] : [])
        let app = launchApp(flags, attempts: 1)
        activeApp = app
        lastGeometry = "scheme=\(scheme) accessibility=\(accessibility)"
        let home = app.navigationBars["Clubhouse"]
        XCTAssertTrue(home.waitForExistence(timeout: 15))
        let quiet = element(app, "fold-quiet-preview-studio-clubhouse")
        let sleeping = element(app, "agent-preview-studio-juniper")
        XCTAssertTrue(scrollUntilExists(quiet, in: app, maxSwipes: accessibility ? 8 : 4) && scrollTo(quiet, in: app, maxSwipes: accessibility ? 8 : 6))
        expandFold(quiet, revealing: sleeping, in: app)
        XCTAssertTrue(scrollTo(sleeping, in: app) && sleeping.isHittable)
        let details = app.buttons["Agent details"]
        openMenuWithOneVisibleRowPress(sleeping, in: app, shows: details)
        let sleepingMetrics = assertItems(["Wake & Resume", "Start New Session", "Agent details", "Agent settings", "Terminal"],
                                          in: app, allowScroll: accessibility)
        reveal(details, label: "Agent details", in: app, metrics: sleepingMetrics, allowScroll: accessibility)
        details.tap()
        let sheet = element(app, "agent-details-sheet")
        XCTAssertTrue(sheet.waitForExistence(timeout: 10), "The native item invokes Root's inherited Details action")
        XCTAssertTrue(app.navigationBars["Juniper"].exists, "Details belongs to the long-pressed sleeping agent")
        sheet.buttons["sheet-dismiss"].tap()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        XCTAssertTrue(home.exists)
        let running = element(app, "agent-preview-studio-cedar")
        XCTAssertTrue(scrollUntilExists(running, in: app, up: false) && scrollTo(running, in: app, up: false))
        openMenuWithOneVisibleRowPress(running, in: app, shows: details)
        let runningMetrics = assertItems(["Agent details", "Agent settings", "Terminal"],
                                         in: app, allowScroll: accessibility)
        XCTAssertFalse(app.buttons["Wake & Resume"].exists, "A running agent must not offer a stale Wake")
        XCTAssertFalse(app.buttons["Start New Session"].exists)
        reveal(details, label: "Agent details", in: app, metrics: runningMetrics, allowScroll: accessibility)
        details.tap()
        XCTAssertTrue(sheet.waitForExistence(timeout: 10))
        XCTAssertTrue(app.navigationBars["Cedar"].exists, "The action keeps the real running agent target")
        sheet.buttons["sheet-dismiss"].tap()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        activeApp = nil
        app.terminate()
    }

    /// Hittability alone can describe a row clipped behind the navigation bar.
    /// Position first, then issue exactly ONE long-press at the checked row centre.
    private func openMenuWithOneVisibleRowPress(_ row: XCUIElement, in app: XCUIApplication, shows item: XCUIElement,
                                              file: StaticString = #filePath, line: UInt = #line) {
        let appFrame = app.frame
        // Read the row's name once while it is on screen. Reading it again after it has left the hierarchy
        // (after a context menu lifts it, say) throws, and hides the assertion below behind a snapshot error (#1427).
        let rowName = row.identifier
        let navBar = app.navigationBars["Clubhouse"]
        let tabBar = app.tabBars.firstMatch
        for step in 0...8 {
            let navFrame = navBar.frame
            let top = navFrame.maxY
            let bottom = tabBar.frame.minY
            let viewport = CGRect(x: appFrame.minX, y: top, width: appFrame.width, height: bottom - top)
            let frame = row.frame
            lastGeometry = "step=\(step) row=\(frame) content=\(viewport)"
            if frame.height > viewport.height {
                let geometry = "\(lastGeometry) hittable=\(row.isHittable)"
                captureFailure(app, "Home row position \(step) — \(rowName)", geometry: geometry)
                XCTFail("The full row must fit before a long-press: " + geometry, file: file, line: line)
                return
            }
            if viewport.contains(frame) {
                XCTAssertTrue(row.exists && row.isHittable, file: file, line: line)
                let centre = CGPoint(x: frame.midX, y: frame.midY)
                lastGeometry = "step=\(step) row=\(frame) content=\(viewport) nav=\(navFrame) centre=\(centre)"
                XCTAssertTrue(viewport.contains(centre) && frame.contains(centre), file: file, line: line)
                XCTAssertFalse(navFrame.contains(centre), file: file, line: line)
                row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 1.2)
                if !item.waitForExistence(timeout: 5) {
                    captureFailure(app, "Home row menu missing — \(rowName)", geometry: lastGeometry)
                    XCTFail("One visible-row long-press must reveal its actual native menu", file: file, line: line)
                }
                return
            }
            guard step < 8 else { break }
            let upwards = frame.maxY > viewport.maxY
            let overflow = upwards ? frame.maxY - viewport.maxY : viewport.minY - frame.minY
            let distance = min(overflow + viewport.height * 0.08, viewport.height * 0.4)
            let startY = viewport.minY + viewport.height * (upwards ? 0.85 : 0.15)
            let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: viewport.midX, dy: startY))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: upwards ? -distance : distance)),
                        withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        captureFailure(app, "Home row not revealed — \(rowName)", geometry: "row=\(row.exists ? "\(row.frame)" : "gone")")
        XCTFail("Home did not fully reveal the row within eight slow drags; no long-press was sent", file: file, line: line)
    }

    @discardableResult
    private func assertItems(_ labels: [String], in app: XCUIApplication, allowScroll: Bool,
                             file: StaticString = #filePath, line: UInt = #line) -> MenuMetrics {
        let menu = app.collectionViews.containing(.button, identifier: "Agent details").firstMatch
        XCTAssertTrue(menu.exists, "The native menu has its own collection", file: file, line: line)
        let buttons = menu.buttons.allElementsBoundByIndex
        // Native accessibility order is stable while on-screen positions change with scrolling.
        XCTAssertEqual(buttons.map(\.label), labels,
                       "Every full menu label appears once in its original order", file: file, line: line)
        let appFrame = app.frame
        let viewport = menuViewport(in: app, menu: menu, appFrame: appFrame)
        let tallestItem = buttons.map(\.frame.height).max() ?? 0
        var metrics = MenuMetrics(menu: menu, appFrame: appFrame, viewport: viewport, tallestItem: tallestItem)
        lastGeometry = "tallestItem=\(tallestItem) viewport=\(viewport)"
        if viewport.isNull {
            captureFailure(app, "Native menu missing clip", geometry: lastGeometry)
            XCTFail("A public native menu clip is required", file: file, line: line)
            return metrics
        }
        if viewport.height <= tallestItem {
            captureFailure(app, "Native menu clip too small", geometry: lastGeometry)
            XCTFail("The clip must be the menu panel, not a single item's wrapper: " + lastGeometry, file: file, line: line)
            return metrics
        }
        for label in labels {
            let matches = app.buttons.matching(NSPredicate(format: "label == %@", label))
            XCTAssertEqual(matches.count, 1, "The native menu has one \(label)", file: file, line: line)
            let item = matches.firstMatch
            metrics.viewport = reveal(item, label: label, in: app, metrics: metrics, allowScroll: allowScroll, file: file, line: line)
            XCTAssertTrue(item.exists && item.isHittable && item.isEnabled, label, file: file, line: line)
            let frame = item.frame
            let currentViewport = menuViewport(in: app, menu: menu, appFrame: appFrame)
            metrics.viewport = currentViewport
            lastGeometry = "label=\(label) item=\(frame) viewport=\(currentViewport) appFrame=\(appFrame)"
            XCTAssertTrue(frame.minX.isFinite && frame.minY.isFinite && frame.width > 0 && frame.height > 0, label, file: file, line: line)
            XCTAssertTrue(appFrame.contains(frame), "Native item remains on screen at this text size: \(label)", file: file, line: line)
            XCTAssertTrue(currentViewport.contains(frame), "Full item is inside the menu's actual clip: \(label)", file: file, line: line)
        }
        return metrics
    }

    private func menuViewport(in app: XCUIApplication, menu: XCUIElement, appFrame: CGRect) -> CGRect {
        let menuFrame = menu.frame
        // UIKit's native collection reports a full-screen height even when its enclosing
        // panel clips it. Use the smallest public AX ancestor containing the menu buttons.
        return app.otherElements.containing(.button, identifier: "Agent details").allElementsBoundByIndex
            .map { $0.frame.intersection(menuFrame).intersection(appFrame) }
            .filter { !$0.isNull && !$0.isInfinite && $0.width > 0 && $0.height > 0 }
            .min { $0.width * $0.height < $1.width * $1.height } ?? .null
    }

    @discardableResult
    private func reveal(_ item: XCUIElement, label: String, in app: XCUIApplication, metrics: MenuMetrics,
                        allowScroll: Bool, file: StaticString = #filePath, line: UInt = #line) -> CGRect {
        var viewport = metrics.viewport
        for step in 0...8 {
            let frame = item.frame
            lastGeometry = "tallestItem=\(metrics.tallestItem) step=\(step) label=\(label) item=\(frame) viewport=\(viewport)"
            if frame.height >= viewport.height {
                viewport = menuViewport(in: app, menu: metrics.menu, appFrame: metrics.appFrame)
                lastGeometry = "tallestItem=\(metrics.tallestItem) step=\(step) label=\(label) item=\(frame) viewport=\(viewport)"
                if frame.height >= viewport.height {
                    let geometry = "\(lastGeometry) hittable=\(item.isHittable) enabled=\(item.isEnabled)"
                    captureFailure(app, "Native menu reveal \(step) — \(label)", geometry: geometry)
                    XCTFail("This item must fit without truncating its full label: " + geometry, file: file, line: line)
                    return viewport
                }
            }
            if viewport.contains(frame) { return viewport }
            if !allowScroll {
                viewport = menuViewport(in: app, menu: metrics.menu, appFrame: metrics.appFrame)
                if viewport.contains(frame) { return viewport }
                let geometry = "tallestItem=\(metrics.tallestItem) step=\(step) label=\(label) item=\(frame) viewport=\(viewport) hittable=\(item.isHittable) enabled=\(item.isEnabled)"
                captureFailure(app, "Native menu reveal \(step) — \(label)", geometry: geometry)
                XCTFail("Standard-size native menus must need zero drags: " + geometry, file: file, line: line)
                return viewport
            }
            guard step < 8 else { break }
            let upwards = frame.maxY > viewport.maxY
            let overflow = upwards ? frame.maxY - viewport.maxY : viewport.minY - frame.minY
            let distance = min(overflow + viewport.height * 0.08, viewport.height * 0.4)
            let startY = viewport.minY + viewport.height * (upwards ? 0.85 : 0.15)
            let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: viewport.midX, dy: startY))
            let end = start.withOffset(CGVector(dx: 0, dy: upwards ? -distance : distance))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        viewport = menuViewport(in: app, menu: metrics.menu, appFrame: metrics.appFrame)
        let frame = item.frame
        if viewport.contains(frame) { return viewport }
        let geometry = "tallestItem=\(metrics.tallestItem) label=\(label) item=\(frame) viewport=\(viewport) hittable=\(item.isHittable) enabled=\(item.isEnabled)"
        captureFailure(app, "Native menu reveal failed — \(label)", geometry: geometry)
        XCTFail("Native menu did not fully reveal \(label) within eight slow drags", file: file, line: line)
        return viewport
    }

    private func captureFailure(_ app: XCUIApplication, _ name: String, geometry: String) {
        failureCaptured = true
        let record = XCTAttachment(string: geometry.isEmpty ? "(no geometry recorded)" : geometry)
        record.name = name + " geometry"; record.lifetime = .keepAlways
        let pixels = XCTAttachment(screenshot: app.screenshot()); pixels.name = name; pixels.lifetime = .keepAlways
        let tree = XCTAttachment(string: app.debugDescription); tree.name = name + " native AX"; tree.lifetime = .keepAlways
        add(record); add(pixels); add(tree)
    }
}
