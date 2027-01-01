import XCTest

extension XCUIApplication {
    var pausedChatNavigation: XCUIElement {
        buttons.matching(NSPredicate(format: "identifier == %@ AND value == %@",
                                    "companion-latest", "Reading earlier messages")).firstMatch
    }
}

extension XCUIElement {
    // These replace XCTest's versions for every UI test. XCTest's sleep for a second before they look even once, so
    // waiting for something that had already happened always cost that second: about 14% of the suite on hosted runners.
    func waitForExistence(timeout: TimeInterval) -> Bool {
        exists || wait(for: \.exists, toEqual: true, timeout: timeout)
    }

    func waitForNonExistence(timeout: TimeInterval) -> Bool {
        !exists || wait(for: \.exists, toEqual: false, timeout: timeout)
    }
}

@MainActor extension XCTestCase {
    /// XCUITest frames are converted through floating point, so a laid-out 44pt target can read 43.99999999999997
    /// and two equal edges can differ in the last bit. Compare at the display's pixel grid, the size actually drawn;
    /// a shortfall of a pixel or more still fails.
    func pixelAligned(_ value: CGFloat) -> CGFloat {
        let scale = max(UIScreen.main.scale, 1)
        return (value * scale).rounded() / scale
    }

    /// Asserts an interaction target is at least `width`×`height` points, at display-pixel precision.
    func assertMinimumTarget(_ element: XCUIElement, _ name: String, width: CGFloat = 44, height: CGFloat = 44,
                             file: StaticString = #filePath, line: UInt = #line) {
        let frame = element.frame
        XCTAssertGreaterThanOrEqual(pixelAligned(frame.width), width, "\(name) width: \(frame)", file: file, line: line)
        XCTAssertGreaterThanOrEqual(pixelAligned(frame.height), height, "\(name) height: \(frame)", file: file, line: line)
    }

    /// The first element of any type with this accessibility identifier.
    func element(_ app: XCUIApplication, _ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    /// Attaches a screenshot of the app and keeps it when the test passes.
    func capture(_ app: XCUIApplication, _ name: String) {
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    /// Feedback ignores a shake for two seconds after another screen opens or closes.
    func waitOutShakeDebounce() { Thread.sleep(forTimeInterval: 2.5) }
}

/// Primitives for hosted macOS runners, where an element lookup can take 15–20 s, a launch 90 s, and a tap or
/// long-press is sometimes lost. They retry the gesture, never the assertion, and every wait is bounded.
///
/// Avoid `for _ in 0..<n where !condition { swipe }`: `where` filters iterations rather than ending the loop, so the
/// condition (one or two slow lookups) still runs on every remaining iteration after it holds. Use these loops instead.
@MainActor
class ReliableUITestCase: XCTestCase {
    /// Full-screen Dispatcher has an explicit return control; tab navigation starts after it closes.
    func closeCompanionDispatcherIfPresented(in app: XCUIApplication) {
        let close = app.buttons["companion-dispatcher-close"]
        if close.exists { waitAndTap(close, untilGone: close) }
    }

    /// Native `Tab(..., role: .search)` can drop `.accessibilityIdentifier` when inserted dynamically on iOS 26.
    func companionDispatcherLauncher(in app: XCUIApplication) -> XCUIElement {
        let scope = app.tabBars.firstMatch.exists ? app.tabBars.firstMatch.buttons : app.buttons
        return scope.matching(NSPredicate(
            format: "identifier == %@ OR (identifier != %@ AND identifier != %@ AND (label == %@ OR label BEGINSWITH %@))",
            "companion-dispatcher-launch", "companion-chat-dispatcher", "companion-chat-header", "Dispatcher", "Dispatcher, "
        )).firstMatch
    }

    /// Expanding a minimized iOS 26 tab bar reveals ordinary tabs (such as Search) after scrolling.
    func expandCollapsedTabBarIfNeeded(in app: XCUIApplication) {
        guard app.tabBars.firstMatch.exists else { return }
        if let collapsed = app.tabBars.buttons.allElementsBoundByIndex.first(where: { ($0.value as? String) == "Collapsed" && $0.isHittable }) {
            collapsed.tap()
        }
    }

    func selectCompanionRootTab(_ title: String, in app: XCUIApplication) {
        let dispatcher = title == "Dispatch" || title == "Dispatcher"
        if dispatcher && app.buttons["companion-dispatcher-close"].exists { return }
        closeCompanionDispatcherIfPresented(in: app)
        if !dispatcher { expandCollapsedTabBarIfNeeded(in: app) }
        let button = dispatcher ? companionDispatcherLauncher(in: app)
            : app.buttons.matching(NSPredicate(format: "label == %@", title)).firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        XCTAssertTrue(button.wait(for: \.isHittable, toEqual: true, timeout: 5))
        button.tap()
    }

    /// Steps fail with a message once a test runs this close to its execution time allowance. A test killed by the
    /// allowance restarts the runner and is not retried, so it should fail first.
    private static let allowanceMargin: TimeInterval = 30
    private var deadline = Date.distantFuture

    /// Launches the app in portrait with `--ui-testing-fast`, relaunching if the runner times out launching or
    /// terminating it. Per-launch credentials are refreshed after termination, including on retries.
    func launchApp(_ arguments: [String], environment: [String: String] = [:], allowance: TimeInterval = 240, attempts: Int = 3,
                   file: StaticString = #filePath, line: UInt = #line) -> XCUIApplication {
        launchApp(arguments, environment: environment, allowance: allowance, attempts: attempts, file: file, line: line,
                  environmentForLaunch: { [:] })
    }

    func launchApp(_ arguments: [String], environment: [String: String] = [:], allowance: TimeInterval = 240, attempts: Int = 3,
                   file: StaticString = #filePath, line: UInt = #line,
                   environmentForLaunch: () throws -> [String: String]) rethrows -> XCUIApplication {
        continueAfterFailure = false
        executionTimeAllowance = allowance
        deadline = Date().addingTimeInterval(allowance - Self.allowanceMargin)
        // The launch-configuration matrix can leave the shared device in landscape. Requesting the
        // orientation that is already active can leave XCTest waiting for a change that never comes (#122).
        if XCUIDevice.shared.orientation != .portrait { XCUIDevice.shared.orientation = .portrait }
        let app = XCUIApplication()
        // A previous test's fixture may still be shutting down; launching over it can time out (#122).
        if app.state != .notRunning {
            app.terminate()
            _ = app.wait(for: .notRunning, timeout: 15)
        }
        app.launchArguments = arguments + ["--ui-testing-fast"]
        app.launchEnvironment.merge(environment) { _, new in new }
        let options = XCTExpectedFailure.Options()
        options.isStrict = false
        options.issueMatcher = { issue in
            ["Failed to launch", "Failed to terminate", "Timed out while launching"].contains { issue.compactDescription.contains($0) }
        }
        for attempt in 1...max(attempts, 1) {
            if attempt > 1 && app.state != .notRunning {
                app.terminate()
                _ = app.wait(for: .notRunning, timeout: 15)
            }
            app.launchEnvironment.merge(try environmentForLaunch()) { _, new in new }
            if attempt < attempts {
                continueAfterFailure = true
                XCTExpectFailure("Attempt \(attempt): hosted runners sometimes time out launching the app", options: options) {
                    app.launch()
                }
                continueAfterFailure = false
            } else {
                // The last attempt reports any failure as it is.
                app.launch()
            }
            if app.wait(for: .runningForeground, timeout: 30) { return app }
        }
        XCTFail("The app must launch", file: file, line: line)
        return app
    }

    /// A cold or sheet-restored Simulator keyboard can exist below the window. Require
    /// the actual editing viewport before taking keyboard-sensitive geometry or pixel proof.
    func requireVisibleKeyboard(_ app: XCUIApplication, for composer: XCUIElement,
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(composer.debugDescription.contains("Keyboard Focused"),
                      "The native editor owns focus before keyboard proof", file: file, line: line)
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5), file: file, line: line)
        let visible = NSPredicate { _, _ in
            keyboard.exists && app.frame.contains(keyboard.frame)
        }
        if !waitFor(keyboard, visible, timeout: 2) {
            let original = composer.value as? String
            composer.typeText(" ")
            composer.typeText(XCUIKeyboardKey.delete.rawValue)
            XCTAssertEqual(composer.value as? String, original,
                           "Keyboard setup preserves the exact draft", file: file, line: line)
        }
        XCTAssertTrue(waitFor(keyboard, visible, timeout: 5),
                      "The keyboard is actually on screen before proof", file: file, line: line)
    }

    /// Fails the test, rather than letting the allowance kill it, once it is close to running out of time.
    func checkTimeLeft(_ step: @autoclosure () -> String, file: StaticString = #filePath, line: UInt = #line) {
        guard Date() > deadline else { return }
        XCTFail("Ran out of time before \(step()); the test is within \(Int(Self.allowanceMargin)) s of its allowance", file: file, line: line)
    }

    /// The single Latest action crosses all remaining messages and resumes following at the true bottom.
    func navigateToChatEnd(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        checkTimeLeft("jumping to the chat end", file: file, line: line)
        let latest = app.pausedChatNavigation
        if !latest.exists { return }
        XCTAssertEqual(latest.label, "Latest", file: file, line: line)
        let frame = latest.frame
        XCTAssertFalse(frame.isEmpty, file: file, line: line)
        XCTAssertTrue(app.frame.contains(frame), "Latest stays inside the screen", file: file, line: line)
        // Streaming can invalidate the AX activation point while the visible frame remains valid.
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap()
        XCTAssertTrue(latest.waitForNonExistence(timeout: 10), "Latest resumes following at the true bottom", file: file, line: line)
    }

    /// Taps `element` until `expected` appears, tapping again only while `element` is still there and hittable.
    /// Each attempt waits the whole `timeout`, so a slow lookup is not mistaken for a lost tap.
    @discardableResult
    func waitAndTap(_ element: XCUIElement, until expected: XCUIElement, timeout: TimeInterval = 10, attempts: Int = 3,
                    _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) -> Bool {
        for _ in 0..<attempts {
            checkTimeLeft("tapping \(element)", file: file, line: line)
            if expected.exists { return true }
            guard element.exists && element.isHittable else { break }
            element.tap()
            if expected.waitForExistence(timeout: timeout) { return true }
        }
        let appeared = expected.waitForExistence(timeout: 2)
        XCTAssertTrue(appeared, failureMessage(message(), default: "\(expected) must appear after tapping \(element)"), file: file, line: line)
        return appeared
    }

    /// Taps `element` until `gone` disappears, such as Done closing a sheet.
    @discardableResult
    func waitAndTap(_ element: XCUIElement, untilGone gone: XCUIElement, timeout: TimeInterval = 5, attempts: Int = 3,
                    _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) -> Bool {
        for _ in 0..<attempts {
            checkTimeLeft("tapping \(element)", file: file, line: line)
            if !gone.exists { return true }
            guard element.exists && element.isHittable else { break }
            element.tap()
            if gone.waitForNonExistence(timeout: timeout) { return true }
        }
        let closed = gone.waitForNonExistence(timeout: 2)
        XCTAssertTrue(closed, failureMessage(message(), default: "\(gone) must go after tapping \(element)"), file: file, line: line)
        return closed
    }

    /// iPad's top tabs are buttons outside a UITabBar; the content then extends
    /// to the bottom of the window. Keep the same margin for checked row targets.
    func rowContentBottom(in app: XCUIApplication) -> CGFloat {
        let tabBar = app.tabBars.firstMatch
        return (tabBar.exists ? tabBar.frame.minY : app.frame.maxY) - 12
    }

    /// A hittable List row can still sit partly under navigation or the tab bar.
    /// Finish bounded native travel before a caller checks or touches the whole row.
    @discardableResult
    func scrollToWholeRow(_ row: XCUIElement, in app: XCUIApplication, maxPans: Int = 6,
                          file: StaticString = #filePath, line: UInt = #line) -> Bool {
        for _ in 0..<maxPans {
            checkTimeLeft("fully revealing \(row)", file: file, line: line)
            let top = app.navigationBars.firstMatch.frame.maxY + 12
            let bottom = rowContentBottom(in: app)
            let frame = row.frame
            if row.exists && row.isHittable && frame.minY >= top && frame.maxY <= bottom { return true }
            let distance = frame.minY < top ? min(120, max(24, top - frame.minY)) : -min(120, max(24, frame.maxY - bottom))
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: distance)))
        }
        return row.exists && row.isHittable
            && row.frame.minY >= app.navigationBars.firstMatch.frame.maxY + 12
            && row.frame.maxY <= rowContentBottom(in: app)
    }

    /// These pushed fixture chats hide their tab bar. The navigation bar starts
    /// immediately below the status bar; a fraction of the whole screen can land
    /// in navigation instead on iPad's shorter status bar.
    func tapChatStatusBar(in app: XCUIApplication) {
        let window = app.frame
        let navigation = app.navigationBars.firstMatch.frame
        let status = CGRect(x: window.minX, y: window.minY, width: window.width, height: navigation.minY - window.minY)
        XCTAssertGreaterThan(status.height, 0)
        let point = CGPoint(x: status.minX + status.width * 0.1, y: status.midY)
        XCTAssertTrue(status.contains(point))
        XCTAssertFalse(navigation.contains(point))
        XCTContext.runActivity(named: "Tap chat status bar at \(point), status band \(status), navigation \(navigation)") { _ in
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x, dy: point.y)).tap()
        }
    }

    /// Hittability alone can include a row clipped by the navigation bar. Move the
    /// whole row into the content area, then tap its checked center explicitly.
    func tapVisibleRow(_ row: XCUIElement, in app: XCUIApplication, until expected: XCUIElement) {
        for _ in 0..<3 {
            if expected.exists { return }
            for _ in 0..<6 {
                checkTimeLeft("moving the agent row clear of the navigation bar")
                let top = app.navigationBars.firstMatch.frame.maxY + 12
                let bottom = rowContentBottom(in: app)
                if row.exists && row.isHittable && row.frame.minY >= top && row.frame.maxY <= bottom { break }
                let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                let dy: CGFloat = row.frame.minY < top ? 120 : -120
                start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: dy)))
            }
            XCTAssertTrue(row.exists && row.isHittable)
            let frame = row.frame
            let point = CGPoint(x: frame.midX, y: frame.midY)
            XCTAssertGreaterThanOrEqual(frame.minY, app.navigationBars.firstMatch.frame.maxY + 12)
            XCTAssertLessThanOrEqual(frame.maxY, rowContentBottom(in: app))
            XCTAssertTrue(frame.contains(point))
            XCTAssertFalse(app.navigationBars.firstMatch.frame.contains(point))
            XCTContext.runActivity(named: "Tap visible agent row at \(point), row \(frame), navigation bar \(app.navigationBars.firstMatch.frame)") { _ in
                row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            }
            if expected.waitForExistence(timeout: 10) { return }
        }
        XCTAssertTrue(expected.waitForExistence(timeout: 2), "The visible agent row must open its conversation")
    }

    /// Long-presses `element` until its context menu shows `item`. A press that a slow runner drops opens nothing,
    /// so it presses again, but never while the menu is already open.
    @discardableResult
    func longPressUntilMenu(_ element: XCUIElement, shows item: XCUIElement, duration: TimeInterval = 1.2, attempts: Int = 3,
                            _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) -> Bool {
        for _ in 0..<attempts {
            checkTimeLeft("long-pressing \(element)", file: file, line: line)
            if item.exists { return true }
            guard element.exists && element.isHittable else { break }
            element.press(forDuration: duration)
            if item.waitForExistence(timeout: 5) { return true }
        }
        let shown = item.waitForExistence(timeout: 2)
        XCTAssertTrue(shown, failureMessage(message(), default: "Long-pressing \(element) must offer \(item)"), file: file, line: line)
        return shown
    }

    /// Swipes until `target` is on screen and hittable, stopping as soon as it is. The caller asserts.
    @discardableResult
    func scrollTo(_ target: XCUIElement, in app: XCUIApplication, up: Bool = true, maxSwipes: Int = 6,
                  velocity: XCUIGestureVelocity = .default, file: StaticString = #filePath, line: UInt = #line) -> Bool {
        for _ in 0..<maxSwipes {
            checkTimeLeft("scrolling to \(target)", file: file, line: line)
            if target.exists && target.isHittable { return true }
            if up { app.swipeUp(velocity: velocity) } else { app.swipeDown(velocity: velocity) }
        }
        return target.exists && target.isHittable
    }

    /// Waits briefly for `target`, swiping between waits, and stops as soon as it exists. The caller asserts.
    @discardableResult
    func scrollUntilExists(_ target: XCUIElement, in app: XCUIApplication, up: Bool = true, maxSwipes: Int = 4, wait: TimeInterval = 2,
                           file: StaticString = #filePath, line: UInt = #line) -> Bool {
        for _ in 0..<maxSwipes {
            checkTimeLeft("looking for \(target)", file: file, line: line)
            if target.waitForExistence(timeout: wait) { return true }
            if up { app.swipeUp() } else { app.swipeDown() }
        }
        return target.exists
    }

    /// Scrolls to a Home fold such as "1 sleeping", opens it if it is collapsed, and scrolls until `target` inside it is on screen.
    @discardableResult
    func expandFold(_ fold: XCUIElement, revealing target: XCUIElement, in app: XCUIApplication,
                    file: StaticString = #filePath, line: UInt = #line) -> Bool {
        if target.exists { return scrollTo(target, in: app, file: file, line: line) }
        XCTAssertTrue(scrollTo(fold, in: app, file: file, line: line), "\(fold) must be on screen", file: file, line: line)
        tapToExpand(fold, file: file, line: line)
        // A row can exist below the fold before it can be tapped or long-pressed, so bring it on screen too.
        return scrollUntilExists(target, in: app, file: file, line: line) && scrollTo(target, in: app, file: file, line: line)
    }

    /// Taps a fold until it reports Expanded. The fold says whether it is open, so a retried tap never closes it.
    func tapToExpand(_ fold: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let expanded = NSPredicate(format: "value == %@", "Expanded")
        for _ in 0..<3 {
            checkTimeLeft("opening \(fold)", file: file, line: line)
            if fold.value as? String == "Expanded" { return }
            fold.tap()
            if waitFor(fold, expanded, timeout: 3) { return }
        }
        XCTAssertEqual(fold.value as? String, "Expanded", "\(fold) must open", file: file, line: line)
    }

    /// The part of a conversation's transcript nothing floats over: below the navigation bar, the identity (its name
    /// pill hangs just below the bar) and the preview banner; above Latest, the pinned decision tray,
    /// activity footer, composer and keyboard. Drag origins must also avoid these overlays.
    func clearTranscriptArea(in app: XCUIApplication) -> CGRect {
        // One snapshot for all the chrome. A query per piece takes a snapshot each, which on a hosted runner made a
        // single drag cost over half a minute (#727).
        let root: XCUIElementSnapshot
        do { root = try app.snapshot() } catch {
            XCTFail("The app must give an accessibility snapshot: \(error)")
            return .zero
        }
        var elements: [XCUIElementSnapshot] = []
        func collect(_ element: XCUIElementSnapshot) {
            elements.append(element)
            element.children.forEach(collect)
        }
        collect(root)
        func first(_ matches: (XCUIElementSnapshot) -> Bool) -> CGRect? { elements.first(where: matches)?.frame }
        let screen = root.frame
        var top = first { $0.elementType == .navigationBar }?.maxY ?? screen.minY
        for chrome in [first { $0.identifier == "companion-chat-header" },
                       first { $0.label.hasPrefix("UI preview") }].compactMap({ $0 }) {
            top = max(top, chrome.maxY)
        }
        var bottom = screen.maxY
        for chrome in [first { $0.identifier == "companion-composer-region" },
                       first { $0.elementType == .staticText && $0.identifier == "companion-chat-activity" },
                       first { $0.elementType == .keyboard }, first { $0.elementType == .tabBar }].compactMap({ $0 }) {
            bottom = min(bottom, chrome.minY)
        }
        for identifier in ["companion-pinned-decision", "companion-latest"] {
            if let overlay = first({ $0.identifier == identifier }) {
                let visible = overlay.intersection(screen)
                if !visible.isNull && !visible.isEmpty { bottom = min(bottom, visible.minY) }
            }
        }
        return CGRect(x: screen.minX, y: top + 8, width: screen.width, height: max(0, bottom - top - 16))
    }

    /// Short held drags until `element` sits in the clear transcript area. The transcript scrolls under the floating
    /// header, where XCUI still counts an element as hittable but a tap lands on the bar. Taller elements need only
    /// start inside it. `travel` is the share of the clear area one drag covers; a longer one suits a short element a
    /// long way off. The caller asserts the result.
    @discardableResult
    func scrollIntoClearArea(_ element: XCUIElement, in app: XCUIApplication, maxDrags: Int = 12, travel: CGFloat = 0.4,
                             file: StaticString = #filePath, line: UInt = #line) -> Bool {
        func isClear(of area: CGRect) -> Bool {
            guard element.exists, element.isHittable else { return false }
            let frame = element.frame
            guard frame.minY >= area.minY else { return false }
            return frame.height > area.height || frame.maxY <= area.maxY
        }
        for _ in 0..<maxDrags {
            checkTimeLeft("moving \(element) clear of the floating chrome", file: file, line: line)
            let area = clearTranscriptArea(in: app)
            if isClear(of: area) { return true }
            guard area.height > 40 else { return false }
            // Content above the clear area comes down; content below it goes up. Held, so it doesn't fling past.
            let above = !element.exists || element.frame.minY < area.minY
            let origin = app.coordinate(withNormalizedOffset: .zero)
            func point(_ fraction: CGFloat) -> XCUICoordinate {
                origin.withOffset(CGVector(dx: area.midX - app.frame.minX, dy: area.minY + area.height * fraction - app.frame.minY))
            }
            let high = 0.5 - travel / 2, low = 0.5 + travel / 2
            point(above ? high : low).press(forDuration: 0.05, thenDragTo: point(above ? low : high),
                                            withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        return isClear(of: clearTranscriptArea(in: app))
    }

    /// The plain timeline exposes off-screen frames. Choose direction from geometry instead of assuming it opens
    /// at a particular edge, and keep gestures between the header and composer.
    func bringTranscriptRowIntoView(_ row: XCUIElement, in app: XCUIApplication, maxGestures: Int = 40) -> Bool {
        let height = app.windows.firstMatch.frame.height
        for _ in 0..<maxGestures {
            checkTimeLeft("bringing transcript content into view")
            if row.exists && row.frame.minY > height * 0.23 && row.frame.maxY < height * 0.72 && row.isHittable { return true }
            let above = row.exists && row.frame.minY < height * 0.23
            // The floating Latest button can cover the old 65%-of-window drag origin.
            // Start and end inside the unobscured transcript so the scroll view receives the gesture.
            let area = clearTranscriptArea(in: app)
            guard area.height > 40 else { return row.exists && row.isHittable }
            let origin = app.coordinate(withNormalizedOffset: .zero)
            func point(_ fraction: CGFloat) -> XCUICoordinate {
                origin.withOffset(CGVector(dx: area.midX - app.frame.minX,
                                           dy: area.minY + area.height * fraction - app.frame.minY))
            }
            let from = point(above ? 0.25 : 0.75)
            let to = point(above ? 0.75 : 0.25)
            from.press(forDuration: 0.05, thenDragTo: to)
        }
        return row.exists && row.isHittable
    }

    /// A compact activity fold can be tappable at the end of a short transcript without its entire AX frame
    /// fitting above a fixed screen fraction. Keep this acceptance separate from images/links whose callers
    /// require their whole frame visible (including with approval cards and a keyboard open).
    private func bringActivityFoldIntoView(_ row: XCUIElement, in app: XCUIApplication, maxGestures: Int = 40) -> Bool {
        let height = app.windows.firstMatch.frame.height
        let composer = app.descendants(matching: .any).matching(identifier: "companion-composer").firstMatch
        let top = max(app.navigationBars.firstMatch.frame.maxY, height * 0.15)
        let bottom = composer.exists ? composer.frame.minY : height * 0.72
        let viewport = CGRect(x: 0, y: top, width: app.windows.firstMatch.frame.width, height: max(0, bottom - top))
        for _ in 0..<maxGestures {
            checkTimeLeft("bringing transcript content into view")
            let before = row.exists ? row.frame : nil
            if let before, before.minY >= top && before.maxY <= bottom && row.isHittable { return true }
            let above = before.map { $0.minY < top } ?? false
            let high = (top + viewport.height * 0.25) / height
            let low = (top + viewport.height * 0.75) / height
            let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: above ? high : low))
            let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: above ? low : high))
            from.press(forDuration: 0.05, thenDragTo: to)
            if let before, row.exists {
                let after = row.frame
                if abs(after.minY - before.minY) < 1 && abs(after.maxY - before.maxY) < 1 {
                    // A short transcript cannot move its last fold further up. Do not burn forty drags:
                    // require a visible, hittable target, and let the caller prove its tap actually acts.
                    print("[transcript-target] stoppedAtBoundary=true minY=\(after.minY) maxY=\(after.maxY) viewportTop=\(top) viewportBottom=\(bottom)")
                    return viewport.intersects(after) && row.isHittable
                }
            }
        }
        return row.exists && viewport.intersects(row.frame) && row.isHittable
    }

    /// Routine traffic now starts compact. Expand enclosing activity rows without changing inner routed folds.
    func revealActivityContent(_ target: XCUIElement, in app: XCUIApplication, timeout: TimeInterval = 20) {
        let end = Date().addingTimeInterval(timeout)
        repeat {
            if target.exists { return }
            let groups = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'companion-activity-' AND value == 'Collapsed'"))
            if let candidate = groups.allElementsBoundByIndex.last {
                let group = app.buttons[candidate.identifier]
                XCTAssertTrue(bringActivityFoldIntoView(group, in: app))
                tapToExpand(group)
            } else { _ = target.waitForExistence(timeout: 1) }
        } while Date() < end
        XCTAssertTrue(target.exists, "Activity must expose its content")
    }

    func pixelAligned(rect frame: CGRect) -> CGRect {
        CGRect(x: pixelAligned(frame.minX), y: pixelAligned(frame.minY), width: pixelAligned(frame.width), height: pixelAligned(frame.height))
    }

    /// Whether `outer` contains `inner` once both are on the display's pixel grid.
    func pixelContains(_ outer: CGRect, _ inner: CGRect) -> Bool {
        // Round each edge in the same way. Rounding origin and size separately, then adding
        // them inside CGRect.contains, can put equal bottom edges on opposite sides of one ULP.
        // Comparing rounded edges adds no tolerance: a real one-pixel overflow still fails.
        pixelAligned(inner.minX) >= pixelAligned(outer.minX)
            && pixelAligned(inner.minY) >= pixelAligned(outer.minY)
            && pixelAligned(inner.maxX) <= pixelAligned(outer.maxX)
            && pixelAligned(inner.maxY) <= pixelAligned(outer.maxY)
    }

    /// Waits for `predicate` to hold for `element`, for at most `timeout` seconds.
    func waitFor(_ element: XCUIElement, _ predicate: NSPredicate, timeout: TimeInterval) -> Bool {
        XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout) == .completed
    }

    /// Stability needs two observations of one frame. On hosted runners one portrait evaluation (existence, frame
    /// and an isHittable snapshot) took ~4s (run 43962841990: 54.23s → 58.18s), so 5s admitted only one.
    /// 15s fits at least three such observations; the conditions and the single touch are unchanged.
    static let pinnedReviewReadinessBudget: TimeInterval = 15

    /// #448 keeps full Review in the request title's native long-press menu.
    /// The popup and the visible compact Review must have distinct, unique identifiers.
    func openPinnedDecisionReview(in app: XCUIApplication, until destination: XCUIElement,
                                  file: StaticString = #filePath, line: UInt = #line) {
        let title = app.buttons["companion-decision-show-in-chat"]
        XCTAssertTrue(title.waitForExistence(timeout: 5), file: file, line: line)
        let requestTitle = title.label
        let visibleReviewCount = app.buttons.matching(identifier: "companion-review-approval").count
        XCTAssertLessThanOrEqual(visibleReviewCount, 1, "One visible Review control before opening the menu", file: file, line: line)
        title.press(forDuration: 0.8)
        let item = app.buttons["companion-decision-review-menu"]
        XCTAssertTrue(item.waitForExistence(timeout: 5), file: file, line: line)
        XCTAssertEqual(app.buttons.matching(identifier: "companion-decision-review-menu").count, 1,
                       "One native Review item", file: file, line: line)
        XCTAssertEqual(app.buttons.matching(identifier: "companion-review-approval").count, visibleReviewCount,
                       "The separate compact Review ID remains unique with the menu open", file: file, line: line)
        XCTAssertTrue(item.label.contains(requestTitle), "Review retains the selected request identity", file: file, line: line)
        // Like WakeFocus's native menu admission, require stable visible geometry before ONE touch.
        // iOS 26 may report the visible native popup item as not hittable in landscape only.
        let landscape = app.frame.width > app.frame.height
        var lastFrame: CGRect?
        var unchangedSince = ContinuousClock.now
        let started = ContinuousClock.now
        let settled = waitFor(item, NSPredicate { _, _ in
            guard item.exists && (landscape || item.isHittable) else {
                lastFrame = nil
                return false
            }
            let frame = item.frame
            guard !frame.isEmpty, frame.minX.isFinite, frame.minY.isFinite,
                  frame.maxX.isFinite, frame.maxY.isFinite, self.pixelContains(app.frame, frame) else {
                lastFrame = nil
                return false
            }
            if lastFrame != frame {
                lastFrame = frame
                unchangedSince = .now
                return false
            }
            return unchangedSince.duration(to: .now) >= .milliseconds(500)
        }, timeout: Self.pinnedReviewReadinessBudget)
        // A self-dismissing menu can take the item with it. Reading a missing element's frame or label would end
        // the test on a snapshot error before the XCTFail below says what went wrong.
        let present = item.exists
        let frame = present ? item.frame : .zero
        let hittable = present && item.isHittable
        let readiness = "settled=\(settled) elapsed=\(started.duration(to: .now)) frame=\(frame) hittable=\(hittable) landscape=\(landscape) label=\(present ? item.label : "gone")"
        print("PINNED_REVIEW_READY \(readiness)")
        let details = XCTAttachment(string: readiness)
        details.name = "Native Review readiness before ONE measured touch"; details.lifetime = .keepAlways; add(details)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "Native Review menu before ONE measured touch"; shot.lifetime = .keepAlways; add(shot)
        guard settled, frame == lastFrame, frame == item.frame, !frame.isEmpty,
              frame.minX.isFinite, frame.minY.isFinite, frame.maxX.isFinite, frame.maxY.isFinite,
              pixelContains(app.frame, frame), landscape || hittable else {
            XCTFail("The native Review item must stay contained and unchanged for at least 500ms within \(Int(Self.pinnedReviewReadinessBudget))s", file: file, line: line)
            return
        }
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap()
        XCTAssertTrue(destination.waitForExistence(timeout: 10), "Review opens after ONE measured menu-item touch", file: file, line: line)
    }

    private func failureMessage(_ message: String, default fallback: String) -> String { message.isEmpty ? fallback : message }
}
