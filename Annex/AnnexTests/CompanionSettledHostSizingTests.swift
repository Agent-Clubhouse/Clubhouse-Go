import XCTest
import SwiftUI
import UIKit
import ClubhouseTransport
@testable import ClubhouseGo

/// Hosted sizing, reflow, jumps and scroll position for the settled transcript (Refs #1313).
@MainActor final class CompanionSettledHostSizingTests: CompanionSettledHostTestCase {
    func testJumpToOffWindowAndInWindowSettledTargetResolvesThroughFrameSink() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        // 180 items so item #5 is outside the initial 150-entry window and item #100 is inside settled history.
        let items: [CompanionTimelineItem] = (0..<180).map { index in
            .message(.init(id: "jump-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant,
                           text: "Jump target message \(index)."))
        }
        store.apply(.timeline(target, items: items, sequence: 6_000, reset: true, sessionID: "jump-sink"))

        let (window, previous) = try makeKeyWindow()
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        let bookmark = store.readingBookmark(for: target)
        try await pump(window, cycles: 30)

        // In-window settled row must have a valid frame reported by CompanionSettledVStackLayout -> CompanionLayoutFrameSink.
        let inWindowFrame = try XCTUnwrap(bookmark.viewport.frames["message:jump-100"],
                                          "In-window settled entry must publish its frame into readingViewport.frames")
        XCTAssertGreaterThan(inWindowFrame.upperBound, inWindowFrame.lowerBound)
        XCTAssertNil(bookmark.viewport.frames["message:jump-5"],
                     "Precondition: item #5 starts outside the initial 150-entry window")

        // Verify frame ordering is strictly monotonic from settled into tail.
        let tailFrame = try XCTUnwrap(bookmark.viewport.frames["message:jump-179"])
        XCTAssertGreaterThan(tailFrame.lowerBound, inWindowFrame.upperBound,
                             "Tail frames must lie strictly below settled frames in scroll content coordinates")
    }

    // MARK: - 6. Tail -> Settled Promotion Jump-Free (<= 1 pt) & Width Reflow

    func testTailToSettledPromotionAndWidthChangeKeepGeometryExact() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let items: [CompanionTimelineItem] = (0..<12).map { index in
            .message(.init(id: "promo-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant,
                           text: "Promotion continuity row \(index) with stable wrapped content."))
        }
        store.apply(.timeline(target, items: items, sequence: 7_000, reset: true, sessionID: "promo"))

        let (window, previous) = try makeKeyWindow(size: CGSize(width: 430, height: 932))
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        let bookmark = store.readingBookmark(for: target)
        try await pump(window, cycles: 25)
        let beforePromo = try XCTUnwrap(bookmark.viewport.frames["message:promo-11"])
        let beforeSettledAnchor = try XCTUnwrap(bookmark.viewport.frames["message:promo-5"])

        // Append a new streaming reply, finish it, and wait for quiet settle so `promo-11` promotes
        // from tail -> settled synchronously without a visible jump (<= 1 pt).
        store.apply(.upsert(target, .message(.init(id: "promo-stream", role: .assistant, text: "New turn", isStreaming: true)), sequence: 7_001))
        try await pump(window, cycles: 10)
        store.apply(.upsert(target, .message(.init(id: "promo-stream", role: .assistant, text: "New turn finished", isStreaming: false)), sequence: 7_002))
        try await Task.sleep(for: .milliseconds(500))
        try await pump(window, cycles: 20)

        let afterPromo = try XCTUnwrap(bookmark.viewport.frames["message:promo-11"])
        let afterSettledAnchor = try XCTUnwrap(bookmark.viewport.frames["message:promo-5"])
        XCTAssertEqual(afterSettledAnchor.lowerBound, beforeSettledAnchor.lowerBound, accuracy: 1.0,
                       "Settled anchor row must not jump (> 1 pt) when tail promotes into settled")
        XCTAssertEqual(afterPromo.lowerBound, beforePromo.lowerBound, accuracy: 1.0,
                       "Promoted row must keep its exact Y origin (<= 1 pt) across tail -> settled promotion")
        XCTAssertEqual(afterPromo.upperBound - afterPromo.lowerBound, beforePromo.upperBound - beforePromo.lowerBound, accuracy: 1.0,
                       "Promoted row must keep its exact height (<= 1 pt) across tail -> settled promotion")

        // Simulate rotation / width change and verify settled rows reflow cleanly without overlapping
        // or oscillating (guards against geometry-cycle feedback loops, #1307).
        var resizeUpdateCount = 0
        let oldUpdate = CompanionSettledEnvironmentProbe.onHostUpdate
        CompanionSettledEnvironmentProbe.onHostUpdate = { _ in resizeUpdateCount += 1 }
        defer { CompanionSettledEnvironmentProbe.onHostUpdate = oldUpdate }

        window.frame = CGRect(x: 0, y: 0, width: 760, height: 430)
        try await pump(window, cycles: 25)
        let wideRow5 = try XCTUnwrap(bookmark.viewport.frames["message:promo-5"])
        let wideRow6 = try XCTUnwrap(bookmark.viewport.frames["message:promo-6"])
        let widePromo = try XCTUnwrap(bookmark.viewport.frames["message:promo-11"])
        XCTAssertGreaterThanOrEqual(wideRow6.lowerBound, wideRow5.upperBound - 1, "Settled rows must not overlap after rotation/width change")
        XCTAssertGreaterThan(widePromo.lowerBound, wideRow6.upperBound, "Monotonic layout order must hold after width change")
        XCTAssertLessThan(widePromo.lowerBound, afterPromo.lowerBound - 50,
                          "Widening from 430 -> 760 must update recorded settled row positions (expectedLayoutWidth must not go stale)")
        XCTAssertLessThan(widePromo.upperBound - widePromo.lowerBound, (afterPromo.upperBound - afterPromo.lowerBound) - 10,
                          "Widening from 430 -> 760 must update recorded settled row height as wrapped lines flatten")
        XCTAssertEqual(resizeUpdateCount, 0, "Width/rotation resize must not loop back into settled-host rootView updates")

        // Narrow again (split-view / compact width) and verify recorded frames expand back cleanly.
        window.frame = CGRect(x: 0, y: 0, width: 320, height: 760)
        try await pump(window, cycles: 25)
        let narrowRow5 = try XCTUnwrap(bookmark.viewport.frames["message:promo-5"])
        let narrowRow6 = try XCTUnwrap(bookmark.viewport.frames["message:promo-6"])
        let narrowPromo = try XCTUnwrap(bookmark.viewport.frames["message:promo-11"])
        XCTAssertGreaterThanOrEqual(narrowRow6.lowerBound, narrowRow5.upperBound - 1, "Settled rows must not overlap after narrowing width")
        XCTAssertGreaterThan(narrowPromo.lowerBound, widePromo.lowerBound + 50,
                             "Narrowing from 760 -> 320 must update recorded settled row positions downward")
        XCTAssertGreaterThan(narrowPromo.upperBound - narrowPromo.lowerBound, (widePromo.upperBound - widePromo.lowerBound) + 10,
                             "Narrowing from 760 -> 320 must update recorded settled row height as lines re-wrap")
        XCTAssertEqual(resizeUpdateCount, 0, "Narrowing resize must not loop back into settled-host rootView updates")
    }

    /// Regression for HIGH Finding #1: environment-only updates (Dynamic Type & Bold Text) at unchanged width
    /// and unchanged `settledRevision` must invalidate `CompanionSettledVStackLayout`'s height cache so settled
    /// rows grow without clipping/overlapping and preserve a paused reader's anchor.
    func testEnvironmentOnlyDynamicTypeAndBoldTextChangesReflowSettledRowHeightsWithoutOverlap() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let items: [CompanionTimelineItem] = (0..<8).map { index in
            .message(.init(
                id: "dt-\(index)",
                role: index.isMultiple(of: 2) ? .user : .assistant,
                text: "Dynamic Type reflow paragraph \(index) with enough words to wrap across multiple lines when text size grows."
            ))
        }
        store.apply(.timeline(target, items: items, sequence: 11_000, reset: true, sessionID: "dt-reflow"))

        let counter = AnnexPerformanceCounter(id: .random())
        let driver = SettledEnvironmentTestDriver(
            colorScheme: .light, dynamicTypeSize: .large, reduceMotion: false, legibilityWeight: .regular,
            layoutDirection: .leftToRight, scenePhase: .active, palette: CompanionPalette(theme: .clubhouse, dark: false),
            performanceCounter: counter, openURLTag: "dt", onOpenURL: { _, _ in }
        )

        let (window, previous) = try makeKeyWindow(size: CGSize(width: 390, height: 844))
        let host = UIHostingController(rootView: SettledEnvironmentTestWrapper(driver: driver, store: store, agent: agent))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        let bookmark = store.readingBookmark(for: target)
        try await pump(window, cycles: 30)

        let frame0Before = try XCTUnwrap(bookmark.viewport.frames["message:dt-0"])
        let frame1Before = try XCTUnwrap(bookmark.viewport.frames["message:dt-1"])
        let frame2Before = try XCTUnwrap(bookmark.viewport.frames["message:dt-2"])
        let height0Before = frame0Before.upperBound - frame0Before.lowerBound
        let height1Before = frame1Before.upperBound - frame1Before.lowerBound

        // Mutate ONLY Dynamic Type (.large -> .xxxLarge — both non-accessibility sizes so horizontalPadding & width
        // are IDENTICAL!) + Bold Text at unchanged width and settledRevision.
        driver.dynamicTypeSize = .xxxLarge
        driver.legibilityWeight = .bold
        host.traitOverrides.legibilityWeight = .bold
        try await pump(window, cycles: 30)

        let frame0After = try XCTUnwrap(bookmark.viewport.frames["message:dt-0"])
        let frame1After = try XCTUnwrap(bookmark.viewport.frames["message:dt-1"])
        let frame2After = try XCTUnwrap(bookmark.viewport.frames["message:dt-2"])
        let height0After = frame0After.upperBound - frame0After.lowerBound
        let height1After = frame1After.upperBound - frame1After.lowerBound

        XCTAssertGreaterThan(height0After, height0Before + 8,
                             "Environment-only Dynamic Type Large -> XXXL (identical width) must remeasure settled row 0 height")
        XCTAssertGreaterThan(height1After, height1Before + 8,
                             "Environment-only Dynamic Type Large -> XXXL (identical width) must remeasure settled row 1 height")
        XCTAssertGreaterThanOrEqual(frame1After.lowerBound, frame0After.upperBound - 1,
                                    "Settled rows must not overlap after Dynamic Type/Bold Text reflow")
        XCTAssertGreaterThanOrEqual(frame2After.lowerBound, frame1After.upperBound - 1,
                                    "Settled rows must not overlap after Dynamic Type/Bold Text reflow")
        XCTAssertGreaterThan(frame2After.lowerBound, frame2Before.lowerBound + 15,
                             "Following settled rows must shift down as earlier rows grow")
    }

    /// Regression for HIGH Finding #3: a forward Next-stop jump while `!followLatest` and actively streaming
    /// must update `readingBookmark.position` and NOT snap back to the old bookmark on subsequent chunks.
    func testForwardStopJumpWhileStreamingUpdatesBookmarkAndDoesNotSnapBack() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let items: [CompanionTimelineItem] = (0..<40).map { index in
            .message(.init(id: "stop-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant,
                           text: "Stop jump transcript message \(index) with line 1\nand line 2\nand line 3."))
        } + [
            .message(.init(id: "stop-stream", role: .assistant, text: "Streaming reply", isStreaming: true))
        ]
        store.apply(.timeline(target, items: items, sequence: 13_000, reset: true, sessionID: "stop-jump"))

        var triggerStopJump: ((String?, Bool) -> Void)?
        let oldStopJump = CompanionReadingRestoreProbe.stopJumpController
        CompanionReadingRestoreProbe.stopJumpController = { observedTarget, handler in
            if observedTarget == target { triggerStopJump = handler }
        }

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            CompanionReadingRestoreProbe.stopJumpController = oldStopJump
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        let bookmark = store.readingBookmark(for: target)
        try await pump(window, cycles: 30)
        let jumpHandler = try XCTUnwrap(triggerStopJump)

        // Jump up to an early settled stop (`message:stop-5`) first.
        jumpHandler("message:stop-5", false)
        try await pump(window, cycles: 25)
        XCTAssertFalse(bookmark.position.followsLatest)

        // Now jump FORWARD to a later settled stop (`message:stop-25`) while streaming grows contentHeight.
        let targetFrame = try XCTUnwrap(bookmark.viewport.frames["message:stop-25"])
        jumpHandler("message:stop-25", true)
        XCTAssertEqual(bookmark.position.entryID, "message:stop-25",
                       "Forward stop jump must update readingBookmark.position immediately so streaming cannot snap back")

        // Stream several tall chunks right after the forward jump so `handleReadingFramesUpdated` fires.
        for seq in 13_001...13_005 {
            store.apply(.textDelta(target, messageID: "stop-stream", text: "\nNew streaming line \(seq) adding height.", sequence: seq))
            try await pump(window, cycles: 6)
        }
        try await pump(window, cycles: 20)

        let scrollView = try XCTUnwrap(findScrollView(in: host.view))
        let normalizedOffset = scrollView.contentOffset.y + scrollView.adjustedContentInset.top
        XCTAssertEqual(bookmark.position.entryID, "message:stop-25",
                       "Streaming after a forward stop jump must not revert readingBookmark.position")
        XCTAssertEqual(normalizedOffset, targetFrame.lowerBound, accuracy: 8.0,
                       "Viewport must stay at the jumped settled stop instead of snapping back to stop-5")
    }

    func testWindowHoldIdleTrimDoesNotMoveScrolledUpReader() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let items: [CompanionTimelineItem] = (0..<180).map { index in
            .message(.init(id: "paused-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant,
                           text: "Paused reader continuity message \(index)."))
        }
        store.apply(.timeline(target, items: items, sequence: 10_000, reset: true, sessionID: "paused-trim"))

        let (window, previous) = try makeKeyWindow()
        let hostVC = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = hostVC
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        let bookmark = store.readingBookmark(for: target)
        try await pump(window, cycles: 30)

        // Start a live turn and insert 4 new tools so the window holds `message:paused-30` above 150 entries.
        store.apply(.upsert(target, .message(.init(id: "paused-stream", role: .assistant, text: "Streaming", isStreaming: true)), sequence: 10_001))
        try await pump(window, cycles: 15)
        for i in 1...4 {
            store.apply(.upsert(target, .tool(.init(id: "paused-tool-\(i)", name: "Bash", summary: "Work \(i)", output: nil, state: .running)), sequence: 10_001 + i))
        }
        try await pump(window, cycles: 20)
        XCTAssertNotNil(bookmark.viewport.frames["message:paused-30"])

        // User scrolls up mid-turn to read `message:paused-90` (pausing followLatest).
        let scrollView = try XCTUnwrap(findScrollView(in: hostVC.view))
        let anchorBefore = try XCTUnwrap(bookmark.viewport.frames["message:paused-90"])
        scrollView.setContentOffset(CGPoint(x: 0, y: max(0, anchorBefore.lowerBound - scrollView.adjustedContentInset.top)), animated: false)
        try await pump(window, cycles: 25)
        XCTAssertFalse(bookmark.position.followsLatest,
                       "Scrolling up mid-turn must pause following before testing idle trim")
        let offsetBeforeIdle = scrollView.contentOffset.y
        let anchorBeforeIdle = try XCTUnwrap(bookmark.viewport.frames["message:paused-90"])

        // End the turn while the user is scrolled up reading and wait past the quiet-settle delay.
        for i in 1...4 {
            store.apply(.upsert(target, .tool(.init(id: "paused-tool-\(i)", name: "Bash", summary: "Work \(i)", output: "ok", state: .completed)), sequence: 10_010 + i))
        }
        store.apply(.upsert(target, .message(.init(id: "paused-stream", role: .assistant, text: "All done", isStreaming: false)), sequence: 10_020))
        try await Task.sleep(for: .milliseconds(500))
        try await pump(window, cycles: 25)

        let anchorAfterIdle = try XCTUnwrap(bookmark.viewport.frames["message:paused-90"])
        XCTAssertNotNil(bookmark.viewport.frames["message:paused-30"],
                        "Held rows above a scrolled-up reader must not be evicted when a turn goes idle")
        XCTAssertEqual(anchorAfterIdle.lowerBound, anchorBeforeIdle.lowerBound, accuracy: 1.0,
                       "Scrolled-up reader's anchor row must not shift when a turn goes idle")
        XCTAssertEqual(scrollView.contentOffset.y, offsetBeforeIdle, accuracy: 1.0,
                       "Scrolled-up reader's viewport offset must not jump when a turn goes idle")
    }

    /// Regression: calling `measureSize(forWidth: B)` followed by `viewDidLayoutSubviews()` restoring
    /// width A must invalidate B's cached height so a subsequent `measureSize(forWidth: A)` never
    /// returns width B's stale height.
    func testMeasureSizeNeverReturnsWidthBHeightAfterViewDidLayoutSubviewsRestoresWidthA() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let items: [CompanionTimelineItem] = (0..<12).map { index in
            .message(.init(id: "mw-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant,
                           text: "Width-paired cached height regression message \(index) with enough text to wrap at 386 pt."))
        }
        store.apply(.timeline(target, items: items, sequence: 19_500, reset: true, sessionID: "measure-width-pair"))

        let (window, previous) = try makeKeyWindow(size: CGSize(width: 430, height: 932))
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        try await pump(window, cycles: 25)
        let settledVC = try XCTUnwrap(findSettledHostController(in: host))

        let widthA: CGFloat = 386
        let widthB: CGFloat = 716
        let heightA = settledVC.measureSize(forWidth: widthA).height
        let heightB = settledVC.measureSize(forWidth: widthB).height
        XCTAssertGreaterThan(heightA - heightB, 50, "Precondition: 386 pt layout must be taller than 716 pt layout")

        // Simulate UIKit laying out the VC at width A right after measureSize(forWidth: B) cached heightB.
        settledVC.view.bounds = CGRect(x: 0, y: 0, width: widthA, height: heightA)
        settledVC.viewDidLayoutSubviews()

        let remeasuredA = settledVC.measureSize(forWidth: widthA).height
        XCTAssertEqual(remeasuredA, heightA, accuracy: 1.0,
                       "measureSize(forWidth: A) after viewDidLayoutSubviews at width A must return A's height, not B's stale cached height")
    }

    /// Regression for #1316 navigation-bar disappearance (`CompanionVoiceReturnBarGeometryTests`):
    /// Regression for #1316: verifies the chat's navigation bar, title, toolbar controls, back button,
    /// and status-bar scroll-to-top stay intact across mount, late history load, approvals teardown,
    /// remount, live streaming, quiet-settle promotion, and landscape/portrait rotation, while
    /// `CompanionSettledHostViewController` and its child `UIHostingController` remain isolated from
    /// the enclosing `UINavigationController` / `UITabBarController`.
    func testSettledHostKeepsNavigationBarVisibleThroughMountStreamPromotionAndRotation() async throws {
        func findBars(_ view: UIView) -> [UINavigationBar] {
            (view as? UINavigationBar).map { [$0] } ?? view.subviews.flatMap(findBars)
        }
        func findControls(_ view: UIView) -> [UIControl] {
            (view as? UIControl).map { [$0] } ?? view.subviews.flatMap(findControls)
        }
        func isShown(_ view: UIView) -> Bool {
            var current: UIView? = view
            while let each = current {
                if each.isHidden || each.alpha < 0.05 { return false }
                current = each.superview
            }
            return view.window != nil
        }
        func findNavController(_ vc: UIViewController?) -> UINavigationController? {
            guard let vc else { return nil }
            if let nav = vc as? UINavigationController { return nav }
            return vc.children.lazy.compactMap(findNavController).first
        }
        func findSettledVC(_ vc: UIViewController?) -> CompanionSettledHostViewController? {
            guard let vc else { return nil }
            if let settled = vc as? CompanionSettledHostViewController { return settled }
            return vc.children.lazy.compactMap(findSettledVC).first
        }
        func tapNavigationBarControl(in bar: UINavigationBar, matchingLabel: String? = nil, leadingFallback: Bool = false) -> Bool {
            if let label = matchingLabel {
                if let control = findControls(bar).first(where: { isShown($0) && $0.accessibilityLabel == label }) {
                    control.sendActions(for: .touchUpInside)
                    return true
                }
                if CompanionAnimatedGIFRouteTests.activate(label: label, in: bar) {
                    return true
                }
            }
            if leadingFallback {
                let leadingControls = findControls(bar)
                    .filter { isShown($0) && !$0.frame.isEmpty }
                    .sorted { $0.convert($0.bounds, to: bar).minX < $1.convert($1.bounds, to: bar).minX }
                if let leading = leadingControls.first(where: {
                    let typeName = String(describing: type(of: $0))
                    return typeName.contains("Button") && $0.convert($0.bounds, to: bar).minX < bar.bounds.midX
                }) {
                    leading.sendActions(for: .touchUpInside)
                    return true
                }
            }
            return false
        }
        @discardableResult
        func assertBarHealthy(in window: UIWindow, root: UIViewController, expectedTitle: String, expectSettledMounted: Bool, phase: String) throws -> UINavigationBar {
            let nav = try XCTUnwrap(findNavController(root), "\(phase): UINavigationController must exist")
            XCTAssertFalse(nav.isNavigationBarHidden, "\(phase): UINavigationController must not hide navigation bar")
            let shownBars = findBars(window).filter { isShown($0) && !$0.frame.isEmpty }
            let bar = try XCTUnwrap(shownBars.first, "\(phase): visible UINavigationBar must be measured")
            XCTAssertEqual(bar.topItem?.title, expectedTitle, "\(phase): navigation title must remain intact")
            let barControls = findControls(bar).filter(isShown)
            XCTAssertFalse(barControls.isEmpty, "\(phase): navigation bar controls must stay visible")
            if expectSettledMounted {
                let settled = try XCTUnwrap(findSettledVC(root), "\(phase): settled host VC must be mounted")
                XCTAssertNotNil(settled.parent, "\(phase): settled host VC must keep UIKit parent containment")
                XCTAssertTrue(settled.hostingController?.parent === settled, "\(phase): child hosting VC must keep UIKit parent containment")
                XCTAssertNil(settled.navigationController, "\(phase): settled host VC must not link to ancestor UINavigationController")
                XCTAssertNil(settled.hostingController?.navigationController, "\(phase): child hosting VC must not link to ancestor UINavigationController")
                XCTAssertNil(settled.tabBarController, "\(phase): settled host VC must not link to ancestor UITabBarController")
                XCTAssertNil(settled.hostingController?.tabBarController, "\(phase): child hosting VC must not link to ancestor UITabBarController")
            }
            return bar
        }

        let store = CompanionStore(service: CompanionPreviewService(showsDispatcher: true))
        store.start()
        let target = CompanionPreviewService.dispatcherTarget
        let started = await CompanionMediaRouteHarness.waitUntil { store.hosts.contains { $0.id == target.hostID } }
        XCTAssertTrue(started)
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now, dispatcher: true)))
        let agent = try XCTUnwrap(store.agent(for: target))

        var closeTapped = false
        var hostUpdateCount = 0
        let oldHostUpdate = CompanionSettledEnvironmentProbe.onHostUpdate
        CompanionSettledEnvironmentProbe.onHostUpdate = { _ in hostUpdateCount += 1 }
        defer { CompanionSettledEnvironmentProbe.onHostUpdate = oldHostUpdate }

        let (window, previous) = try makeKeyWindow()
        let root = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent, isVisible: true, hasExternalLeadingControls: true)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Close Dispatcher", systemImage: "xmark") { closeTapped = true }
                            .labelStyle(.iconOnly).frame(width: 44, height: 44)
                    }
                }
        })
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.shutdown() }

        // 1. Initial mount (empty transcript)
        try await pump(window, cycles: 6)
        try assertBarHealthy(in: window, root: root, expectedTitle: agent.displayName, expectSettledMounted: false, phase: "initial mount")

        // 2. Late history load -> mounts CompanionSettledHostViewController
        await store.load(target)
        let loaded = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return findSettledVC(root)?.hostingController != nil
        }
        XCTAssertTrue(loaded)
        try assertBarHealthy(in: window, root: root, expectedTitle: agent.displayName, expectSettledMounted: true, phase: "after load")

        // 3. Approvals timeline (tears down settled host, mirroring CompanionVoiceReturnBarGeometryTests)
        let approvals: [CompanionTimelineItem] = (1...2).map { index in
            .approval(.init(id: "nav-reg-\(index)", toolName: "Bash", summary: "Run \(index)",
                            title: "Run \(index)",
                            options: [.init(id: "allow-\(index)", label: "Allow", kind: .allowOnce)]))
        }
        store.apply(.timeline(target, items: approvals, sequence: 1_000_000, reset: false, sessionID: "nav-reg"))
        let tornDown = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return findSettledVC(root) == nil
        }
        XCTAssertTrue(tornDown, "Approvals timeline must tear down settled host")
        try assertBarHealthy(in: window, root: root, expectedTitle: agent.displayName, expectSettledMounted: false, phase: "after approvals teardown")

        // 4. Remount settled host + streaming chunks + quiet-settle promotion (condition-based wait)
        let bookmark = store.readingBookmark(for: target)
        var items: [CompanionTimelineItem] = (0..<24).map {
            .message(.init(id: "nav-m-\($0)", role: $0.isMultiple(of: 2) ? .user : .assistant,
                           text: "Navigation regression message \($0) with enough text to scroll cleanly."))
        }
        store.apply(.timeline(target, items: items, sequence: 1_000_001, reset: true, sessionID: "nav-reg-2"))
        let remountedRevision = store.conversation(for: target).historyRevision
        let remounted = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized
                && bookmark.viewport.historyRevision == remountedRevision
                && findSettledVC(root)?.hostingController != nil
        }
        XCTAssertTrue(remounted)
        // Allow one render after the history task completes so `splitState` anchors the idle tail start.
        try await pump(window, cycles: 5)
        let updatesBeforeStream = hostUpdateCount
        items.append(.message(.init(id: "nav-live", role: .assistant, text: "Streaming chunk 1...", isStreaming: true)))
        store.apply(.upsert(target, items.last!, sequence: 1_000_002))
        try await pump(window, cycles: 5)
        XCTAssertEqual(hostUpdateCount, updatesBeforeStream,
                       "Starting a live stream must keep the prior idle row in tail without rebuilding the settled host")
        try assertBarHealthy(in: window, root: root, expectedTitle: agent.displayName, expectSettledMounted: true, phase: "during stream")

        let updatesBeforePromote = hostUpdateCount
        store.apply(.upsert(target, .message(.init(id: "nav-live", role: .assistant, text: "Streaming chunk 1 finished.", isStreaming: false)), sequence: 1_000_003))
        let promoted = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return hostUpdateCount > updatesBeforePromote && findSettledVC(root)?.hostingController != nil
        }
        XCTAssertTrue(promoted, "Quiet-settle promotion must update the settled host")
        try assertBarHealthy(in: window, root: root, expectedTitle: agent.displayName, expectSettledMounted: true, phase: "after quiet-settle promotion")

        // 5. Landscape and portrait size transitions (condition-based waits on bar width)
        let originalFrame = window.frame
        let landscapeWidth = max(originalFrame.width, originalFrame.height)
        window.frame = CGRect(x: 0, y: 0, width: landscapeWidth, height: min(originalFrame.width, originalFrame.height))
        let landscapeSettled = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return findBars(window).contains { isShown($0) && abs($0.frame.width - landscapeWidth) < 1 }
        }
        XCTAssertTrue(landscapeSettled, "Navigation bar must resize to landscape width")
        try assertBarHealthy(in: window, root: root, expectedTitle: agent.displayName, expectSettledMounted: true, phase: "landscape rotation")

        window.frame = originalFrame
        let portraitSettled = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return findBars(window).contains { isShown($0) && abs($0.frame.width - originalFrame.width) < 1 }
        }
        XCTAssertTrue(portraitSettled, "Navigation bar must resize back to portrait width")
        let dispatcherBar = try assertBarHealthy(in: window, root: root, expectedTitle: agent.displayName, expectSettledMounted: true, phase: "portrait restore")

        // Tap the leading toolbar control ("Close Dispatcher") and verify its action fires.
        XCTAssertTrue(tapNavigationBarControl(in: dispatcherBar, matchingLabel: "Close Dispatcher", leadingFallback: true),
                      "Toolbar control must be tappable inside the navigation bar")
        XCTAssertTrue(closeTapped, "Tapping the toolbar control must invoke its action")

        // 6. Status-bar tap (`scrollViewShouldScrollToTop`) still works
        let scroll = try XCTUnwrap(findScrollView(in: window))
        let atBottom = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized && (scroll.contentOffset.y + scroll.adjustedContentInset.top) > 20
        }
        XCTAssertTrue(atBottom)
        XCTAssertTrue(scroll.delegate?.scrollViewShouldScrollToTop?(scroll) ?? false,
                      "Status-bar scroll-to-top must continue working with isolated settled host")
        let reachedTop = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            abs(scroll.contentOffset.y + scroll.adjustedContentInset.top) <= 1
        }
        XCTAssertTrue(reachedTop, "Status-bar scroll-to-top must reach physical top")
        try assertBarHealthy(in: window, root: root, expectedTitle: agent.displayName, expectSettledMounted: true, phase: "after status-bar tap")

        // 7. Pushed chat inside CompanionRootView (TabView + NavigationStack): back button, title,
        //    toolbar, tab bar, and settled-host isolation all stay intact — and tapping Back pops the chat.
        let pushedStore = CompanionStore(service: CompanionPreviewService(showsDispatcher: true))
        pushedStore.start()
        let pushedTarget = CompanionPreviewService.target
        let pushedStarted = await CompanionMediaRouteHarness.waitUntil { pushedStore.hosts.contains { $0.id == pushedTarget.hostID } }
        XCTAssertTrue(pushedStarted)
        pushedStore.apply(.hosts(CompanionPreviewService.hosts(now: .now, dispatcher: true)))
        let pushedAgent = try XCTUnwrap(pushedStore.agent(for: pushedTarget))
        let suite = "settled-nav-pushed-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let preferences = CompanionPreferences(defaults: defaults)
        var navigation: Binding<CompanionNavigation>?
        let oldNavProbe = CompanionHomeBuildProbe.navigation
        CompanionHomeBuildProbe.navigation = { navigation = $0 }
        let (pushedWindow, pushedPrevious) = try makeKeyWindow()
        let pushedRoot = UIHostingController(rootView: CompanionRootView(store: pushedStore, preferences: preferences, onPair: {}, onSettings: {}))
        pushedWindow.rootViewController = pushedRoot
        pushedWindow.makeKeyAndVisible()
        defer {
            CompanionHomeBuildProbe.navigation = oldNavProbe
            pushedWindow.isHidden = true; pushedWindow.rootViewController = nil; pushedPrevious?.makeKey()
            pushedStore.shutdown(); defaults.removePersistentDomain(forName: suite)
        }
        let navReady = await CompanionMediaRouteHarness.waitUntil { navigation != nil }
        XCTAssertTrue(navReady)
        var navState = try XCTUnwrap(navigation).wrappedValue
        navState.open(pushedTarget, hosts: pushedStore.hosts)
        navigation?.wrappedValue = navState
        await pushedStore.load(pushedTarget)
        let pushedMounted = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            pushedWindow.layoutIfNeeded()
            guard findSettledVC(pushedRoot)?.hostingController != nil,
                  let nav = findNavController(pushedRoot),
                  nav.viewControllers.count >= 2,
                  nav.transitionCoordinator == nil else {
                return false
            }
            return true
        }
        XCTAssertTrue(pushedMounted)
        try await pump(pushedWindow, cycles: 4)
        let pushedBar = try assertBarHealthy(in: pushedWindow, root: pushedRoot, expectedTitle: pushedAgent.displayName, expectSettledMounted: true, phase: "pushed chat")
        let pushedNav = try XCTUnwrap(findNavController(pushedRoot))
        XCTAssertGreaterThanOrEqual(pushedNav.viewControllers.count, 2, "Pushed chat must remain pushed on NavigationStack with back navigation intact")

        // Tap the native Back button in the pushed navigation bar and verify it pops the stack.
        XCTAssertTrue(tapNavigationBarControl(in: pushedBar, matchingLabel: "Back", leadingFallback: true),
                      "Back button must be tappable inside the pushed navigation bar")
        let popped = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            pushedWindow.layoutIfNeeded()
            return pushedNav.viewControllers.count == 1
        }
        XCTAssertTrue(popped, "Tapping the native Back button must pop the pushed chat")
    }

    /// Regression for #1316 reopen stall (1b): when `CompanionSettledHostViewController` runs
    /// `viewDidLoad` and `layoutIfNeeded` while `window == nil` and is later attached to a window
    /// with the exact same bounds, it must still synchronize child hosting layout so `frameSink`
    /// receives settled row frames.
    func testSettledHostSyncsChildLayoutWhenAttachedToWindowWithUnchangedBounds() async throws {
        let store = CompanionStore(service: SettledHostMockService())
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        let items: [CompanionTimelineItem] = (0..<8).map { index in
            .message(.init(id: "offwin-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant,
                           text: "Off-window mount row \(index) with steady height."))
        }
        store.apply(.timeline(target, items: items, sequence: 1, reset: true, sessionID: "offwin"))

        let rows = store.timelineRows(for: target)
        let entries = CompanionTimelineEntry.entries(for: rows)
        let cache = CompanionTranscriptSectionCache(collectsScopeMetadata: true)
        let revision = cache.update(
            entries: entries,
            removesLeadingTopPadding: true,
            hintRowID: nil,
            queuePositions: [:],
            target: target,
            entryCapabilities: [],
            entryState: .init(
                canRetry: false,
                canRemoveQueued: false,
                canRespond: false,
                persistentApprovals: false,
                hostName: nil,
                richContentAvailable: false,
                richContentUnavailableMessage: "",
                recoveryIsVisible: false
            )
        )
        let viewport = CompanionReadingViewport()
        let signal = CompanionLayoutFrameSignal()
        let visibility = CompanionTranscriptViewportVisibility()
        let sink = CompanionLayoutFrameSink()
        sink.shouldNotifySignal = false
        sink.bind(viewport: viewport, signal: signal, visibility: visibility)
        sink.updateRoot(topPadding: 24, settledOriginY: 0, tailOriginY: nil, contentHeight: 800)

        let invalidator = CompanionSettledLayoutInvalidator()
        let snapshot = CompanionSettledEnvironmentSnapshot(
            colorScheme: .light,
            dynamicTypeSize: .large,
            reduceMotion: false,
            legibilityWeight: nil,
            layoutDirection: .leftToRight,
            scenePhase: .active,
            palette: CompanionPalette(theme: .clubhouse, dark: false),
            contentPresenter: nil,
            fullEventPresenter: nil,
            markdownBlockPresenter: nil,
            senderResolver: CompanionSenderResolver(agents: []),
            performanceCounterID: nil,
            openURLRelayID: nil,
            standaloneOpenURLToken: 0
        )
        let refs = CompanionSettledEnvironmentRefs(
            performanceCounter: nil,
            openURLRelay: nil,
            fallbackOpenURL: nil,
            invalidator: invalidator,
            viewportVisibility: visibility
        )
        let vc = CompanionSettledHostViewController(
            revision: revision,
            cache: cache,
            store: store,
            expansion: store.transcriptExpansion(for: target),
            frameSink: sink,
            environment: snapshot,
            refs: refs
        )
        defer { vc.teardown(); store.stop() }

        // Trigger viewDidLoad + viewDidLayoutSubviews off-window (`window == nil`) at fixed bounds.
        let fixedFrame = CGRect(x: 0, y: 0, width: 358, height: 800)
        vc.view.frame = fixedFrame
        vc.view.setNeedsLayout()
        vc.view.layoutIfNeeded()
        XCTAssertEqual(vc.windowChildLayoutSyncCount, 0,
                       "Off-window layout must not consume the initial on-window child layout sync")
        XCTAssertEqual(vc.hostingController?.view.frame, CGRect(origin: .zero, size: fixedFrame.size),
                       "Precondition: child frame already matches fixedFrame before window attachment")
        // Clear any frames from off-window layout to simulate UIKit skipping child SwiftUI placement while detached.
        sink.clearSettled()
        viewport.frames.removeAll()

        // Attach to a real key window with the EXACT SAME bounds and lay out.
        let (window, previous) = try makeKeyWindow()
        let container = UIViewController()
        window.rootViewController = container
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        container.addChild(vc)
        vc.view.frame = fixedFrame
        container.view.addSubview(vc.view)
        vc.didMove(toParent: container)
        window.layoutIfNeeded()

        let synced = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(3)) {
            window.layoutIfNeeded()
            return vc.windowChildLayoutSyncCount >= 1 && viewport.frames["message:offwin-0"] != nil
        }
        XCTAssertTrue(synced, "Attaching CompanionSettledHostViewController to a window with unchanged bounds must sync child layout and report settled frames")
    }

    /// Regression for go-rev-1214 P3 (`scheduleOuterResize` off-window) and P2 (`.tracking` touch without
    /// movement): an off-window child height resize must NOT clear `needsChildLayoutSync`, so attaching to
    /// a window with identical bounds still runs child layout sync.
    func testOffWindowOuterResizeKeepsAttachChildLayoutSync() async throws {
        let store = CompanionStore(service: SettledHostMockService())
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)

        let items: [CompanionTimelineItem] = (0..<12).map { index in
            .message(.init(id: "offwin-resize-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant,
                           text: "Off-window resize message \(index)."))
        }
        store.apply(.timeline(target, items: items, sequence: 62_000, reset: true, sessionID: "offwin-resize"))

        let cache = CompanionTranscriptSectionCache(collectsScopeMetadata: true)
        let rows = store.timelineRows(for: target)
        let entries = CompanionTimelineEntry.entries(for: rows)
        let revision = cache.update(
            entries: entries,
            removesLeadingTopPadding: true,
            hintRowID: nil,
            queuePositions: [:],
            target: target,
            entryCapabilities: [],
            entryState: .init(
                canRetry: false,
                canRemoveQueued: false,
                canRespond: false,
                persistentApprovals: false,
                hostName: nil,
                richContentAvailable: false,
                richContentUnavailableMessage: "",
                recoveryIsVisible: false
            )
        )
        let viewport = CompanionReadingViewport()
        let signal = CompanionLayoutFrameSignal()
        let visibility = CompanionTranscriptViewportVisibility()
        let sink = CompanionLayoutFrameSink()
        sink.shouldNotifySignal = false
        sink.bind(viewport: viewport, signal: signal, visibility: visibility)
        let invalidator = CompanionSettledLayoutInvalidator()
        let snapshot = CompanionSettledEnvironmentSnapshot(
            colorScheme: .light,
            dynamicTypeSize: .large,
            reduceMotion: false,
            legibilityWeight: nil,
            layoutDirection: .leftToRight,
            scenePhase: .active,
            palette: CompanionPalette(theme: .clubhouse, dark: false),
            contentPresenter: nil,
            fullEventPresenter: nil,
            markdownBlockPresenter: nil,
            senderResolver: CompanionSenderResolver(agents: []),
            performanceCounterID: nil,
            openURLRelayID: nil,
            standaloneOpenURLToken: 0
        )
        let refs = CompanionSettledEnvironmentRefs(
            performanceCounter: nil,
            openURLRelay: nil,
            fallbackOpenURL: nil,
            invalidator: invalidator,
            viewportVisibility: visibility
        )
        let vc = CompanionSettledHostViewController(
            revision: revision,
            cache: cache,
            store: store,
            expansion: store.transcriptExpansion(for: target),
            frameSink: sink,
            environment: snapshot,
            refs: refs
        )
        defer { vc.teardown(); store.stop() }

        // Lay out off-window, then trigger `noteChildLayoutHeightChanged` -> `scheduleOuterResize()`
        // while STILL off-window (`view.window == nil`). `needsChildLayoutSync` must stay true!
        let measuredSize = vc.measureSize(forWidth: 393)
        vc.view.frame = CGRect(origin: .zero, size: measuredSize)
        vc.view.layoutIfNeeded()
        vc.noteChildLayoutHeightChanged(measuredSize.height + 20)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(vc.windowChildLayoutSyncCount, 0,
                       "Off-window scheduleOuterResize must not claim on-window child layout sync")

        // Attach to window with unchanged bounds: the on-window layout sync must still run!
        let (window, previous) = try makeKeyWindow(size: CGSize(width: 393, height: max(852, measuredSize.height + 40)))
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        let container = UIViewController()
        window.rootViewController = container
        window.makeKeyAndVisible()

        container.addChild(vc)
        vc.view.frame = CGRect(origin: .zero, size: CGSize(width: 393, height: measuredSize.height + 20))
        container.view.addSubview(vc.view)
        vc.didMove(toParent: container)
        container.view.layoutIfNeeded()
        try await pump(window, cycles: 5)

        XCTAssertGreaterThanOrEqual(vc.windowChildLayoutSyncCount, 1,
                                    "Attaching to window after an off-window outer resize must still run child layout sync")
    }

    /// Regression: if `CompanionSettledHostViewController` has a non-empty `cache.rowOrder` on window
    /// while `frameSink.hasSettledLocalFrames` is false and `hosting.view.frame` already equals
    /// `targetFrame`, both `viewDidLayoutSubviews()` and `invalidateChildLayout()` must force
    /// `CompanionSettledVStackLayout.placeSubviews` to repopulate `settledLocalFrames`.
    func testSettledHostRepopulatesMissingSettledFramesWhenHostingFrameMatchesTarget() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let items: [CompanionTimelineItem] = (0..<16).map { index in
            .message(.init(id: "repop-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant,
                           text: "Settled frame repopulation regression row \(index)."))
        }
        store.apply(.timeline(target, items: items, sequence: 86_000, reset: true, sessionID: "repop-settled-frames"))

        var boundSink: CompanionLayoutFrameSink?
        let oldBind = CompanionSettledEnvironmentProbe.onFrameSinkBind
        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            CompanionSettledEnvironmentProbe.onFrameSinkBind = oldBind
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            store.stop()
        }
        CompanionSettledEnvironmentProbe.onFrameSinkBind = { sink, _ in boundSink = sink }

        let ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return boundSink?.hasSettledLocalFrames == true
        }
        XCTAssertTrue(ready)
        let sink = try XCTUnwrap(boundSink)
        let settledVC = try XCTUnwrap(findSettledHostController(in: host))
        let hosting = try XCTUnwrap(settledVC.hostingController)
        XCTAssertEqual(hosting.view.frame, CGRect(origin: .zero, size: settledVC.view.bounds.size),
                       "Precondition: hosting.view.frame already matches targetFrame")

        // 1. Simulate missing settled frames while hosting.view.frame == targetFrame:
        //    viewDidLayoutSubviews() must synchronously repopulate settledLocalFrames.
        sink.clearSettled()
        XCTAssertFalse(sink.hasSettledLocalFrames)
        settledVC.viewDidLayoutSubviews()
        XCTAssertTrue(sink.hasSettledLocalFrames,
                      "viewDidLayoutSubviews() must repopulate missing settledLocalFrames even when hosting.view.frame == targetFrame")

        // 2. Simulate missing settled frames during restoreReadingPosition's `settledInvalidator.invalidate()`:
        //    invalidateChildLayout() must repopulate settledLocalFrames on the coalesced pass.
        sink.clearSettled()
        XCTAssertFalse(sink.hasSettledLocalFrames)
        settledVC.invalidateChildLayout()
        let repopulated = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(3)) {
            window.layoutIfNeeded()
            return sink.hasSettledLocalFrames
        }
        XCTAssertTrue(repopulated,
                      "invalidateChildLayout() must repopulate missing settledLocalFrames even when measured height is unchanged")
    }
}
