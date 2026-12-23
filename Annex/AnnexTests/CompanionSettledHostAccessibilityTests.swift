import XCTest
import SwiftUI
import UIKit
import ClubhouseTransport
@testable import ClubhouseGo

/// Hosted accessibility order and VoiceOver focus for the settled transcript (Refs #1313).
@MainActor final class CompanionSettledHostAccessibilityTests: CompanionSettledHostTestCase {
    func testAccessibilityTraversalKeepsSettledActivityBeforeStreamingTailWithoutHostUpdates() async throws {
        // Hosted XCTest does not load the platform AX adapters automatically. Load the
        // simulator's adapters before mounting this direct root (the UI test covers ScrollView).
        try loadAccessibilityBundles()
        let store = CompanionStore(service: SettledHostMockService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        store.apply(.timeline(target, items: [
            .message(.init(id: "question", role: .user, text: "Check the build")),
            .tool(.init(id: "settled-order", name: "Read", summary: "Read history", output: nil, state: .completed)),
            .message(.init(id: "answer", role: .assistant, text: "Earlier answer")),
            .message(.init(id: "stream-order", role: .assistant, text: "Checking", isStreaming: true)),
            .tool(.init(id: "live-order", name: "Bash", summary: "Build running", output: nil, state: .running))
        ], sequence: 3_000, reset: true, sessionID: "accessibility-order"))

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: AccessibilityTranscriptRootHarness(store: store, target: target))
        window.rootViewController = host
        window.makeKeyAndVisible()
        var hostUpdates = 0
        let oldProbe = CompanionSettledEnvironmentProbe.onHostUpdate
        defer {
            CompanionSettledEnvironmentProbe.onHostUpdate = oldProbe
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            store.stop()
        }
        try await pump(window, cycles: 30)
        XCTAssertNotNil(findSettledHostController(in: host))

        // UIKit snapshots enumerate matches breadth first; VoiceOver traverses each
        // container before its next sibling. Verify both orders and that tail rows are not shallower.
        func activities(breadthFirst: Bool) -> [(String, Int)] {
            var pending: [(NSObject, Int)] = [(host.view, 0)]
            var visited: Set<ObjectIdentifier> = []
            var result: [(String, Int)] = []
            while !pending.isEmpty {
                let (element, depth) = pending.removeFirst()
                guard visited.insert(ObjectIdentifier(element)).inserted else { continue }
                let selector = NSSelectorFromString("accessibilityIdentifier")
                if element.responds(to: selector),
                   let id = element.perform(selector)?.takeUnretainedValue() as? String,
                   id.hasPrefix("companion-activity-") {
                    result.append((id, depth))
                }
                var children = element.accessibilityElements as? [NSObject] ?? []
                if children.isEmpty {
                    let count = element.accessibilityElementCount()
                    if count > 0 && count != NSNotFound {
                        children = (0..<count).compactMap { element.accessibilityElement(at: $0) as? NSObject }
                    } else if let view = element as? UIView {
                        children = view.subviews
                    }
                }
                let next = children.map { ($0, depth + 1) }
                if breadthFirst { pending.append(contentsOf: next) }
                else { pending.insert(contentsOf: next, at: 0) }
            }
            return result
        }
        func assertOrder(file: StaticString = #filePath, line: UInt = #line) {
            for breadthFirst in [true, false] {
                let found = activities(breadthFirst: breadthFirst)
                XCTAssertEqual(found.map(\.0), ["companion-activity-tool:settled-order", "companion-activity-tool:live-order"],
                               "AX traversal must match chronology (breadthFirst=\(breadthFirst))", file: file, line: line)
                if found.count == 2 {
                    XCTAssertLessThanOrEqual(found[0].1, found[1].1, "Tail rows must not precede settled rows by AX depth", file: file, line: line)
                }
            }
        }
        assertOrder()
        CompanionSettledEnvironmentProbe.onHostUpdate = { _ in hostUpdates += 1 }
        for sequence in 3_001...3_006 {
            store.apply(.textDelta(target, messageID: "stream-order", text: " chunk", sequence: sequence))
            store.setDraft("Draft \(sequence)", for: target)
            try await pump(window, cycles: 2)
        }
        assertOrder()
        XCTAssertEqual(hostUpdates, 0, "AX grouping must preserve settled-host isolation during streaming and typing")
    }

    // MARK: - 5. VoiceOver Focus Scrolling & Settled Frame-Sink Jumps (In-Window + Off-Window)

    /// Rows more than a screen away aren't drawn (`CompanionFarRowDrawing`), but VoiceOver must still be able to reach them.
    func testRowsFarFromTheScreenAreNotDrawnButStayAccessible() async throws {
        try loadAccessibilityBundles()
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))
        store.apply(.timeline(target, items: (0..<40).map { index in
            .message(.init(id: "far-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant,
                           text: "Far row \(index) starts here.\nLine two of the row.\nLine three of the row."))
        }, sequence: 5_000, reset: true, sessionID: "far-rows"))

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }
        try await pump(window, cycles: 35)
        let scrollView = try XCTUnwrap(findScrollView(in: host.view))
        let visibility = try XCTUnwrap(findSettledHostController(in: host)?.hostingController?.rootView.refs.viewportVisibility)
        let first = visibility.token(for: "message:far-0"), last = visibility.token(for: "message:far-39")
        XCTAssertTrue(first.isFar, "The first row must be more than a screen above, so its drawing is dropped")
        XCTAssertFalse(last.isFar)
        let drawn = drawnRows(in: scrollView)
        XCTAssertGreaterThan(drawn.near, 0, "Rows on screen are drawn")
        XCTAssertEqual(drawn.far, 0, "Far rows must release their drawing, not only hide it (#1100)")

        // Row 39 is in the live tail; this walk reaches only the settled rows, with or without the far-row effect.
        let settled = Set(0..<39)
        XCTAssertEqual(reachableRows(in: host.view), settled, "VoiceOver must reach every settled row from the bottom")

        scrollView.setContentOffset(CGPoint(x: 0, y: -scrollView.adjustedContentInset.top), animated: false)
        try await pump(window, cycles: 10)
        XCTAssertFalse(first.isFar, "Rows are drawn again once the reader is back")
        XCTAssertTrue(last.isFar)
        XCTAssertEqual(reachableRows(in: host.view), settled, "VoiceOver must reach every settled row from the top")

        // The drawing has to follow the flags by itself. After a jump, nothing may scroll again to refresh it.
        let shown = drawnRows(in: scrollView).near
        let rows = (0..<39).map { visibility.token(for: "message:far-\($0)") }.filter { !$0.isFar }
        XCTAssertFalse(rows.isEmpty)
        rows.forEach { $0.isFar = true }
        try await pump(window, cycles: 10)
        XCTAssertLessThan(drawnRows(in: scrollView).near, shown, "Rows flagged far while nothing scrolls lose their drawing")
        rows.forEach { $0.isFar = false }
        try await pump(window, cycles: 10)
        XCTAssertEqual(drawnRows(in: scrollView).near, shown, "Rows no longer far are drawn again while nothing scrolls")

        // A keyboard in landscape can leave no room between the bars. Rows still show through them.
        host.additionalSafeAreaInsets.bottom = window.bounds.height
        try await pump(window, cycles: 10)
        XCTAssertLessThanOrEqual(scrollView.bounds.inset(by: scrollView.adjustedContentInset).height, 0, "The fixture must leave no room")
        XCTAssertTrue(last.isFar, "Still at the top")
        scrollView.setContentOffset(CGPoint(x: 0, y: scrollView.contentSize.height - scrollView.bounds.height), animated: false)
        try await pump(window, cycles: 10)
        XCTAssertFalse(last.isFar, "Rows behind the bars are drawn after a scroll with no room left")
        XCTAssertTrue(first.isFar)
    }

    private func reachableRows(in root: UIView) -> Set<Int> {
        var pending: [NSObject] = [root], visited: Set<ObjectIdentifier> = [], rows: Set<Int> = []
        while let element = pending.popLast() {
            guard visited.insert(ObjectIdentifier(element)).inserted else { continue }
            if let label = element.accessibilityLabel, label.hasPrefix("Far row "), let row = Int(label.split(separator: " ")[2]) { rows.insert(row) }
            let count = element.accessibilityElementCount()
            if let children = element.accessibilityElements as? [NSObject], !children.isEmpty {
                pending += children
            } else if count > 0 && count != NSNotFound {
                pending += (0..<count).compactMap { element.accessibilityElement(at: $0) as? NSObject }
            } else if let view = element as? UIView {
                pending += view.subviews
            }
        }
        return rows
    }

    /// SwiftUI builds no accessibility tree in a hosted test until these are loaded.
    private func loadAccessibilityBundles() throws {
        let simulatorRoot = ProcessInfo.processInfo.environment["SIMULATOR_ROOT"] ?? ""
        for name in ["UIKit", "SwiftUI"] {
            let bundle = try XCTUnwrap(Bundle(path: simulatorRoot + "/System/Library/AccessibilityBundles/\(name).axbundle"))
            XCTAssertTrue(bundle.load())
        }
    }

    /// Counts the layers that hold drawn content, split by whether they lie more than a screen and a half off screen.
    private func drawnRows(in scrollView: UIScrollView) -> (near: Int, far: Int) {
        let kept = scrollView.bounds.insetBy(dx: -10_000, dy: -1.5 * scrollView.bounds.height)
        var near = 0, far = 0, pending: [CALayer] = [scrollView.layer]
        while let layer = pending.popLast() {
            pending += layer.sublayers ?? []
            guard layer.contents != nil else { continue }
            if kept.intersects(layer.convert(layer.bounds, to: scrollView.layer)) { near += 1 } else { far += 1 }
        }
        return (near, far)
    }

    func testVoiceOverFocusInSettledScrollsEnclosingScrollViewAndPausesFollowing() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let items: [CompanionTimelineItem] = (0..<40).map { index in
            .message(.init(id: "vo-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant,
                           text: "VoiceOver transcript message \(index) with enough content to exceed one screen height.\nLine two of message \(index)."))
        }
        store.apply(.timeline(target, items: items, sequence: 5_000, reset: true, sessionID: "vo-scroll"))

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        try await pump(window, cycles: 35)
        let settledVC = try XCTUnwrap(findSettledHostController(in: host))
        let childView = try XCTUnwrap(settledVC.hostingController?.view)
        let scrollView = try XCTUnwrap(findScrollView(in: host.view))

        // Scroll to the bottom so the top of settled history is well off-screen.
        let maxY = max(0, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
        XCTAssertGreaterThan(maxY, 300, "Fixture must be taller than the viewport")
        scrollView.setContentOffset(CGPoint(x: 0, y: maxY), animated: false)
        window.layoutIfNeeded()

        // Synthesize a VoiceOver-focused accessibility element near the top of the settled host (off-screen).
        let axElement = UIAccessibilityElement(accessibilityContainer: childView)
        let topLocalRect = CGRect(x: 16, y: 20, width: 200, height: 44)
        axElement.accessibilityFrame = window.convert(childView.convert(topLocalRect, to: window), to: nil)

        let scrolled = settledVC.handleAccessibilityFocus(element: axElement, in: scrollView)
        XCTAssertTrue(scrolled, "Off-screen VoiceOver focus inside settled host must scroll the outer UIScrollView")
        try await pump(window, cycles: 10)
        XCTAssertLessThan(scrollView.contentOffset.y, maxY - 100,
                          "Outer UIScrollView must move upward to reveal the focused settled element")
    }

    /// Regression for HIGH Finding #2: VoiceOver focus inside settled history must clear floating header/composer
    /// `adjustedContentInset` bounds AND pause `followLatest` even when focusing an already-visible settled row.
    func testVoiceOverFocusClearsHeaderComposerInsetsAndPausesFollowingOnVisibleSettledRow() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))

        let items: [CompanionTimelineItem] = (0..<35).map { index in
            .message(.init(id: "vo-inset-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant,
                           text: "VoiceOver inset test message \(index) with line 1\nand line 2."))
        } + [
            .message(.init(id: "vo-stream", role: .assistant, text: "Streaming live", isStreaming: true))
        ]
        store.apply(.timeline(target, items: items, sequence: 12_000, reset: true, sessionID: "vo-insets"))

        let (window, previous) = try makeKeyWindow(size: CGSize(width: 430, height: 932))
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        let bookmark = store.readingBookmark(for: target)
        try await pump(window, cycles: 30)
        let settledVC = try XCTUnwrap(findSettledHostController(in: host))
        let childView = try XCTUnwrap(settledVC.hostingController?.view)
        let scrollView = try XCTUnwrap(findScrollView(in: host.view))
        XCTAssertTrue(bookmark.position.followsLatest, "Precondition: chat starts following latest")

        // Part A: Focus an ALREADY-VISIBLE settled row near the middle of the visible viewport while streaming.
        let insets = scrollView.adjustedContentInset
        let visibleMidY = scrollView.contentOffset.y + insets.top + (scrollView.bounds.height - insets.top - insets.bottom) * 0.5
        let visibleRectInScroll = CGRect(x: 20, y: visibleMidY - 22, width: 200, height: 44)
        let visibleElement = UIAccessibilityElement(accessibilityContainer: childView)
        visibleElement.accessibilityFrame = window.convert(scrollView.convert(visibleRectInScroll, to: window), to: nil)

        _ = settledVC.handleAccessibilityFocus(element: visibleElement, in: scrollView)
        try await pump(window, cycles: 10)
        XCTAssertFalse(bookmark.position.followsLatest,
                       "VoiceOver focus on an already-visible settled row must pause followLatest so streaming cannot pull it away")

        // Part B: Focus a settled row hidden BEHIND the top floating header inset (inside raw scrollView.bounds
        // but above `contentOffset.y + adjustedContentInset.top`).
        let topInset = max(scrollView.adjustedContentInset.top, 80)
        let obscuredY = scrollView.contentOffset.y + topInset * 0.25
        let obscuredRectInScroll = CGRect(x: 20, y: obscuredY, width: 200, height: 40)
        let obscuredElement = UIAccessibilityElement(accessibilityContainer: childView)
        obscuredElement.accessibilityFrame = window.convert(scrollView.convert(obscuredRectInScroll, to: window), to: nil)

        let didScroll = settledVC.handleAccessibilityFocus(element: obscuredElement, in: scrollView)
        XCTAssertTrue(didScroll, "Element obscured behind top header inset must scroll into the unobscured viewport")
        // Wait for UIKit's animated `setContentOffset` (~300 ms) to finish settling.
        let scrollDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while ContinuousClock.now < scrollDeadline {
            window.layoutIfNeeded()
            if scrollView.contentOffset.y + scrollView.adjustedContentInset.top <= obscuredRectInScroll.minY + 1 {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        let visibleTopAfter = scrollView.contentOffset.y + scrollView.adjustedContentInset.top
        XCTAssertLessThanOrEqual(visibleTopAfter, obscuredRectInScroll.minY + 1,
                                 "Focused settled element must clear the top floating header inset after scrolling")
    }

    /// Regression for P2-B:
    /// 1. `handleAccessibilityFocus` moving the scroll view to reveal an offscreen settled row must fence
    ///    any older held shifted batch so focus stays at the revealed row (tested downward so `scrolledUp`
    ///    is false and only `handleAccessibilityFocus`'s own reveal callback protects it).
    /// 2. Focusing an already-visible settled row must NOT advance generation, preserving layout compensation
    ///    when content above grows.
    /// 3. A general non-pan `scrolledUp` move must also fence any older held shifted batch.
    func testVoiceOverRevealAndNonPanScrollUpSurviveHeldShiftedBatchWhileVisibleRowKeepsCompensation() async throws {
        let store = CompanionStore(service: SettledHostMockService())
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let items: [CompanionTimelineItem] = (0..<45).map { index in
            .message(.init(
                id: "vo-fence-\(index)",
                role: index.isMultiple(of: 2) ? .user : .assistant,
                text: "VoiceOver fence message \(index) with steady multiline content for vertical spacing."
            ))
        }
        store.apply(.timeline(target, items: items, sequence: 61_000, reset: true, sessionID: "vo-fence"))

        var boundSink: CompanionLayoutFrameSink?
        var stopJump: (@MainActor (String?, Bool) -> Void)?
        let oldBind = CompanionSettledEnvironmentProbe.onFrameSinkBind
        let oldStop = CompanionReadingRestoreProbe.stopJumpController
        let oldDefer = CompanionSettledEnvironmentProbe.deferFrameSignalWake
        CompanionSettledEnvironmentProbe.onFrameSinkBind = { sink, _ in boundSink = sink }
        CompanionReadingRestoreProbe.stopJumpController = { t, handler in if t == target { stopJump = handler } }
        defer {
            CompanionSettledEnvironmentProbe.onFrameSinkBind = oldBind
            CompanionReadingRestoreProbe.stopJumpController = oldStop
            CompanionSettledEnvironmentProbe.deferFrameSignalWake = oldDefer
        }

        let (window, previous) = try makeKeyWindow(size: CGSize(width: 430, height: 932))
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

        let bookmark = store.readingBookmark(for: target)
        let ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized
                && bookmark.viewport.metrics?.isAtTrueBottom == true
                && stopJump != nil && boundSink != nil
                && bookmark.viewport.frames["message:vo-fence-30"] != nil
        }
        XCTAssertTrue(ready)
        let scroll = try XCTUnwrap(findScrollView(in: window))
        let settledVC = try XCTUnwrap(findSettledHostController(in: host))
        let childView = try XCTUnwrap(settledVC.hostingController?.view)
        let jumpHandler = try XCTUnwrap(stopJump)
        let sink = try XCTUnwrap(boundSink)

        // Pause cleanly near upper-middle via jump so `followLatest == false` stays paused.
        let startAnchorLower = try XCTUnwrap(bookmark.viewport.frames["message:vo-fence-5"]?.lowerBound)
        jumpHandler("message:vo-fence-5", false)
        let paused = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return !bookmark.position.followsLatest
                && !bookmark.viewport.isRestoring
                && abs((bookmark.viewport.metrics?.normalizedOffset ?? 0) - startAnchorLower) <= 4
                && abs((bookmark.viewport.frameContentHeight ?? -1) - (bookmark.viewport.metrics?.contentHeight ?? -2)) < 1
        }
        XCTAssertTrue(paused)
        try await pump(window, cycles: 6)

        // Part 1: Stage a held shifted fallback batch (+250 pt shift on `sink`), then VoiceOver-focus
        // an OFFSCREEN settled row BELOW the viewport (downward reveal so `scrolledUp == false`).
        var heldReleases: [@MainActor () -> Void] = []
        CompanionSettledEnvironmentProbe.deferFrameSignalWake = { release in
            heldReleases.append(release)
            return true
        }
        var shiftedLocal: [String: ClosedRange<Double>] = [:]
        for (id, range) in bookmark.viewport.frames where id != "message:vo-fence-44" {
            shiftedLocal[id] = (range.lowerBound - 24 + 250)...(range.upperBound - 24 + 250)
        }
        sink.updateSettled(localFrames: shiftedLocal)
        let held1 = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(2)) { !heldReleases.isEmpty }
        XCTAssertTrue(held1)

        // Construct an offscreen accessibility element well below the current viewport (in settled host).
        let insets = scroll.adjustedContentInset
        let visibleHeight = scroll.bounds.height - insets.top - insets.bottom
        let startOffset = Double(scroll.contentOffset.y + insets.top)
        let offscreenTargetY = min(childView.bounds.height - 80, CGFloat(startOffset) + visibleHeight + 600)
        let offscreenRectInChild = CGRect(x: 16, y: offscreenTargetY, width: 200, height: 44)
        let offscreenElement = UIAccessibilityElement(accessibilityContainer: childView)
        offscreenElement.accessibilityFrame = window.convert(childView.convert(offscreenRectInChild, to: window), to: nil)

        let didScrollForVO = settledVC.handleAccessibilityFocus(element: offscreenElement, in: scroll)
        XCTAssertTrue(didScrollForVO, "Offscreen settled row must trigger VoiceOver reveal scroll")

        // Wait for VoiceOver's animated setContentOffset (~300 ms) to reach its destination BELOW startOffset.
        let voLanded = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(3)) {
            window.layoutIfNeeded()
            let current = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
            return current > startOffset + 400
                && abs((bookmark.viewport.metrics?.normalizedOffset ?? 0) - current) <= 2
        }
        XCTAssertTrue(voLanded, "Precondition: VoiceOver reveal must move downward to the offscreen row")
        try await Task.sleep(for: .milliseconds(250))
        let offsetAtVOLand = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)

        CompanionSettledEnvironmentProbe.deferFrameSignalWake = nil
        for release in heldReleases { release() }
        heldReleases.removeAll()
        try await pump(window, cycles: 12)

        let offsetAfterVO = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
        XCTAssertEqual(offsetAfterVO, offsetAtVOLand, accuracy: 8,
                       "Held shifted batch must not pull focus back after VoiceOver revealed an offscreen row")

        // Part 2: Focus an ALREADY-VISIBLE settled row -> must NOT advance generation, so subsequent
        // growth above still compensates and keeps the visible anchor row in place.
        let visibleMidY = scroll.contentOffset.y + scroll.adjustedContentInset.top + visibleHeight * 0.5
        let visibleRectInScroll = CGRect(x: 20, y: visibleMidY - 22, width: 200, height: 44)
        let visibleElement = UIAccessibilityElement(accessibilityContainer: childView)
        visibleElement.accessibilityFrame = window.convert(scroll.convert(visibleRectInScroll, to: window), to: nil)
        let didScrollVisible = settledVC.handleAccessibilityFocus(element: visibleElement, in: scroll)
        XCTAssertFalse(didScrollVisible, "Already-visible settled row must not trigger a scroll")
        try await pump(window, cycles: 4)

        // First trigger a real layout to sync genuine settled frames, then measure anchor compensation.
        let grow1 = (0..<12).map { "VoiceOver growth part 2 paragraph \($0) above visible anchor." }.joined(separator: "\n\n")
        store.apply(.upsert(target, .message(.init(id: "vo-fence-0", role: .user, text: grow1)), sequence: 61_001))
        try await pump(window, cycles: 10)
        let anchorID = try XCTUnwrap(bookmark.position.entryID)
        let anchorBefore = try XCTUnwrap(bookmark.viewport.frames[anchorID])
        let offsetBeforeGrowth2 = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
        let visualBeforeGrowth2 = anchorBefore.lowerBound - offsetBeforeGrowth2

        let grow2 = grow1 + "\n\n" + (0..<12).map { "VoiceOver growth part 2b paragraph \($0) above visible anchor." }.joined(separator: "\n\n")
        store.apply(.upsert(target, .message(.init(id: "vo-fence-0", role: .user, text: grow2)), sequence: 61_002))
        let compensated = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard let after = bookmark.viewport.frames[anchorID] else { return false }
            let offsetNow = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
            return after.lowerBound > anchorBefore.lowerBound + 150
                && abs((after.lowerBound - offsetNow) - visualBeforeGrowth2) <= 4
        }
        XCTAssertTrue(compensated,
                      "Focusing an already-visible settled row must keep layout compensation intact when content above grows")

        // Part 3: General non-pan `scrolledUp` (not dragging, not VoiceOver controller) with a held shifted batch.
        let fence0Upper = try XCTUnwrap(bookmark.viewport.frames["message:vo-fence-0"]?.upperBound)
        let nonPanStart = min(bookmark.viewport.metrics?.maximumOffset ?? 2200, fence0Upper + 900)
        let nonPanTarget = fence0Upper + 350
        scroll.setContentOffset(CGPoint(x: 0, y: nonPanStart - scroll.adjustedContentInset.top), animated: false)
        let atPart3Start = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return abs((bookmark.viewport.metrics?.normalizedOffset ?? 0) - nonPanStart) <= 4
        }
        XCTAssertTrue(atPart3Start)
        try await pump(window, cycles: 4)

        CompanionSettledEnvironmentProbe.deferFrameSignalWake = { release in
            heldReleases.append(release)
            return true
        }
        var shiftedLocal3: [String: ClosedRange<Double>] = [:]
        for (id, range) in bookmark.viewport.frames where id != "message:vo-fence-44" {
            shiftedLocal3[id] = (range.lowerBound - 24 + 250)...(range.upperBound - 24 + 250)
        }
        sink.updateSettled(localFrames: shiftedLocal3)
        let held3 = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(2)) { !heldReleases.isEmpty }
        XCTAssertTrue(held3)

        // Move upward without `isInteracting` (non-pan upward scroll).
        scroll.setContentOffset(CGPoint(x: 0, y: nonPanTarget - scroll.adjustedContentInset.top), animated: false)
        let observedNonPanUp = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return abs((bookmark.viewport.metrics?.normalizedOffset ?? 0) - nonPanTarget) <= 2
        }
        XCTAssertTrue(observedNonPanUp)

        CompanionSettledEnvironmentProbe.deferFrameSignalWake = nil
        for release in heldReleases { release() }
        heldReleases.removeAll()
        try await pump(window, cycles: 10)

        let offsetAfterNonPan = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
        XCTAssertEqual(offsetAfterNonPan, nonPanTarget, accuracy: 4,
                       "Non-pan upward scroll must fence an older held shifted batch and stay at the new offset")
        let nonPanRestored = bookmark.position.restoredOffset(
            frames: bookmark.viewport.frames,
            rows: store.timelineRows(for: target)
        )
        XCTAssertEqual(nonPanRestored, nonPanTarget, accuracy: 4,
                       "After non-pan upward scroll + stale batch commit, bookmark must be rebased to the coherent frames")
    }

    /// Regression for go-lag-log P2 / go-rev-1214 P3:
    /// While paused and chunks stream on every frame (~16 ms), VoiceOver focusing an offscreen settled
    /// row BELOW (and then ABOVE) must reveal the row and keep it visible with matching bookmark —
    /// an animated `setContentOffset` lets an intermediate animation sample overwrite the bookmark and
    /// causes a concurrent streaming chunk's current-generation `handleReadingFramesUpdated` to pull
    /// the scroll view back away from the focused row.
    func testVoiceOverOffscreenRevealBelowAndAboveStayVisibleWhileStreamingEveryFrame() async throws {
        let store = CompanionStore(service: SettledHostMockService())
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        var items: [CompanionTimelineItem] = (0..<44).map { index in
            .message(.init(
                id: "vo-stream-\(index)",
                role: index.isMultiple(of: 2) ? .user : .assistant,
                text: "VoiceOver streaming reveal row \(index) with enough multiline copy to space rows clearly."
            ))
        }
        items.append(.message(.init(
            id: "vo-stream-live",
            role: .user,
            text: "Streaming tail start."
        )))
        store.apply(.timeline(target, items: items, sequence: 64_000, reset: true, sessionID: "vo-stream"))

        var stopJump: (@MainActor (String?, Bool) -> Void)?
        let oldStop = CompanionReadingRestoreProbe.stopJumpController
        CompanionReadingRestoreProbe.stopJumpController = { t, handler in if t == target { stopJump = handler } }
        defer { CompanionReadingRestoreProbe.stopJumpController = oldStop }

        let (window, previous) = try makeKeyWindow(size: CGSize(width: 430, height: 932))
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

        let bookmark = store.readingBookmark(for: target)
        let ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized
                && bookmark.viewport.metrics?.isAtTrueBottom == true
                && stopJump != nil
                && bookmark.viewport.frames["message:vo-stream-35"] != nil
        }
        XCTAssertTrue(ready)
        let scroll = try XCTUnwrap(findScrollView(in: window))
        let settledVC = try XCTUnwrap(findSettledHostController(in: host))
        let childView = try XCTUnwrap(settledVC.hostingController?.view)
        let jumpHandler = try XCTUnwrap(stopJump)

        // Pause near the top (`vo-stream-3`) so rows 28..38 are well BELOW the viewport.
        let topAnchorLower = try XCTUnwrap(bookmark.viewport.frames["message:vo-stream-3"]?.lowerBound)
        jumpHandler("message:vo-stream-3", false)
        let pausedTop = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return !bookmark.position.followsLatest
                && !bookmark.viewport.isRestoring
                && abs((bookmark.viewport.metrics?.normalizedOffset ?? 0) - topAnchorLower) <= 4
        }
        XCTAssertTrue(pausedTop)
        try await pump(window, cycles: 6)

        var seq = 64_010
        var strayFrameScrollTargets: [Double] = []
        let oldDeliver = CompanionReadingRestoreProbe.deliver
        CompanionReadingRestoreProbe.deliver = { _, attempt, offset, _ in
            if attempt == 0 { strayFrameScrollTargets.append(offset) }
            return true
        }
        defer { CompanionReadingRestoreProbe.deliver = oldDeliver }

        @MainActor final class DisplayLinkStreamer: NSObject {
            var remaining: Int
            let onTick: @MainActor () -> Void
            var link: CADisplayLink?
            var continuation: CheckedContinuation<Void, Never>?
            init(frames: Int, onTick: @escaping @MainActor () -> Void) {
                self.remaining = frames
                self.onTick = onTick
            }
            @objc func step(_ sender: CADisplayLink) {
                guard remaining > 0 else {
                    finish()
                    return
                }
                remaining -= 1
                onTick()
                if remaining == 0 {
                    finish()
                }
            }
            func runToCompletion() async {
                guard remaining > 0 else { return }
                await withCheckedContinuation { continuation in
                    self.continuation = continuation
                    let dl = CADisplayLink(target: self, selector: #selector(step(_:)))
                    dl.add(to: .main, forMode: .common)
                    self.link = dl
                }
            }
            func finish() {
                link?.invalidate()
                link = nil
                let cont = continuation
                continuation = nil
                cont?.resume()
            }
        }

        var tailText = "Streaming tail start."
        func streamOnDisplayLink(frames: Int, afterFrames triggerAfter: Int, action: @escaping @MainActor () -> Void) async {
            tailText = "Streaming tail start."
            var ticked = 0
            let streamer = DisplayLinkStreamer(frames: frames) {
                ticked += 1
                if ticked == triggerAfter {
                    action()
                }
                seq += 1
                tailText += "\n\nStreamed chunk \(seq) adding lines on every display frame."
                store.apply(.upsert(target, .message(.init(
                    id: "vo-stream-live",
                    role: .user,
                    text: tailText
                )), sequence: seq))
            }
            defer { streamer.finish() }
            await streamer.runToCompletion()
            XCTAssertEqual(ticked, frames, "Streamer must deliver every requested display frame")
        }

        // Part 1: VoiceOver focuses an offscreen settled row BELOW the viewport while chunks are
        // actively streaming on every display frame.
        let belowID = "message:vo-stream-30"
        let belowFrame = try XCTUnwrap(bookmark.viewport.frames[belowID])
        let belowLocalRect = CGRect(x: 16, y: belowFrame.lowerBound - 24, width: 220, height: max(30, belowFrame.upperBound - belowFrame.lowerBound))
        let belowElement = UIAccessibilityElement(accessibilityContainer: childView)
        belowElement.accessibilityFrame = window.convert(childView.convert(belowLocalRect, to: window), to: nil)

        strayFrameScrollTargets.removeAll()
        var scrolledBelow = false
        await streamOnDisplayLink(frames: 24, afterFrames: 3) {
            scrolledBelow = settledVC.handleAccessibilityFocus(element: belowElement, in: scroll)
        }
        XCTAssertTrue(scrolledBelow, "Offscreen row below viewport must trigger VoiceOver reveal")
        try await pump(window, cycles: 6)

        let insetsAfterBelow = scroll.adjustedContentInset
        let visibleTopBelow = Double(scroll.contentOffset.y + insetsAfterBelow.top)
        let visibleBottomBelow = visibleTopBelow + Double(scroll.bounds.height - insetsAfterBelow.top - insetsAfterBelow.bottom)
        let belowFrameAfter = try XCTUnwrap(bookmark.viewport.frames[belowID])
        XCTAssertTrue(strayFrameScrollTargets.isEmpty,
                      "Unanimated VoiceOver reveal during streaming must not trigger stray handleReadingFramesUpdated scrollTo (got \(strayFrameScrollTargets))")
        XCTAssertLessThanOrEqual(visibleTopBelow, belowFrameAfter.lowerBound + 2,
                                 "Offscreen row BELOW must become and remain visible while streaming every frame (visibleTop=\(visibleTopBelow), row=\(belowFrameAfter), stray=\(strayFrameScrollTargets))")
        XCTAssertGreaterThanOrEqual(visibleBottomBelow, belowFrameAfter.upperBound - 2,
                                    "Offscreen row BELOW must not be pulled away below viewport while streaming every frame (visibleBottom=\(visibleBottomBelow), row=\(belowFrameAfter), stray=\(strayFrameScrollTargets))")
        XCTAssertEqual(bookmark.position.offset, visibleTopBelow, accuracy: 4,
                       "Bookmark offset must match the revealed viewport after downward VoiceOver reveal during streaming")
        let restoredBelow = bookmark.position.restoredOffset(frames: bookmark.viewport.frames, rows: store.timelineRows(for: target))
        XCTAssertEqual(restoredBelow, visibleTopBelow, accuracy: 4,
                       "Bookmark entry/distance must match the revealed viewport after downward VoiceOver reveal during streaming")

        // Part 2: VoiceOver focuses an offscreen settled row ABOVE the viewport while chunks stream on every frame.
        let aboveID = "message:vo-stream-2"
        let aboveFrame = try XCTUnwrap(bookmark.viewport.frames[aboveID])
        let aboveLocalRect = CGRect(x: 16, y: aboveFrame.lowerBound - 24, width: 220, height: max(30, aboveFrame.upperBound - aboveFrame.lowerBound))
        let aboveElement = UIAccessibilityElement(accessibilityContainer: childView)
        aboveElement.accessibilityFrame = window.convert(childView.convert(aboveLocalRect, to: window), to: nil)

        strayFrameScrollTargets.removeAll()
        var scrolledAbove = false
        await streamOnDisplayLink(frames: 24, afterFrames: 3) {
            scrolledAbove = settledVC.handleAccessibilityFocus(element: aboveElement, in: scroll)
        }
        XCTAssertTrue(scrolledAbove, "Offscreen row above viewport must trigger VoiceOver reveal")
        try await pump(window, cycles: 6)

        let insetsAfterAbove = scroll.adjustedContentInset
        let visibleTopAbove = Double(scroll.contentOffset.y + insetsAfterAbove.top)
        let visibleBottomAbove = visibleTopAbove + Double(scroll.bounds.height - insetsAfterAbove.top - insetsAfterAbove.bottom)
        let aboveFrameAfter = try XCTUnwrap(bookmark.viewport.frames[aboveID])
        XCTAssertTrue(strayFrameScrollTargets.isEmpty,
                      "Unanimated VoiceOver reveal above during streaming must not trigger stray handleReadingFramesUpdated scrollTo (got \(strayFrameScrollTargets))")
        XCTAssertLessThanOrEqual(visibleTopAbove, aboveFrameAfter.lowerBound + 2,
                                 "Offscreen row ABOVE must become and remain visible while streaming every frame (visibleTop=\(visibleTopAbove), row=\(aboveFrameAfter), stray=\(strayFrameScrollTargets))")
        XCTAssertGreaterThanOrEqual(visibleBottomAbove, aboveFrameAfter.upperBound - 2,
                                    "Offscreen row ABOVE must remain inside viewport while streaming every frame (visibleBottom=\(visibleBottomAbove), row=\(aboveFrameAfter), stray=\(strayFrameScrollTargets))")
        XCTAssertEqual(bookmark.position.offset, visibleTopAbove, accuracy: 4,
                       "Bookmark offset must match the revealed viewport after upward VoiceOver reveal during streaming")
        let restoredAbove = bookmark.position.restoredOffset(frames: bookmark.viewport.frames, rows: store.timelineRows(for: target))
        XCTAssertEqual(restoredAbove, visibleTopAbove, accuracy: 4,
                       "Bookmark entry/distance must match the revealed viewport after upward VoiceOver reveal during streaming")
    }

    /// Regression for go-lag-log P2:
    /// Straight from a freshly mounted, following chat at the latest message (with NO preparatory jump,
    /// so `readingScrollPosition` starts at `.bottom`), VoiceOver focusing an offscreen settled row ABOVE
    /// while chunks stream on every display frame must pair SwiftUI's bound `readingScrollPosition` with
    /// the reveal destination so iOS 26.5 does not snap the viewport back to the bottom on the next layout.
    func testVoiceOverRevealStraightFromFollowingMountDoesNotSnapBackToBottomWhileStreamingEveryFrame() async throws {
        let service = SettledHostMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        var items: [CompanionTimelineItem] = (0..<36).map { index in
            .message(.init(
                id: "vo-fresh-\(index)",
                role: index.isMultiple(of: 2) ? .user : .assistant,
                text: "Fresh follow VoiceOver message \(index) with enough multiline text to exceed multiple screen heights.\nSecond steady line for row \(index)."
            ))
        }
        items.append(.message(.init(id: "vo-fresh-live", role: .user, text: "Fresh streaming tail start.")))
        service.customHistoryItems = items
        service.customHistorySessionID = "vo-fresh-stream"
        store.apply(.timeline(target, items: items, sequence: 65_000, reset: true, sessionID: "vo-fresh-stream"))

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

        func findSettledVC(_ vc: UIViewController?) -> CompanionSettledHostViewController? {
            guard let vc else { return nil }
            if let settled = vc as? CompanionSettledHostViewController { return settled }
            return vc.children.lazy.compactMap(findSettledVC).first
        }

        let bookmark = store.readingBookmark(for: target)
        let ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized
                && bookmark.position.followsLatest
                && bookmark.viewport.metrics?.isAtTrueBottom == true
                && findSettledVC(host)?.hostingController != nil
                && bookmark.viewport.frames["message:vo-fresh-8"] != nil
        }
        XCTAssertTrue(ready, "Freshly mounted chat must start following at the true bottom with NO preparatory jump")
        let scroll = try XCTUnwrap(findScrollView(in: window))
        let settledVC = try XCTUnwrap(findSettledVC(host))
        let childView = try XCTUnwrap(settledVC.hostingController?.view)

        let aboveID = "message:vo-fresh-8"
        let aboveFrame = try XCTUnwrap(bookmark.viewport.frames[aboveID])
        let aboveLocalRect = CGRect(x: 16, y: aboveFrame.lowerBound - 24, width: 220,
                                    height: max(30, aboveFrame.upperBound - aboveFrame.lowerBound))
        func makeAboveElement() -> UIAccessibilityElement {
            // Compute screen-space `accessibilityFrame` live at the moment VoiceOver focuses the row,
            // matching UIKit's dynamic `accessibilityFrame` as the scroll view moves during streaming.
            let el = UIAccessibilityElement(accessibilityContainer: childView)
            el.accessibilityFrame = window.convert(childView.convert(aboveLocalRect, to: window), to: nil)
            return el
        }

        var strayFrameScrollTargets: [Double] = []
        var openingSamples: [CompanionReadingOpeningProbe.Sample] = []
        let oldDeliver = CompanionReadingRestoreProbe.deliver
        let oldOpening = CompanionReadingOpeningProbe.record
        CompanionReadingRestoreProbe.deliver = { _, attempt, offset, _ in
            if attempt == 0 { strayFrameScrollTargets.append(offset) }
            return true
        }
        CompanionReadingOpeningProbe.record = { sample in
            if sample.target == target { openingSamples.append(sample) }
        }
        defer {
            CompanionReadingRestoreProbe.deliver = oldDeliver
            CompanionReadingOpeningProbe.record = oldOpening
        }

        @MainActor final class FreshDisplayLinkStreamer: NSObject {
            var remaining: Int
            let onTick: @MainActor () -> Void
            var link: CADisplayLink?
            var continuation: CheckedContinuation<Void, Never>?
            init(frames: Int, onTick: @escaping @MainActor () -> Void) {
                self.remaining = frames
                self.onTick = onTick
            }
            @objc func step(_ sender: CADisplayLink) {
                guard remaining > 0 else {
                    finish()
                    return
                }
                remaining -= 1
                onTick()
                if remaining == 0 {
                    finish()
                }
            }
            func runToCompletion() async {
                guard remaining > 0 else { return }
                await withCheckedContinuation { continuation in
                    self.continuation = continuation
                    let dl = CADisplayLink(target: self, selector: #selector(step(_:)))
                    dl.add(to: .main, forMode: .common)
                    self.link = dl
                }
            }
            func finish() {
                link?.invalidate()
                link = nil
                let cont = continuation
                continuation = nil
                cont?.resume()
            }
        }

        var seq = 65_010
        var tailText = "Fresh streaming tail start."
        var ticked = 0
        var didReveal = false
        let streamer = FreshDisplayLinkStreamer(frames: 24) {
            ticked += 1
            if ticked == 1 {
                openingSamples.removeAll()
                didReveal = settledVC.handleAccessibilityFocus(element: makeAboveElement(), in: scroll)
            }
            seq += 1
            tailText += "\n\nFresh streamed chunk \(seq) growing the tail on every frame."
            store.apply(.upsert(target, .message(.init(id: "vo-fresh-live", role: .user, text: tailText)), sequence: seq))
        }
        defer { streamer.finish() }
        await streamer.runToCompletion()
        XCTAssertEqual(ticked, 24, "Streamer must deliver every requested display frame")
        XCTAssertTrue(didReveal, "Offscreen row above must trigger VoiceOver reveal from a freshly mounted following chat")
        try await pump(window, cycles: 8)

        let insets = scroll.adjustedContentInset
        let visibleTop = Double(scroll.contentOffset.y + insets.top)
        let visibleBottom = visibleTop + Double(scroll.bounds.height - insets.top - insets.bottom)
        let aboveFrameAfter = try XCTUnwrap(bookmark.viewport.frames[aboveID])
        let latestOpeningSample = try XCTUnwrap(openingSamples.last, "Reveal must emit reading opening samples")
        XCTAssertFalse(latestOpeningSample.requestedBottom,
                       "VoiceOver reveal from a freshly mounted following chat must detach SwiftUI's bound readingScrollPosition from .bottom")
        XCTAssertNotNil(latestOpeningSample.pointY,
                        "VoiceOver reveal must pair SwiftUI's bound readingScrollPosition with scrollTo(y:)")
        XCTAssertFalse(bookmark.position.followsLatest,
                       "VoiceOver reveal from a following chat must pause following and stay paused")
        XCTAssertTrue(strayFrameScrollTargets.isEmpty,
                      "VoiceOver reveal from a following chat must not trigger stray handleReadingFramesUpdated scrollTo (got \(strayFrameScrollTargets))")
        XCTAssertLessThanOrEqual(visibleTop, aboveFrameAfter.lowerBound + 2,
                                 "Revealed row ABOVE must stay visible and NOT snap back to bottom on iOS 26.5 (visibleTop=\(visibleTop), row=\(aboveFrameAfter))")
        XCTAssertGreaterThanOrEqual(visibleBottom, aboveFrameAfter.upperBound - 2,
                                    "Revealed row ABOVE must remain inside the viewport while streaming every frame (visibleBottom=\(visibleBottom), row=\(aboveFrameAfter))")
        XCTAssertEqual(bookmark.position.offset, visibleTop, accuracy: 4,
                       "Bookmark offset must match the revealed viewport after reveal from following mount")
        let restored = bookmark.position.restoredOffset(frames: bookmark.viewport.frames, rows: store.timelineRows(for: target))
        XCTAssertEqual(restored, visibleTop, accuracy: 4,
                       "Bookmark entry/distance must match the revealed viewport after reveal from following mount")
    }

    /// Regression for go-rev-1214 P3:
    /// A settled row taller than the visible viewport must align its TOP when VoiceOver focuses it
    /// (whether approached from above or below), and focusing it again while already top-aligned
    /// must not scroll away to its bottom.
    func testVoiceOverRevealTallRowAlignsTopAndRefocusWhileTopAlignedDoesNotMove() async throws {
        let service = SettledHostMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        var items: [CompanionTimelineItem] = (0..<12).map { index in
            .message(.init(id: "vo-tall-top-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant,
                           text: "Preceding message \(index) with steady height above the tall settled row.\nLine 2 for row \(index)."))
        }
        let tallParagraphs = (0..<24).map { "Tall settled row paragraph \($0) designed to exceed a single phone viewport height cleanly." }.joined(separator: "\n\n")
        items.append(.message(.init(id: "vo-tall-row", role: .user, text: tallParagraphs)))
        for index in 0..<12 {
            items.append(.message(.init(id: "vo-tall-bot-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant,
                                        text: "Following message \(index) with steady height below the tall settled row.\nLine 2 for row \(index).")))
        }
        service.customHistoryItems = items
        service.customHistorySessionID = "vo-tall"
        store.apply(.timeline(target, items: items, sequence: 66_000, reset: true, sessionID: "vo-tall"))

        var stopJump: (@MainActor (String?, Bool) -> Void)?
        let oldStop = CompanionReadingRestoreProbe.stopJumpController
        CompanionReadingRestoreProbe.stopJumpController = { t, handler in if t == target { stopJump = handler } }
        defer { CompanionReadingRestoreProbe.stopJumpController = oldStop }

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

        func findSettledVC(_ vc: UIViewController?) -> CompanionSettledHostViewController? {
            guard let vc else { return nil }
            if let settled = vc as? CompanionSettledHostViewController { return settled }
            return vc.children.lazy.compactMap(findSettledVC).first
        }

        let bookmark = store.readingBookmark(for: target)
        let ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized
                && stopJump != nil
                && findSettledVC(host)?.hostingController != nil
                && bookmark.viewport.frames["message:vo-tall-row"] != nil
        }
        XCTAssertTrue(ready)
        let scroll = try XCTUnwrap(findScrollView(in: window))
        let settledVC = try XCTUnwrap(findSettledVC(host))
        let childView = try XCTUnwrap(settledVC.hostingController?.view)
        let jumpHandler = try XCTUnwrap(stopJump)

        let tallID = "message:vo-tall-row"
        let tallFrame = try XCTUnwrap(bookmark.viewport.frames[tallID])
        let insets = scroll.adjustedContentInset
        let visibleHeight = Double(scroll.bounds.height - insets.top - insets.bottom)
        let tallHeight = tallFrame.upperBound - tallFrame.lowerBound
        XCTAssertGreaterThan(tallHeight, visibleHeight + 100,
                             "Precondition: tall settled row must be taller than the unobscured visible viewport")

        func makeTallElement() -> UIAccessibilityElement {
            let localRect = CGRect(x: 16, y: tallFrame.lowerBound - 24, width: 220, height: tallHeight)
            let el = UIAccessibilityElement(accessibilityContainer: childView)
            el.accessibilityFrame = window.convert(childView.convert(localRect, to: window), to: nil)
            return el
        }

        // 1. Start ABOVE the tall row (at message 0), then focus the tall row: must align its TOP, not its bottom.
        jumpHandler("message:vo-tall-top-0", false)
        let atTop = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return !bookmark.position.followsLatest && (bookmark.viewport.metrics?.normalizedOffset ?? 9999) < 80
        }
        XCTAssertTrue(atTop)
        try await pump(window, cycles: 4)

        let didScrollFromAbove = settledVC.handleAccessibilityFocus(element: makeTallElement(), in: scroll)
        XCTAssertTrue(didScrollFromAbove, "Focusing a tall row below the viewport must scroll to reveal it")
        try await pump(window, cycles: 4)
        let visibleTopAfterAbove = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
        XCTAssertEqual(visibleTopAfterAbove, tallFrame.lowerBound, accuracy: 2,
                       "A row taller than the visible viewport must align its TOP when revealed from above (got \(visibleTopAfterAbove), expected \(tallFrame.lowerBound))")

        // 2. Focus the SAME tall row again while already top-aligned: must NOT move (especially not to its bottom).
        let offsetBeforeRefocus = scroll.contentOffset.y
        let didScrollOnRefocus = settledVC.handleAccessibilityFocus(element: makeTallElement(), in: scroll)
        XCTAssertFalse(didScrollOnRefocus, "Re-focusing an already top-aligned tall row must not scroll it")
        try await pump(window, cycles: 4)
        XCTAssertEqual(scroll.contentOffset.y, offsetBeforeRefocus, accuracy: 0.5,
                       "Re-focusing an already top-aligned tall row must keep its exact scroll offset")

        // 3. Scroll BELOW the tall row, then focus it again: must align its TOP.
        jumpHandler("message:vo-tall-bot-8", false)
        let belowTall = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return (bookmark.viewport.metrics?.normalizedOffset ?? 0) > tallFrame.upperBound - 100
        }
        XCTAssertTrue(belowTall)
        try await pump(window, cycles: 4)

        let didScrollFromBelow = settledVC.handleAccessibilityFocus(element: makeTallElement(), in: scroll)
        XCTAssertTrue(didScrollFromBelow, "Focusing a tall row from below must scroll up to reveal its top")
        try await pump(window, cycles: 4)
        let visibleTopAfterBelow = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
        XCTAssertEqual(visibleTopAfterBelow, tallFrame.lowerBound, accuracy: 2,
                       "A row taller than the visible viewport must align its TOP when revealed from below")
    }

    /// Regression for go-rev-1214 (PR comment 7780587306):
    /// In a freshly opened, following chat with no prior scrolling:
    /// 1. Focusing an ALREADY-VISIBLE settled row straight from mount while streaming every frame must
    ///    keep the offset in place (never jump to top/0) and capture a bookmark matching what is on screen.
    /// 2. With a pending height change ABOVE that row, focusing the already-visible row must still allow
    ///    layout compensation to keep the focused row visually steady on screen.
    /// 3. Focusing an already-visible settled row during the initial `Task.yield()` inside `.task` (before
    ///    `hasInitializedMount` becomes true) must still capture the live position on resume so subsequent
    ///    streaming chunks never jump to 0.
    func testVoiceOverFocusAlreadyVisibleSettledRowFromFollowingMountKeepsPositionAndCompensates() async throws {
        @MainActor final class VisibleFocusDisplayLinkStreamer: NSObject {
            var remaining: Int
            let onTick: @MainActor () -> Void
            var link: CADisplayLink?
            var continuation: CheckedContinuation<Void, Never>?
            init(frames: Int, onTick: @escaping @MainActor () -> Void) {
                self.remaining = frames
                self.onTick = onTick
            }
            @objc func step(_ sender: CADisplayLink) {
                guard remaining > 0 else {
                    finish()
                    return
                }
                remaining -= 1
                onTick()
                if remaining == 0 { finish() }
            }
            func runToCompletion() async {
                guard remaining > 0 else { return }
                await withCheckedContinuation { continuation in
                    self.continuation = continuation
                    let dl = CADisplayLink(target: self, selector: #selector(step(_:)))
                    dl.add(to: .main, forMode: .common)
                    self.link = dl
                }
            }
            func finish() {
                link?.invalidate()
                link = nil
                let cont = continuation
                continuation = nil
                cont?.resume()
            }
        }

        func findSettledVC(_ vc: UIViewController?) -> CompanionSettledHostViewController? {
            guard let vc else { return nil }
            if let settled = vc as? CompanionSettledHostViewController { return settled }
            return vc.children.lazy.compactMap(findSettledVC).first
        }

        func makeItems(prefix: String) -> [CompanionTimelineItem] {
            var items: [CompanionTimelineItem] = (0..<34).map { index in
                .message(.init(
                    id: "\(prefix)-\(index)",
                    role: index.isMultiple(of: 2) ? .user : .assistant,
                    text: "Already-visible focus test message \(index) with enough multiline text for multiple screens.\nSecond steady line for row \(index)."
                ))
            }
            items.append(.message(.init(id: "\(prefix)-live", role: .user, text: "Streaming tail start.")))
            return items
        }

        func makeVisibleElement(
            frame: ClosedRange<Double>,
            in childView: UIView,
            window: UIWindow
        ) -> UIAccessibilityElement {
            let localRect = CGRect(x: 16, y: frame.lowerBound - 24, width: 220,
                                   height: max(30, frame.upperBound - frame.lowerBound))
            let el = UIAccessibilityElement(accessibilityContainer: childView)
            el.accessibilityFrame = window.convert(childView.convert(localRect, to: window), to: nil)
            return el
        }

        // Case 1: Freshly opened, following chat, no prior scrolling -> focus already-visible row
        // (`vo-vis-32`), stream 24 frames on CADisplayLink -> offset must NOT jump to 0 and bookmark
        // must match what is on screen.
        do {
            let service = SettledHostMockService()
            let store = CompanionStore(service: service)
            let target = CompanionPreviewService.target
            let hosts = CompanionPreviewService.hosts(now: .now)
            store.apply(.hosts(hosts))
            await store.load(target)
            let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })
            let items = makeItems(prefix: "vo-vis")
            service.customHistoryItems = items
            service.customHistorySessionID = "vo-vis-1"
            store.apply(.timeline(target, items: items, sequence: 70_000, reset: true, sessionID: "vo-vis-1"))

            let (window, previous) = try makeKeyWindow()
            let host = UIHostingController(rootView: NavigationStack {
                CompanionConversationView(store: store, agent: agent)
            }.environment(\.scenePhase, .active))
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

            let bookmark = store.readingBookmark(for: target)
            let visibleID = "message:vo-vis-32"
            let ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
                window.layoutIfNeeded()
                return bookmark.viewport.hasInitialized
                    && bookmark.position.followsLatest
                    && bookmark.viewport.metrics?.isAtTrueBottom == true
                    && findSettledVC(host)?.hostingController != nil
                    && bookmark.viewport.frames[visibleID] != nil
            }
            XCTAssertTrue(ready, "Case 1: freshly mounted chat must start following at bottom")
            let scroll = try XCTUnwrap(findScrollView(in: window))
            let settledVC = try XCTUnwrap(findSettledVC(host))
            let childView = try XCTUnwrap(settledVC.hostingController?.view)

            let offsetBefore = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
            XCTAssertGreaterThan(offsetBefore, 500, "Precondition: chat must be scrolled down well past top")
            let visibleFrame = try XCTUnwrap(bookmark.viewport.frames[visibleID])
            let visTopBefore = offsetBefore
            let visBottomBefore = visTopBefore + Double(scroll.bounds.height - scroll.adjustedContentInset.top - scroll.adjustedContentInset.bottom)
            XCTAssertTrue(visibleFrame.lowerBound >= visTopBefore && visibleFrame.upperBound <= visBottomBefore,
                          "Precondition: \(visibleID) (\(visibleFrame)) must already be fully inside visible viewport (\(visTopBefore)...\(visBottomBefore))")

            var strayScrollTargets: [Double] = []
            let oldDeliver = CompanionReadingRestoreProbe.deliver
            CompanionReadingRestoreProbe.deliver = { _, attempt, offset, _ in
                if attempt == 0 { strayScrollTargets.append(offset) }
                return true
            }
            defer { CompanionReadingRestoreProbe.deliver = oldDeliver }

            var seq = 70_010
            var tailText = "Streaming tail start."
            var ticked = 0
            var didScroll = true
            let streamer = VisibleFocusDisplayLinkStreamer(frames: 24) {
                ticked += 1
                if ticked == 1 {
                    let el = makeVisibleElement(frame: visibleFrame, in: childView, window: window)
                    didScroll = settledVC.handleAccessibilityFocus(element: el, in: scroll)
                }
                seq += 1
                tailText += "\n\nCase 1 streamed chunk \(seq) growing tail every frame."
                store.apply(.upsert(target, .message(.init(id: "vo-vis-live", role: .user, text: tailText)), sequence: seq))
            }
            defer { streamer.finish() }
            await streamer.runToCompletion()
            XCTAssertEqual(ticked, 24)
            XCTAssertFalse(didScroll, "Case 1: focusing an already-visible row must not trigger a reveal scroll")
            try await pump(window, cycles: 8)

            let offsetAfter = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
            XCTAssertFalse(bookmark.position.followsLatest,
                           "Case 1: focusing an already-visible settled row must pause following and stay paused")
            XCTAssertTrue(strayScrollTargets.isEmpty,
                          "Case 1: focusing an already-visible settled row from fresh following mount must not trigger stray scrollTo (got \(strayScrollTargets))")
            XCTAssertEqual(offsetAfter, offsetBefore, accuracy: 2,
                           "Case 1: offset must stay in place and NOT jump to 0 or snap back to bottom (before=\(offsetBefore), after=\(offsetAfter), bookmark=\(bookmark.position))")
            XCTAssertEqual(bookmark.position.offset, offsetAfter, accuracy: 4,
                           "Case 1: bookmark offset must match what is on screen (bookmark=\(bookmark.position), offset=\(offsetAfter))")
            let restored = bookmark.position.restoredOffset(frames: bookmark.viewport.frames, rows: store.timelineRows(for: target))
            XCTAssertEqual(restored, offsetAfter, accuracy: 4,
                           "Case 1: bookmark restoredOffset must match what is on screen (restored=\(restored), offset=\(offsetAfter), bookmark=\(bookmark.position))")
        }

        // Case 2: Same fresh-mount following chat, WITH a pending height change ABOVE the already-visible
        // row when VoiceOver focuses it -> layout compensation must still keep the focused row visually steady.
        do {
            let service = SettledHostMockService()
            let store = CompanionStore(service: service)
            let target = CompanionPreviewService.target
            let hosts = CompanionPreviewService.hosts(now: .now)
            store.apply(.hosts(hosts))
            await store.load(target)
            let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })
            var items = makeItems(prefix: "vo-comp")
            service.customHistoryItems = items
            service.customHistorySessionID = "vo-comp-2"
            store.apply(.timeline(target, items: items, sequence: 71_000, reset: true, sessionID: "vo-comp-2"))

            let (window, previous) = try makeKeyWindow()
            let host = UIHostingController(rootView: NavigationStack {
                CompanionConversationView(store: store, agent: agent)
            }.environment(\.scenePhase, .active))
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

            let bookmark = store.readingBookmark(for: target)
            let visibleID = "message:vo-comp-32"
            let ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
                window.layoutIfNeeded()
                return bookmark.viewport.hasInitialized
                    && bookmark.position.followsLatest
                    && bookmark.viewport.metrics?.isAtTrueBottom == true
                    && findSettledVC(host)?.hostingController != nil
                    && bookmark.viewport.frames[visibleID] != nil
            }
            XCTAssertTrue(ready)
            let scroll = try XCTUnwrap(findScrollView(in: window))
            let settledVC = try XCTUnwrap(findSettledVC(host))
            let childView = try XCTUnwrap(settledVC.hostingController?.view)

            let offsetBefore = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
            let frameBefore = try XCTUnwrap(bookmark.viewport.frames[visibleID])
            let visualYBefore = frameBefore.lowerBound - offsetBefore

            var compScrollTargets: [Double] = []
            let oldDeliver2 = CompanionReadingRestoreProbe.deliver
            CompanionReadingRestoreProbe.deliver = { _, attempt, offset, _ in
                compScrollTargets.append(offset)
                return true
            }
            defer { CompanionReadingRestoreProbe.deliver = oldDeliver2 }

            // Focus the already-visible row straight from following mount, then grow a settled row
            // ABOVE it by >200 pt while paused: compensation must shift scroll offset by the growth
            // so `visibleID` stays at the exact same visual Y on screen.
            let el = makeVisibleElement(frame: frameBefore, in: childView, window: window)
            XCTAssertFalse(settledVC.handleAccessibilityFocus(element: el, in: scroll))

            let grownAbove1 = (0..<8).map { "Compensation batch 1 paragraph \($0) growing settled content above the VoiceOver-focused row." }.joined(separator: "\n\n")
            items[4] = .message(.init(id: "vo-comp-4", role: .assistant, text: grownAbove1))
            service.customHistoryItems = items
            store.apply(.upsert(target, items[4], sequence: 71_001))
            window.layoutIfNeeded()
            let grownAbove2 = (0..<8).map { "Compensation batch 2 paragraph \($0) adding a second growth batch above the focused row." }.joined(separator: "\n\n")
            items[6] = .message(.init(id: "vo-comp-6", role: .assistant, text: grownAbove2))
            service.customHistoryItems = items
            store.apply(.upsert(target, items[6], sequence: 71_002))

            let compensated = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
                window.layoutIfNeeded()
                guard let afterFrame = bookmark.viewport.frames[visibleID] else { return false }
                let afterOffset = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
                return afterFrame.lowerBound > frameBefore.lowerBound + 500
                    && abs((afterFrame.lowerBound - afterOffset) - visualYBefore) <= 4
            }
            try await pump(window, cycles: 6)
            let frameAfter = try XCTUnwrap(bookmark.viewport.frames[visibleID])
            let offsetAfter = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
            XCTAssertTrue(compensated,
                          "Case 2: two-batch height growth above a VoiceOver-focused already-visible row must add up and compensate (visualBefore=\(visualYBefore), visualAfter=\(frameAfter.lowerBound - offsetAfter), offsetBefore=\(offsetBefore), offsetAfter=\(offsetAfter), max=\(bookmark.viewport.metrics?.maximumOffset ?? -1), contentH=\(bookmark.viewport.metrics?.contentHeight ?? -1), frameH=\(bookmark.viewport.frameContentHeight ?? -1), scrollCS=\(scroll.contentSize.height), targets=\(compScrollTargets), bookmark=\(bookmark.position))")
            XCTAssertFalse(bookmark.position.followsLatest,
                           "Case 2: compensation must keep following paused")
            XCTAssertEqual(frameAfter.lowerBound - offsetAfter, visualYBefore, accuracy: 4,
                           "Case 2: focused row must keep its exact visual Y after two-batch growth above")
        }

        // Case 3: VoiceOver focus on an already-visible settled row arrives DURING the initial
        // `Task.yield()` in `.task` (before `hasInitializedMount == true`, while bookmark is still
        // the default `(entryID: nil, offset: 0)`). After `.task` resumes and chunks stream every
        // frame, offset must NOT jump to 0 and bookmark must match what is on screen.
        do {
            let service = SettledHostMockService()
            let store = CompanionStore(service: service)
            let target = CompanionPreviewService.target
            let hosts = CompanionPreviewService.hosts(now: .now)
            store.apply(.hosts(hosts))
            await store.load(target)
            let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })
            let items = makeItems(prefix: "vo-yield")
            service.customHistoryItems = items
            service.customHistorySessionID = "vo-yield-3"
            store.apply(.timeline(target, items: items, sequence: 72_000, reset: true, sessionID: "vo-yield-3"))
            let targetRevision = store.conversation(for: target).historyRevision

            var enteredYield = false
            var resumeYield: CheckedContinuation<Void, Never>?
            let oldBeforeResume = CompanionReadingRestoreProbe.beforeHistoryResume
            CompanionReadingRestoreProbe.beforeHistoryResume = { rev in
                guard rev == targetRevision, !enteredYield else { return }
                enteredYield = true
                await withCheckedContinuation { cont in
                    resumeYield = cont
                }
            }
            defer {
                CompanionReadingRestoreProbe.beforeHistoryResume = oldBeforeResume
                resumeYield?.resume()
                resumeYield = nil
            }

            let (window, previous) = try makeKeyWindow()
            let host = UIHostingController(rootView: NavigationStack {
                CompanionConversationView(store: store, agent: agent)
            }.environment(\.scenePhase, .active))
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

            let bookmark = store.readingBookmark(for: target)
            let visibleID = "message:vo-yield-32"
            let pausedInYield = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
                window.layoutIfNeeded()
                return enteredYield
                    && !bookmark.viewport.hasInitialized
                    && bookmark.viewport.metrics?.isAtTrueBottom == true
                    && findSettledVC(host)?.hostingController != nil
                    && bookmark.viewport.frames[visibleID] != nil
            }
            XCTAssertTrue(pausedInYield, "Case 3: must pause inside initial .task yield with default uninitialized bookmark")
            XCTAssertNil(bookmark.position.entryID, "Precondition: bookmark must still be default (entryID == nil) during initial yield")
            XCTAssertEqual(bookmark.position.offset, 0, accuracy: 0.5, "Precondition: bookmark must still be default (offset == 0) during initial yield")

            let scroll = try XCTUnwrap(findScrollView(in: window))
            let settledVC = try XCTUnwrap(findSettledVC(host))
            let childView = try XCTUnwrap(settledVC.hostingController?.view)
            let offsetBefore = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
            XCTAssertGreaterThan(offsetBefore, 500)
            let visibleFrame = try XCTUnwrap(bookmark.viewport.frames[visibleID])

            // Focus already-visible settled row WHILE `.task` is suspended at `Task.yield()`.
            let el = makeVisibleElement(frame: visibleFrame, in: childView, window: window)
            XCTAssertFalse(settledVC.handleAccessibilityFocus(element: el, in: scroll))

            // Resume `.task`, wait for initialization, then stream 24 frames on CADisplayLink.
            resumeYield?.resume()
            resumeYield = nil
            let initialized = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
                window.layoutIfNeeded()
                return bookmark.viewport.hasInitialized
            }
            XCTAssertTrue(initialized)

            var seq = 72_010
            var tailText = "Streaming tail start."
            let streamer = VisibleFocusDisplayLinkStreamer(frames: 24) {
                seq += 1
                tailText += "\n\nCase 3 streamed chunk \(seq) growing tail every frame."
                store.apply(.upsert(target, .message(.init(id: "vo-yield-live", role: .user, text: tailText)), sequence: seq))
            }
            defer { streamer.finish() }
            await streamer.runToCompletion()
            try await pump(window, cycles: 8)

            let offsetAfter = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
            XCTAssertFalse(bookmark.position.followsLatest,
                           "Case 3: VoiceOver focus during initial yield must remain paused after .task resumes")
            XCTAssertEqual(offsetAfter, offsetBefore, accuracy: 4,
                           "Case 3: VoiceOver focus during initial yield must NOT jump to 0 on subsequent chunks (before=\(offsetBefore), after=\(offsetAfter), bookmark=\(bookmark.position))")
            XCTAssertEqual(bookmark.position.offset, offsetAfter, accuracy: 4,
                           "Case 3: bookmark offset must match what is on screen after initial yield resume (bookmark=\(bookmark.position), offset=\(offsetAfter))")
            let restored = bookmark.position.restoredOffset(frames: bookmark.viewport.frames, rows: store.timelineRows(for: target))
            XCTAssertEqual(restored, offsetAfter, accuracy: 4,
                           "Case 3: bookmark restoredOffset must match what is on screen (restored=\(restored), offset=\(offsetAfter), bookmark=\(bookmark.position))")
        }
    }
}
