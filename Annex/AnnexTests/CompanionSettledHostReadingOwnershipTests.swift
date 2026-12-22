import XCTest
import SwiftUI
import UIKit
import ClubhouseTransport
@testable import ClubhouseGo

/// Hosted native-top arrival and viewport ownership across mounts for the settled transcript (Refs #1313).
@MainActor final class CompanionSettledHostReadingOwnershipTests: CompanionSettledHostTestCase {
    /// Regression for hosted `CompanionHistoryReadingTests.testNewHistoryRestorationCannotReclaimPendingNativeTop`:
    /// when a history reload inserts the archive header (+36.33 pt) while native scroll-to-top is pending
    /// and `onScrollGeometryChange` arrives at `offset == 0` before the deferred `frameSignal` `.onChange`
    /// commits `pendingFrames`, completing native-top must not leave the pre-header bookmark active for
    /// `handleReadingFramesUpdated` to scroll down by the header height.
    func testNativeTopArrivalBeforeDeferredFrameCommitDoesNotReclaimArchiveHeaderOffset() async throws {
        let service = NativeTopArchiveHeaderMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

        let bookmark = store.readingBookmark(for: target)
        let ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized && bookmark.viewport.metrics?.isAtTrueBottom == true
        }
        XCTAssertTrue(ready, "Fixture must settle at bottom")

        let scroll = try XCTUnwrap(findScrollView(in: window))
        let preHeaderHeight = try XCTUnwrap(bookmark.viewport.frameContentHeight)
        XCTAssertTrue(scroll.delegate?.scrollViewShouldScrollToTop?(scroll) ?? false)
        XCTAssertTrue(bookmark.viewport.isScrollingToTop)
        XCTAssertEqual(bookmark.position.offset, 0, accuracy: 1)

        // Reload with archive header enabled (+36.33 pt above the first entry),
        // matching `CompanionHistoryReadingTests.testNewHistoryRestorationCannotReclaimPendingNativeTop`.
        let oldDeliver = CompanionReadingRestoreProbe.deliver
        var reclaimedOffsets: [Double] = []
        CompanionReadingRestoreProbe.deliver = { _, attempt, offset, _ in
            if attempt == 0, offset > 1 { reclaimedOffsets.append(offset) }
            return true
        }
        defer { CompanionReadingRestoreProbe.deliver = oldDeliver }

        service.hasEarlierMessages = true
        await store.load(target, force: true)
        let revision = store.conversation(for: target).historyRevision
        let restored = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            bookmark.viewport.historyRevision == revision && bookmark.viewport.hasInitialized
                && !bookmark.viewport.isRestoring && bookmark.viewport.restoration?.outcome != nil
        }
        XCTAssertTrue(restored)
        XCTAssertEqual(bookmark.viewport.restoration?.outcome, .navigation)

        let settled = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return !bookmark.viewport.isScrollingToTop && scroll.contentSize.height > preHeaderHeight + 20
        }
        XCTAssertTrue(settled, "Native-top and archive-header layout must settle")
        try await pump(window, cycles: 8)
        XCTAssertGreaterThan(scroll.contentSize.height, preHeaderHeight + 20,
                             "Archive header must expand content height during the native-top transition")
        XCTAssertTrue(reclaimedOffsets.isEmpty,
                      "Deferred frame commit after native-top arrival must not call scrollTo with a pre-header offset, got \(reclaimedOffsets)")
        XCTAssertEqual(scroll.contentOffset.y + scroll.adjustedContentInset.top, 0, accuracy: 1,
                       "Deferred frame commit after native-top arrival must not reclaim the archive-header offset")
        XCTAssertEqual(bookmark.position.offset, 0, accuracy: 1,
                       "Bookmark offset must remain at physical top (0)")
        XCTAssertFalse(bookmark.viewport.isScrollingToTop,
                       "Native-top state must settle cleanly once matching frames are committed")
    }

    /// Regression for go-lag-log P2: if `frameContentHeight` stays nil/mismatched under test control
    /// when native scroll-to-top reaches offset 0, ownership (`isScrollingToTop`) must still clear
    /// immediately so subsequent saves and auto-follow are never blocked.
    func testNativeTopArrivalClearsOwnershipEvenWhenFrameHeightNeverMatches() async throws {
        let service = NativeTopArchiveHeaderMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let oldDefer = CompanionSettledEnvironmentProbe.deferFrameSignalWake
        defer { CompanionSettledEnvironmentProbe.deferFrameSignalWake = oldDefer }

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

        let bookmark = store.readingBookmark(for: target)
        let ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized && bookmark.viewport.metrics?.isAtTrueBottom == true
        }
        XCTAssertTrue(ready)
        let scroll = try XCTUnwrap(findScrollView(in: window))

        // Pause at mid-chat first so `followLatest == false` (`frameSink.shouldNotifySignal == true`)
        // before installing the frame-hold gate and clearing `frameContentHeight`.
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: 1200 - scroll.adjustedContentInset.top), animated: false)
        let paused = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return !bookmark.position.followsLatest && (bookmark.viewport.metrics?.normalizedOffset ?? 0) > 500
        }
        XCTAssertTrue(paused)

        // Hold all frame commits under test control so layout cannot overwrite `frameContentHeight = nil`.
        CompanionSettledEnvironmentProbe.deferFrameSignalWake = { _ in true }
        bookmark.viewport.frameContentHeight = nil
        XCTAssertTrue(scroll.delegate?.scrollViewShouldScrollToTop?(scroll) ?? false)
        XCTAssertTrue(bookmark.viewport.isScrollingToTop)
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: -scroll.adjustedContentInset.top), animated: false)
        let cleared = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return !bookmark.viewport.isScrollingToTop && abs(scroll.contentOffset.y + scroll.adjustedContentInset.top) <= 1
        }
        XCTAssertTrue(cleared, "Native-top ownership must clear immediately at offset 0 even when frameContentHeight is nil/mismatched")
        XCTAssertNil(bookmark.viewport.frameContentHeight, "Precondition: nil frameContentHeight must remain held under test control through arrival")
        XCTAssertEqual(bookmark.position.offset, 0, accuracy: 1)
        XCTAssertNil(bookmark.position.entryID)

        // Subsequent user saves must work even while `frameContentHeight` remains nil.
        let midOffset: CGFloat = 420
        bookmark.viewport.isInteracting = true
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: midOffset - scroll.adjustedContentInset.top), animated: false)
        let savedMid = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return abs(bookmark.position.offset - Double(midOffset)) <= 2
        }
        bookmark.viewport.isInteracting = false
        XCTAssertTrue(savedMid, "Reading position saves must work again after native-top clears with mismatched heights")
        XCTAssertNil(bookmark.viewport.frameContentHeight, "Precondition: nil frameContentHeight must remain held during mid-scroll save")

        // Auto-follow must resume when scrolling back to bottom even while `frameContentHeight` stays nil.
        let bottomY = max(-scroll.adjustedContentInset.top,
                          scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.height)
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: bottomY), animated: false)
        let followedAgain = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.position.followsLatest && bookmark.viewport.metrics?.isAtTrueBottom == true
        }
        XCTAssertTrue(followedAgain, "Auto-follow must work again after native-top clears with mismatched heights")
    }

    /// Regression for go-lag-log P2: under a controlled frame/content height mismatch, if native
    /// scroll-to-top arrival reports offset 0.8 and a subsequent non-interacting sample reports 0
    /// before deferred shifted frames publish, the second sample (`scrolledUp == true`) must NOT
    /// capture stale pre-header frames (which would shift the viewport to +36.33 pt on publish).
    func testNativeTopArrivalSamplesZeroPointEightThenZeroUnderHeightMismatchKeepsOffsetZero() async throws {
        let service = NativeTopArchiveHeaderMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let oldDefer = CompanionSettledEnvironmentProbe.deferFrameSignalWake
        defer { CompanionSettledEnvironmentProbe.deferFrameSignalWake = oldDefer }

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

        let bookmark = store.readingBookmark(for: target)
        let ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized && bookmark.viewport.metrics?.isAtTrueBottom == true
        }
        XCTAssertTrue(ready)
        let scroll = try XCTUnwrap(findScrollView(in: window))

        // Pause at mid-chat so `followLatest == false` (`frameSink.shouldNotifySignal == true`)
        // before installing the frame-hold gate and loading the archive header.
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: 1200 - scroll.adjustedContentInset.top), animated: false)
        let paused = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard !bookmark.position.followsLatest,
                  let metrics = bookmark.viewport.metrics,
                  let frameH = bookmark.viewport.frameContentHeight else { return false }
            return abs(metrics.contentHeight - frameH) < 1 && metrics.normalizedOffset > 500
        }
        XCTAssertTrue(paused)

        // Start native-top BEFORE loading the archive header so `restoreReadingPosition` exits
        // immediately (`.navigation`). With `onScrollGeometryChange` as the primary frame consumer,
        // archive-header frames commit synchronously with the height growth (eliminating the height
        // mismatch); we also exercise `0.8 -> 0` arrival samples and verify offset stays at 0.
        XCTAssertTrue(scroll.delegate?.scrollViewShouldScrollToTop?(scroll) ?? false)
        XCTAssertTrue(bookmark.viewport.isScrollingToTop)

        service.hasEarlierMessages = true
        await store.load(target, force: true)
        let revision = store.conversation(for: target).historyRevision
        let headerSynced = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard bookmark.viewport.historyRevision == revision,
                  bookmark.viewport.hasInitialized,
                  let metrics = bookmark.viewport.metrics,
                  let frameH = bookmark.viewport.frameContentHeight else { return false }
            return abs(metrics.contentHeight - frameH) < 1
        }
        XCTAssertTrue(headerSynced, "Primary consumer must commit archive-header frames synchronously with contentHeight")

        // Deliver arrival samples 0.8 -> 0, plus verify defense-in-depth if frameContentHeight lags.
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: -scroll.adjustedContentInset.top + 0.8), animated: false)
        let arrivedFirst = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return !bookmark.viewport.isScrollingToTop
                && (bookmark.viewport.metrics?.normalizedOffset ?? 99) <= 1
        }
        XCTAssertTrue(arrivedFirst)

        // Simulate a transient height mismatch across `0.8 -> 0` before coherent frames re-sync.
        let coherentHeight = try XCTUnwrap(bookmark.viewport.frameContentHeight)
        bookmark.viewport.frameContentHeight = coherentHeight - 36
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: -scroll.adjustedContentInset.top + 0.8), animated: false)
        let atZeroPointEight = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return abs((bookmark.viewport.metrics?.normalizedOffset ?? -1) - 0.8) < 0.2
        }
        XCTAssertTrue(atZeroPointEight)
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: -scroll.adjustedContentInset.top), animated: false)
        let arrivedZero = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return abs(bookmark.viewport.metrics?.normalizedOffset ?? -1) < 0.2
        }
        XCTAssertTrue(arrivedZero)
        XCTAssertNil(bookmark.position.entryID, "Non-interacting 0.8 -> 0 samples under height mismatch must keep plain top bookmark")
        bookmark.viewport.frameContentHeight = coherentHeight
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: -scroll.adjustedContentInset.top + 0.5), animated: false)
        try await pump(window, cycles: 4)
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: -scroll.adjustedContentInset.top), animated: false)
        try await pump(window, cycles: 6)

        XCTAssertEqual(scroll.contentOffset.y + scroll.adjustedContentInset.top, 0, accuracy: 1,
                       "Non-interacting 0.8 -> 0 arrival samples must keep offset at 0")
        XCTAssertEqual(bookmark.position.offset, 0, accuracy: 1)
        XCTAssertNotNil(bookmark.position.entryID, "Entry-relative capture must resume once heights match")
    }

    /// Companion check for go-lag-log P2: under the exact same controlled height mismatch after
    /// native-top arrival (0.8 -> 0), if the user moves away from top before frames catch up,
    /// the user's position must win when shifted frames publish.
    func testNativeTopArrivalUnderHeightMismatchThenUserMoveLetsUserPositionWin() async throws {
        let service = NativeTopArchiveHeaderMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let oldDefer = CompanionSettledEnvironmentProbe.deferFrameSignalWake
        var synchronizePosition: (@MainActor (Double) -> Void)?
        let oldPos = CompanionReadingRestoreProbe.positionController
        CompanionReadingRestoreProbe.positionController = { incoming, move in
            if incoming == target { synchronizePosition = move }
        }
        defer {
            CompanionSettledEnvironmentProbe.deferFrameSignalWake = oldDefer
            CompanionReadingRestoreProbe.positionController = oldPos
        }

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

        let bookmark = store.readingBookmark(for: target)
        let ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized && bookmark.viewport.metrics?.isAtTrueBottom == true
        }
        XCTAssertTrue(ready)
        let scroll = try XCTUnwrap(findScrollView(in: window))

        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: 1200 - scroll.adjustedContentInset.top), animated: false)
        let paused = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard !bookmark.position.followsLatest,
                  let metrics = bookmark.viewport.metrics,
                  let frameH = bookmark.viewport.frameContentHeight else { return false }
            return abs(metrics.contentHeight - frameH) < 1 && metrics.normalizedOffset > 500
        }
        XCTAssertTrue(paused)

        // Start native-top BEFORE loading the archive header so `restoreReadingPosition` exits
        // immediately (`.navigation`).
        XCTAssertTrue(scroll.delegate?.scrollViewShouldScrollToTop?(scroll) ?? false)

        service.hasEarlierMessages = true
        await store.load(target, force: true)
        let revision = store.conversation(for: target).historyRevision
        let headerSynced = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard bookmark.viewport.historyRevision == revision,
                  bookmark.viewport.hasInitialized,
                  let metrics = bookmark.viewport.metrics,
                  let frameH = bookmark.viewport.frameContentHeight else { return false }
            return abs(metrics.contentHeight - frameH) < 1
        }
        XCTAssertTrue(headerSynced)

        // Deliver arrival 0.8 -> 0, with a simulated transient mismatch across arrival, then user drags to 420.
        let coherentHeight = try XCTUnwrap(bookmark.viewport.frameContentHeight)
        bookmark.viewport.frameContentHeight = coherentHeight - 36
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: -scroll.adjustedContentInset.top + 0.8), animated: false)
        let arrivedFirst = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return !bookmark.viewport.isScrollingToTop
                && (bookmark.viewport.metrics?.normalizedOffset ?? 99) <= 1
        }
        XCTAssertTrue(arrivedFirst)

        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: -scroll.adjustedContentInset.top + 0.8), animated: false)
        let at08 = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return abs((bookmark.viewport.metrics?.normalizedOffset ?? -1) - 0.8) < 0.2
        }
        XCTAssertTrue(at08)
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: -scroll.adjustedContentInset.top), animated: false)
        let arrived0 = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return abs(bookmark.viewport.metrics?.normalizedOffset ?? -1) < 0.2
        }
        XCTAssertTrue(arrived0)
        // Let `completeNativeTopArrival`'s `scrollTo(edge: .top)` flush before simulating the user drag.
        try await pump(window, cycles: 3)

        // User touches and drags down to offset 420 while height lags.
        func findTouchAnchor(in view: UIView) -> CompanionReadingTouchObserver.Anchor? {
            if let anchor = view as? CompanionReadingTouchObserver.Anchor { return anchor }
            return view.subviews.lazy.compactMap(findTouchAnchor).first
        }
        let touchAnchor = try XCTUnwrap(findTouchAnchor(in: window))
        touchAnchor.touchBegan(at: CGPoint(x: touchAnchor.bounds.midX, y: touchAnchor.bounds.midY))
        let userOffset: CGFloat = 420
        bookmark.viewport.isInteracting = true
        try XCTUnwrap(synchronizePosition)(Double(userOffset))
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: userOffset - scroll.adjustedContentInset.top), animated: false)
        let savedUserMove = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return abs(bookmark.position.offset - Double(userOffset)) <= 2
        }
        bookmark.viewport.isInteracting = false
        XCTAssertTrue(savedUserMove, "User drag after arrival must save the user's offset immediately")

        // Restore coherent height and confirm the user's position wins (not pulled back to 0).
        bookmark.viewport.frameContentHeight = coherentHeight
        try await pump(window, cycles: 10)

        XCTAssertGreaterThanOrEqual(scroll.contentOffset.y + scroll.adjustedContentInset.top, 400,
                                    "User's move after arrival must win over the top bookmark once heights match")
        XCTAssertGreaterThanOrEqual(bookmark.position.offset, 400)
    }

    /// Regression for go-rev-1214 P3: touching the transcript from `onFrameSignalBump` right after
    /// "Show earlier messages" must NOT commit pending prepended frames inside `cancelReadingRestoration(.touch)`
    /// or claim the unhandled signal update, so `handleReadingFramesUpdated` still scrolls to keep
    /// the reader's message in place.
    func testShowEarlierThenTouchFromEmitHookKeepsReadersMessageInPlace() async throws {
        let store = CompanionStore(service: SettledHostMockService())
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })
        let items: [CompanionTimelineItem] = (0..<200).map { index in
            .message(.init(id: "earlier-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant,
                           text: "Earlier message \(index) with enough words to give distinct row height."))
        }
        store.apply(.timeline(target, items: items, sequence: 10_000, reset: true, sessionID: "show-earlier-touch"))

        var stopJump: (@MainActor (String?, Bool) -> Void)?
        let oldStopJump = CompanionReadingRestoreProbe.stopJumpController
        CompanionReadingRestoreProbe.stopJumpController = { t, handler in
            if t == target { stopJump = handler }
        }
        let oldBump = CompanionSettledEnvironmentProbe.onFrameSignalBump
        let oldBeforeCommit = CompanionSettledEnvironmentProbe.onBeforePendingFrameCommit
        defer {
            CompanionReadingRestoreProbe.stopJumpController = oldStopJump
            CompanionSettledEnvironmentProbe.onFrameSignalBump = oldBump
            CompanionSettledEnvironmentProbe.onBeforePendingFrameCommit = oldBeforeCommit
        }

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

        func findTouchAnchor(in view: UIView) -> CompanionReadingTouchObserver.Anchor? {
            if let anchor = view as? CompanionReadingTouchObserver.Anchor { return anchor }
            return view.subviews.lazy.compactMap(findTouchAnchor).first
        }

        let bookmark = store.readingBookmark(for: target)
        let readerEntryID = "message:earlier-50"
        let ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized
                && bookmark.viewport.metrics?.isAtTrueBottom == true
                && stopJump != nil
                && findTouchAnchor(in: window) != nil
        }
        XCTAssertTrue(ready)
        let scroll = try XCTUnwrap(findScrollView(in: window))
        let touchAnchor = try XCTUnwrap(findTouchAnchor(in: window))
        let jumpHandler = try XCTUnwrap(stopJump)

        // Scroll up to the top of the initial 150-entry window (at `message:earlier-50`).
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: -scroll.adjustedContentInset.top), animated: false)
        let atWindowTop = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard !bookmark.position.followsLatest,
                  abs(bookmark.position.offset) <= 1,
                  bookmark.viewport.frames[readerEntryID] != nil,
                  bookmark.viewport.frames["message:earlier-0"] == nil,
                  let metrics = bookmark.viewport.metrics,
                  let frameH = bookmark.viewport.frameContentHeight else { return false }
            return abs(metrics.contentHeight - frameH) < 1
        }
        XCTAssertTrue(atWindowTop, "Precondition: reader must be paused at top of the 150-entry window")

        let anchorBefore = try XCTUnwrap(bookmark.viewport.frames[readerEntryID])
        let offsetBefore = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
        let visualBefore = anchorBefore.lowerBound - offsetBefore

        var touchedInEmitHook = false
        let fireTouchIfNeeded: @MainActor () -> Void = {
            guard !touchedInEmitHook else { return }
            touchedInEmitHook = true
            touchAnchor.touchBegan(at: CGPoint(x: touchAnchor.bounds.midX, y: touchAnchor.bounds.midY))
        }
        CompanionSettledEnvironmentProbe.onFrameSignalBump = { _ in
            fireTouchIfNeeded()
        }
        CompanionSettledEnvironmentProbe.onBeforePendingFrameCommit = { pendingFrames in
            guard pendingFrames["message:earlier-0"] != nil else { return }
            fireTouchIfNeeded()
        }

        // Trigger "Show earlier messages"; the emit hook delivers a touch before `.onChange` runs.
        jumpHandler(nil, false)
        let prepended = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return touchedInEmitHook && bookmark.viewport.frames["message:earlier-0"] != nil
        }
        XCTAssertTrue(prepended, "Precondition: Show earlier must prepend earlier-0 and fire the emit-hook touch")
        try await pump(window, cycles: 15)

        let anchorAfter = try XCTUnwrap(bookmark.viewport.frames[readerEntryID])
        let offsetAfter = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
        XCTAssertGreaterThan(anchorAfter.lowerBound, anchorBefore.lowerBound + 500,
                             "Precondition: prepended earlier messages must shift readerEntryID downward")
        XCTAssertGreaterThan(offsetAfter, 500,
                             "Touch inside Show Earlier emit hook must not drop the prepend compensation scroll")
        XCTAssertEqual(anchorAfter.lowerBound - offsetAfter, visualBefore, accuracy: 4,
                       "Reader's message must remain at the same viewport position after Show Earlier + emit-hook touch")
    }

    /// Regression for go-lag-log P2: continuous streaming height changes arriving while native
    /// scroll-to-top reaches offset 0 must not trap `isScrollingToTop`, must keep the reader at
    /// physical top, and must resume entry-relative bookmark capture once matching frames settle.
    func testNativeTopArrivalDuringContinuousStreamingClearsOwnershipAndResumesEntryCapture() async throws {
        let service = NativeTopArchiveHeaderMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

        let bookmark = store.readingBookmark(for: target)
        let ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized && bookmark.viewport.metrics?.isAtTrueBottom == true
        }
        XCTAssertTrue(ready)
        let scroll = try XCTUnwrap(findScrollView(in: window))

        XCTAssertTrue(scroll.delegate?.scrollViewShouldScrollToTop?(scroll) ?? false)
        XCTAssertTrue(bookmark.viewport.isScrollingToTop)

        // Stream growing chunks while moving to offset 0 so contentHeight keeps changing during arrival.
        var accumulated = "Streaming during native-top arrival."
        for chunk in 1...6 {
            accumulated += "\n\nChunk \(chunk): " + String(repeating: "expanding height while arriving at top. ", count: 16)
            store.apply(.upsert(target, .message(.init(id: "reading-helper", role: .assistant, text: accumulated, isStreaming: true, subagentID: "preview-helper")), sequence: nil))
            if chunk == 2 {
                scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: -scroll.adjustedContentInset.top), animated: false)
            }
            window.layoutIfNeeded()
            await Task.yield()
        }

        let clearedAtTop = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return !bookmark.viewport.isScrollingToTop
                && abs(scroll.contentOffset.y + scroll.adjustedContentInset.top) <= 1
        }
        XCTAssertTrue(clearedAtTop, "Native-top ownership must clear promptly despite streaming height changes during arrival")
        XCTAssertEqual(bookmark.position.offset, 0, accuracy: 1)

        // Finish stream and verify entry-relative capture resumes once frames match contentHeight.
        store.apply(.upsert(target, .message(.init(id: "reading-helper", role: .assistant, text: accumulated + "\n\nDone.", isStreaming: false, subagentID: "preview-helper")), sequence: nil))
        let resumedEntry = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard let metrics = bookmark.viewport.metrics, let frameH = bookmark.viewport.frameContentHeight else { return false }
            return abs(metrics.contentHeight - frameH) < 1 && bookmark.position.entryID != nil
        }
        XCTAssertTrue(resumedEntry, "Entry-relative bookmark capture must resume at top once matching frames arrive")
        XCTAssertEqual(scroll.contentOffset.y + scroll.adjustedContentInset.top, 0, accuracy: 1)
        XCTAssertEqual(bookmark.position.offset, 0, accuracy: 1)
    }

    /// Regression for go-lag-log P2: replacing history with a short (single-message) or empty chat
    /// while native scroll-to-top is pending must not leave `isScrollingToTop` stuck or block
    /// auto-follow / subsequent saves.
    func testNativeTopOnShortAndEmptyChatWithHistoryReplacementClearsOwnership() async throws {
        for replacementItems in [
            [CompanionTimelineItem.message(.init(id: "short-only", role: .assistant, text: "Single short reply."))],
            [CompanionTimelineItem]()
        ] {
            let service = NativeTopArchiveHeaderMockService()
            let store = CompanionStore(service: service)
            let target = CompanionPreviewService.target
            let hosts = CompanionPreviewService.hosts(now: .now)
            store.apply(.hosts(hosts))
            await store.load(target)
            let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

            let (window, previous) = try makeKeyWindow()
            let host = UIHostingController(rootView: NavigationStack {
                CompanionConversationView(store: store, agent: agent)
            }.environment(\.scenePhase, .active))
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

            let bookmark = store.readingBookmark(for: target)
            let ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
                window.layoutIfNeeded()
                return bookmark.viewport.hasInitialized && bookmark.viewport.metrics?.isAtTrueBottom == true
            }
            XCTAssertTrue(ready)
            let scroll = try XCTUnwrap(findScrollView(in: window))

            XCTAssertTrue(scroll.delegate?.scrollViewShouldScrollToTop?(scroll) ?? false)
            XCTAssertTrue(bookmark.viewport.isScrollingToTop)

            // Replace history with a short or empty chat while native-top is pending.
            store.apply(.timeline(target, items: replacementItems, sequence: 999, reset: true, sessionID: "short-\(replacementItems.count)"))
            let settled = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
                window.layoutIfNeeded()
                return bookmark.viewport.hasInitialized
                    && !bookmark.viewport.isScrollingToTop
                    && bookmark.position.followsLatest
            }
            XCTAssertTrue(settled, "History replacement to \(replacementItems.count) item(s) must clear native-top ownership and restore following")
            XCTAssertEqual(bookmark.position.offset, 0, accuracy: 1)
        }
    }

    /// Regression for Failure (A):
    /// 1. `CompanionConversationTranscript.body` claims `CompanionReadingMountRegistry.active`
    ///    immediately (clearing stale prior-mount geometry) when `!isPrewarming`, so a deferred
    ///    prior-mount `.onDisappear` arriving after the new mount's layout/geometry pass cannot
    ///    wipe the new mount's `viewport` and stall restoration for 8 s.
    /// 2. A prewarming view never steals `CompanionReadingMountRegistry.active` from a visible mount.
    /// 3. `CompanionLayoutFrameSink.republishLastReportedIfMissing(to:)` and the `nativeMetrics`
    ///    fallback in `restoreReadingPosition` self-heal cleared `frames`/`frameContentHeight`/`metrics`
    ///    after `pending*` was already consumed without stalling 8 s or bumping `frameSignal`.
    func testRemountClaimsViewportOwnershipInBodyBeforeLatePriorDisappearAndSelfHealsRestoration() async throws {
        // Part 1: unit contract for `republishLastReportedIfMissing`.
        do {
            let sink = CompanionLayoutFrameSink()
            let signal = CompanionLayoutFrameSignal()
            let viewport = CompanionReadingViewport()
            let visibility = CompanionTranscriptViewportVisibility()
            sink.bind(viewport: viewport, signal: signal, visibility: visibility)
            sink.shouldNotifySignal = true

            // Before any layout has been measured, nothing is republished.
            XCTAssertFalse(sink.republishLastReportedIfMissing(to: viewport))
            XCTAssertNil(viewport.frameContentHeight)
            XCTAssertTrue(viewport.frames.isEmpty)

            sink.updateSettled(localFrames: ["message:a": 0...120, "message:b": 120...260])
            sink.updateRoot(topPadding: 24, settledOriginY: 0, tailOriginY: nil, contentHeight: 260)
            XCTAssertTrue(sink.commitPending(to: viewport))
            XCTAssertEqual(viewport.frameContentHeight, 284)
            XCTAssertEqual(viewport.frames.count, 2)
            let revBefore = signal.revision

            // Nothing missing -> no-op.
            XCTAssertFalse(sink.republishLastReportedIfMissing(to: viewport))

            // Simulate cleared viewport after pending* was already consumed.
            viewport.frames = [:]
            viewport.frameContentHeight = nil
            XCTAssertFalse(sink.commitPending(to: viewport), "Precondition: pending* already consumed")
            XCTAssertTrue(sink.republishLastReportedIfMissing(to: viewport))
            XCTAssertEqual(viewport.frameContentHeight, 284)
            XCTAssertEqual(viewport.frames["message:a"], 24...144)
            XCTAssertEqual(signal.revision, revBefore, "Self-heal must not bump frameSignal")
        }

        // Part 2: hosted overlap where M2 mounts and lays out BEFORE M1 tears down (late `.onDisappear`),
        // plus verification that `isPrewarming: true` never steals active mount ownership.
        let service = NativeTopArchiveHeaderMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let settledItems = store.conversation(for: target).items.map { item -> CompanionTimelineItem in
            guard case .message(var message) = item, message.isStreaming else { return item }
            message.isStreaming = false
            return .message(message)
        }
        store.apply(.timeline(target, items: settledItems, sequence: 81_000, reset: true,
                              sessionID: store.conversation(for: target).sessionID))

        let (window, previous) = try makeKeyWindow()
        let rootVC = UIViewController()
        window.rootViewController = rootVC
        window.makeKeyAndVisible()
        defer {
            CompanionReadingRestoreProbe.beforeHistoryResume = nil
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            store.stop()
        }

        func attachChild(_ view: some View) -> UIViewController {
            let child = UIHostingController(rootView: view)
            rootVC.addChild(child)
            child.view.frame = rootVC.view.bounds
            child.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            rootVC.view.addSubview(child.view)
            child.didMove(toParent: rootVC)
            return child
        }
        func detachChild(_ child: UIViewController) {
            child.willMove(toParent: nil)
            child.view.removeFromSuperview()
            child.removeFromParent()
        }

        let bookmark = store.readingBookmark(for: target)
        let viewportKey = ObjectIdentifier(bookmark.viewport)
        let entry = "message:reading-100"

        // Mount M1.
        let m1 = attachChild(NavigationStack { CompanionConversationView(store: store, agent: agent) }.environment(\.scenePhase, .active))
        let m1Ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized
                && bookmark.viewport.metrics?.isAtTrueBottom == true
                && bookmark.viewport.frames[entry] != nil
        }
        XCTAssertTrue(m1Ready)
        let m1MountToken = try XCTUnwrap(CompanionReadingMountRegistry.active[viewportKey])
        let m1FramesBeforePrewarm = bookmark.viewport.frames
        let m1HeightBeforePrewarm = bookmark.viewport.frameContentHeight

        // Mount a prewarming view for the same target (without a private override) and verify
        // it never steals active ownership or pollutes M1's geometry.
        let prewarm = attachChild(CompanionConversationView(store: store, agent: agent, isPrewarming: true).environment(\.scenePhase, .active))
        try await pump(window, cycles: 5)
        XCTAssertEqual(CompanionReadingMountRegistry.active[viewportKey], m1MountToken,
                       "Prewarming view must never steal CompanionReadingMountRegistry.active from a visible mount")
        XCTAssertNotNil(bookmark.viewport.metrics, "Prewarming view must not clear visible mount geometry")
        XCTAssertEqual(bookmark.viewport.frames.count, m1FramesBeforePrewarm.count,
                       "Non-override prewarmer must not overwrite a visibly-owned viewport's frames")
        let beforeEntryFrame = try XCTUnwrap(m1FramesBeforePrewarm[entry])
        let afterEntryFrame = try XCTUnwrap(bookmark.viewport.frames[entry])
        XCTAssertEqual(afterEntryFrame.lowerBound, beforeEntryFrame.lowerBound, accuracy: 0.5,
                       "Non-override prewarmer must not shift a visibly-owned viewport's frames")
        if let beforeHeight = m1HeightBeforePrewarm, let afterHeight = bookmark.viewport.frameContentHeight {
            XCTAssertEqual(afterHeight, beforeHeight, accuracy: 0.5,
                           "Non-override prewarmer must not overwrite a visibly-owned viewport's frameContentHeight")
        } else {
            XCTFail("Expected visible mount's frameContentHeight to remain populated")
        }
        detachChild(prewarm)
        try await pump(window, cycles: 3)
        XCTAssertEqual(CompanionReadingMountRegistry.active[viewportKey], m1MountToken,
                       "Disappearing prewarming view must not clear visible mount ownership")
        XCTAssertNotNil(bookmark.viewport.metrics)

        // Prepare paused bookmark seed and mount M2 WHILE M1 is still attached, so M2's body + layout
        // run BEFORE M1's `.onDisappear` (simulating a deferred prior-mount disappear).
        let frame = try XCTUnwrap(bookmark.viewport.frames[entry])
        let seed = CompanionReadingPosition(followsLatest: false, entryID: entry,
            distanceFromEntry: 12, offset: frame.lowerBound + 12, shownEntries: bookmark.position.shownEntries)
        bookmark.position = seed

        var resumeM2: CheckedContinuation<Void, Never>?
        var m2PausedAtYield = false
        CompanionReadingRestoreProbe.beforeHistoryResume = { _ in
            m2PausedAtYield = true
            await withCheckedContinuation { resumeM2 = $0 }
        }
        defer { resumeM2?.resume(); resumeM2 = nil }

        let m2 = attachChild(NavigationStack { CompanionConversationView(store: store, agent: agent) }.environment(\.scenePhase, .active))
        window.layoutIfNeeded()
        // M2's body must ALREADY have claimed ownership synchronously before M1 disappears.
        let m2MountToken = try XCTUnwrap(CompanionReadingMountRegistry.active[viewportKey])
        XCTAssertNotEqual(m2MountToken, m1MountToken, "M2.body must claim monotonic active ownership immediately on remount")
        XCTAssertGreaterThan(m2MountToken.generation, m1MountToken.generation)

        // Wait until M2 has laid out and paused at the initial yield, then detach M1 so M1's late
        // `.onDisappear` fires AFTER M2's layout/geometry pass.
        let m2Yielded = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return m2PausedAtYield && bookmark.viewport.frameContentHeight != nil && bookmark.viewport.metrics != nil
        }
        XCTAssertTrue(m2Yielded)

        detachChild(m1)
        try await pump(window, cycles: 5)
        XCTAssertEqual(CompanionReadingMountRegistry.active[viewportKey], m2MountToken,
                       "Late M1.onDisappear must not overwrite or remove M2's ownership")
        XCTAssertNotNil(bookmark.viewport.metrics, "Late M1.onDisappear must not wipe M2's metrics")
        XCTAssertNotNil(bookmark.viewport.frameContentHeight, "Late M1.onDisappear must not wipe M2's frameContentHeight")

        // Part 3: Now explicitly clear `metrics`, `frames`, and `frameContentHeight` (keeping
        // `nativeMetrics` from M2's attached `CompanionNativeScrollTopObserver`) while `pending*`
        // was already consumed, then resume M2's restoration and prove it self-heals without an 8 s stall.
        XCTAssertNotNil(bookmark.viewport.nativeMetrics, "Precondition: M2's native observer must hold live nativeMetrics")
        bookmark.viewport.metrics = nil
        bookmark.viewport.frames = [:]
        bookmark.viewport.frameContentHeight = nil

        let started = ContinuousClock.now
        resumeM2?.resume()
        resumeM2 = nil

        let arrived = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(4)) {
            window.layoutIfNeeded()
            guard bookmark.viewport.hasInitialized,
                  !bookmark.viewport.isRestoring,
                  bookmark.viewport.restoration?.outcome == .arrived,
                  let openedFrame = bookmark.viewport.frames[entry],
                  let metrics = bookmark.viewport.metrics else { return false }
            return abs((metrics.normalizedOffset - openedFrame.lowerBound) - seed.distanceFromEntry) <= 1
        }
        let elapsed = ContinuousClock.now - started
        XCTAssertTrue(arrived,
                      "Remount after late prior disappear + cleared viewport must self-heal and arrive (outcome=\(String(describing: bookmark.viewport.restoration?.outcome)), metrics=\(String(describing: bookmark.viewport.metrics)), frameH=\(String(describing: bookmark.viewport.frameContentHeight)))")
        XCTAssertLessThan(elapsed, .seconds(3), "Self-healed restoration must not stall for maximumLayoutWait (8 s)")
        detachChild(m2)
    }

    /// Regression for Failure (B):
    /// After `cancelReadingRestoration(.touch)` saves the live position, late `frameSink` batches
    /// (both current-generation and stale-generation) where the saved entry did not move and the
    /// live position already matches the saved bookmark must NOT emit a duplicate `.saved` sample,
    /// while a real position change (or plain-offset bookmark) still recaptures and a real gesture
    /// `.idle` still emits its expected save.
    func testLateUnchangedFrameBatchAfterOpeningTouchEmitsNoDuplicateSaveWhileChangedPositionStillRecaptures() async throws {
        let service = NativeTopArchiveHeaderMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let settledItems = store.conversation(for: target).items.map { item -> CompanionTimelineItem in
            guard case .message(var message) = item, message.isStreaming else { return item }
            message.isStreaming = false
            return .message(message)
        }
        store.apply(.timeline(target, items: settledItems, sequence: 82_000, reset: true,
                              sessionID: store.conversation(for: target).sessionID))

        let bookmark = store.readingBookmark(for: target)
        bookmark.position = .init(followsLatest: false, entryID: "message:reading-90",
                                  distanceFromEntry: 40, offset: 0, shownEntries: 300)
        bookmark.hasMounted = true

        var boundSink: CompanionLayoutFrameSink?
        var synchronizePosition: (@MainActor (Double) -> Void)?
        var drivePhase: ((ScrollPhase) -> Void)?
        var savedCount = 0

        let oldBind = CompanionSettledEnvironmentProbe.onFrameSinkBind
        let oldPosition = CompanionReadingRestoreProbe.positionController
        let oldDeliver = CompanionReadingRestoreProbe.deliver
        let oldRecord = CompanionReadingOpeningProbe.record
        defer {
            CompanionSettledEnvironmentProbe.onFrameSinkBind = oldBind
            CompanionReadingRestoreProbe.positionController = oldPosition
            CompanionReadingRestoreProbe.deliver = oldDeliver
            CompanionReadingOpeningProbe.record = oldRecord
        }

        let (window, previous) = try makeKeyWindow()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

        func findTouchAnchor(in view: UIView?) -> CompanionReadingTouchObserver.Anchor? {
            guard let view else { return nil }
            if let anchor = view as? CompanionReadingTouchObserver.Anchor { return anchor }
            for sub in view.subviews {
                if let found = findTouchAnchor(in: sub) { return found }
            }
            return nil
        }

        CompanionSettledEnvironmentProbe.onFrameSinkBind = { sink, _ in boundSink = sink }
        CompanionReadingRestoreProbe.positionController = { t, handler in
            if t == target { synchronizePosition = handler }
        }
        CompanionReadingOpeningProbe.record = { sample in
            if sample.target == target && sample.phase == .saved { savedCount += 1 }
        }
        CompanionReadingRestoreProbe.deliver = { _, _, _, phaseChanged in
            drivePhase = phaseChanged
            let anchor = findTouchAnchor(in: window)
            XCTAssertNotNil(anchor)
            anchor?.touchBegan(at: CGPoint(x: 10, y: 10))
            return false
        }

        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()

        let touched = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return drivePhase != nil
                && bookmark.viewport.restoration?.outcome == .touch
                && boundSink != nil
                && synchronizePosition != nil
        }
        XCTAssertTrue(touched)
        try await pump(window, cycles: 6)

        let savesAfterTouch = savedCount
        XCTAssertEqual(savesAfterTouch, 1, "Light opening touch must emit exactly one initial save")
        let sink = try XCTUnwrap(boundSink)
        let scroll = try XCTUnwrap(findScrollView(in: window))
        let positionBefore = bookmark.position

        // 1. Current-generation late tail frame update with unchanged total height and unmoved saved entry:
        //    must NOT emit a duplicate `.saved` sample.
        sink.updateTail(localFrames: ["message:reading-helper": 0...111])
        try await pump(window, cycles: 8)
        XCTAssertEqual(savedCount, savesAfterTouch,
                       "Current-generation unchanged-height late frame batch after touch must not emit a duplicate .saved")
        XCTAssertEqual(bookmark.position, positionBefore)

        // 2. Stale-generation late tail frame update (generation advances before commit) with unchanged
        //    live position: must NOT emit a duplicate `.saved` sample.
        sink.updateTail(localFrames: ["message:reading-helper": 0...112])
        sink.advancePositionGeneration()
        try await pump(window, cycles: 8)
        XCTAssertEqual(savedCount, savesAfterTouch,
                       "Stale-generation unchanged-position late frame batch after touch must not emit a duplicate .saved")

        // 3. Real plain-offset / stale bookmark mismatch MUST still recapture on a late frame batch.
        bookmark.position.entryID = nil
        bookmark.position.distanceFromEntry = 0
        sink.updateTail(localFrames: ["message:reading-helper": 0...113])
        let recapturedPlain = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(3)) {
            window.layoutIfNeeded()
            return bookmark.position.entryID != nil && savedCount == savesAfterTouch + 1
        }
        XCTAssertTrue(recapturedPlain, "A stale plain-offset bookmark must still recapture on a coherent frame batch")

        // 4. Real live scroll offset change MUST still recapture.
        let savesBeforeMove = savedCount
        let newOffset = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top) + 220
        try XCTUnwrap(synchronizePosition)(newOffset)
        scroll.setContentOffset(CGPoint(x: 0, y: newOffset - scroll.adjustedContentInset.top), animated: false)
        let recapturedMove = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(3)) {
            window.layoutIfNeeded()
            return abs(bookmark.position.offset - newOffset) <= 2 && savedCount > savesBeforeMove
        }
        XCTAssertTrue(recapturedMove, "A real scroll move must still save the new reading position")

        // 5. Real gesture (`.tracking` -> `.interacting` -> `.idle`) without further movement MUST
        //    still emit its expected gesture-idle save.
        try await pump(window, cycles: 4)
        let savesBeforeGesture = savedCount
        let phase = try XCTUnwrap(drivePhase)
        phase(.tracking)
        phase(.interacting)
        phase(.idle)
        try await pump(window, cycles: 4)
        XCTAssertEqual(savedCount, savesBeforeGesture + 1,
                       "A real gesture ending in .idle must still emit its gesture-idle save")
        drivePhase = nil
    }

    /// Regression for P2 #1:
    /// A previously-bound following-mode `M1` `CompanionLayoutFrameSink` (`shouldNotifySignal == false`)
    /// is unbound when `M2` claims ownership and cannot direct-write stale frames, `frameContentHeight`,
    /// `viewportVisibility`, or signal bumps into `M2`'s shared `viewport` during a teardown/transition
    /// layout pass, while `M2` restores cleanly.
    func testSupersededFollowingModeFrameSinkCannotDirectWriteIntoNewMountsViewport() async throws {
        // Part 1: deterministic unit contract on CompanionLayoutFrameSink + CompanionReadingMountRegistry.
        do {
            let viewport = CompanionReadingViewport()
            viewport.metrics = CompanionScrollMetrics(offset: 0, contentHeight: 400, availableHeight: 300, topInset: 0, bottomInset: 0)
            let m1Token = CompanionReadingMountRegistry.makeToken()
            let m2Token = CompanionReadingMountRegistry.makeToken()
            defer {
                CompanionReadingMountRegistry.release(viewport: viewport, mountToken: m1Token)
                CompanionReadingMountRegistry.release(viewport: viewport, mountToken: m2Token)
            }

            let sink1 = CompanionLayoutFrameSink()
            let signal1 = CompanionLayoutFrameSignal()
            let vis1 = CompanionTranscriptViewportVisibility()
            CompanionReadingMountRegistry.claim(viewport: viewport, mountToken: m1Token)
            sink1.bind(viewport: viewport, signal: signal1, visibility: vis1, mountToken: m1Token)
            sink1.shouldNotifySignal = false

            sink1.updateSettled(localFrames: ["message:m1-a": 0...120])
            sink1.updateRoot(topPadding: 24, settledOriginY: 0, tailOriginY: nil, contentHeight: 120)
            XCTAssertEqual(viewport.frames["message:m1-a"], 24...144)
            XCTAssertEqual(viewport.frameContentHeight, 144)

            // Queue a post-layout signal wake on sink1, then immediately supersede M1 with M2 before it wakes.
            let revBeforeSupersede = signal1.revision
            sink1.shouldNotifySignal = true
            sink1.updateSettled(localFrames: ["message:m1-a": 0...130])
            sink1.shouldNotifySignal = false

            XCTAssertTrue(CompanionReadingMountRegistry.claim(viewport: viewport, mountToken: m2Token))
            viewport.clearGeometry()
            XCTAssertNil(sink1.viewport, "Claiming ownership for M2 must immediately unbind M1's sink")

            // Stale teardown layout pass on M1 (auto-unbound path).
            sink1.updateSettled(localFrames: ["message:m1-stale": 0...500])
            sink1.updateRoot(topPadding: 24, settledOriginY: 0, tailOriginY: nil, contentHeight: 500)
            XCTAssertTrue(viewport.frames.isEmpty, "Unbound M1 sink must not write stale frames into M2's viewport")
            XCTAssertNil(viewport.frameContentHeight, "Unbound M1 sink must not write stale frameContentHeight into M2's viewport")

            // Defense-in-depth: even if sink1's weak refs somehow still pointed at viewport/signal/vis,
            // recompute + schedulePostLayoutUpdate must still refuse to mutate M2's shared viewport or bump signal1.
            sink1.viewport = viewport
            sink1.signal = signal1
            sink1.viewportVisibility = vis1
            sink1.updateSettled(localFrames: ["message:m1-stale-2": 0...600])
            sink1.updateRoot(topPadding: 24, settledOriginY: 0, tailOriginY: nil, contentHeight: 600)
            try await Task.sleep(for: .milliseconds(30))
            XCTAssertTrue(viewport.frames.isEmpty, "Superseded M1 sink must never direct-write stale frames into M2's viewport")
            XCTAssertNil(viewport.frameContentHeight, "Superseded M1 sink must never direct-write stale height into M2's viewport")
            XCTAssertEqual(signal1.revision, revBeforeSupersede, "Superseded M1 sink must not bump signal")
            XCTAssertFalse(vis1.isVisible("message:m1-stale-2"), "Superseded M1 sink must not update visibility")

            // M2's sink binds and writes cleanly.
            let sink2 = CompanionLayoutFrameSink()
            let signal2 = CompanionLayoutFrameSignal()
            let vis2 = CompanionTranscriptViewportVisibility()
            sink2.bind(viewport: viewport, signal: signal2, visibility: vis2, mountToken: m2Token)
            sink2.shouldNotifySignal = false
            sink2.updateSettled(localFrames: ["message:m2-fresh": 0...200])
            sink2.updateRoot(topPadding: 24, settledOriginY: 0, tailOriginY: nil, contentHeight: 200)
            XCTAssertEqual(viewport.frames, ["message:m2-fresh": 24...224])
            XCTAssertEqual(viewport.frameContentHeight, 224)
        }

        // Part 2: hosted following-mode M1 superseded by paused-bookmark M2.
        let service = NativeTopArchiveHeaderMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let settledItems = store.conversation(for: target).items.map { item -> CompanionTimelineItem in
            guard case .message(var message) = item, message.isStreaming else { return item }
            message.isStreaming = false
            return .message(message)
        }
        store.apply(.timeline(target, items: settledItems, sequence: 83_000, reset: true,
                              sessionID: store.conversation(for: target).sessionID))

        var boundSinks: [CompanionLayoutFrameSink] = []
        let oldBind = CompanionSettledEnvironmentProbe.onFrameSinkBind
        let (window, previous) = try makeKeyWindow()
        let rootVC = UIViewController()
        window.rootViewController = rootVC
        window.makeKeyAndVisible()
        defer {
            CompanionSettledEnvironmentProbe.onFrameSinkBind = oldBind
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            store.stop()
        }
        CompanionSettledEnvironmentProbe.onFrameSinkBind = { sink, _ in
            if !boundSinks.contains(where: { $0 === sink }) { boundSinks.append(sink) }
        }

        func attachChild(_ view: some View) -> UIViewController {
            let child = UIHostingController(rootView: view)
            rootVC.addChild(child)
            child.view.frame = rootVC.view.bounds
            child.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            rootVC.view.addSubview(child.view)
            child.didMove(toParent: rootVC)
            return child
        }
        func detachChild(_ child: UIViewController) {
            child.willMove(toParent: nil)
            child.view.removeFromSuperview()
            child.removeFromParent()
        }

        let bookmark = store.readingBookmark(for: target)
        let entry = "message:reading-100"

        // Mount M1 in steady-state following mode (`shouldNotifySignal == false`).
        let m1 = attachChild(NavigationStack { CompanionConversationView(store: store, agent: agent) }.environment(\.scenePhase, .active))
        let m1Ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized
                && bookmark.viewport.metrics?.isAtTrueBottom == true
                && bookmark.viewport.frames[entry] != nil
                && boundSinks.first?.shouldNotifySignal == false
        }
        XCTAssertTrue(m1Ready)
        let m1Sink = try XCTUnwrap(boundSinks.first)
        XCTAssertFalse(m1Sink.shouldNotifySignal, "Precondition: M1 must be in steady-state following mode")

        let entryFrame = try XCTUnwrap(bookmark.viewport.frames[entry])
        let seed = CompanionReadingPosition(followsLatest: false, entryID: entry,
            distanceFromEntry: 14, offset: entryFrame.lowerBound + 14, shownEntries: bookmark.position.shownEntries)
        bookmark.position = seed

        // Mount M2 while M1 is still attached, then inject a stale following-mode layout pass on M1.
        let m2 = attachChild(NavigationStack { CompanionConversationView(store: store, agent: agent) }.environment(\.scenePhase, .active))
        window.layoutIfNeeded()
        XCTAssertNil(m1Sink.viewport, "M2 claiming ownership must unbind M1's following-mode frameSink immediately")

        m1Sink.updateSettled(localFrames: ["message:stale-m1-only": 0...9999])
        m1Sink.updateRoot(topPadding: 24, settledOriginY: 0, tailOriginY: nil, contentHeight: 9999)
        XCTAssertNil(bookmark.viewport.frames["message:stale-m1-only"],
                     "Stale M1 layout pass must not inject frames into M2's viewport")
        XCTAssertNotEqual(bookmark.viewport.frameContentHeight, 10_023,
                          "Stale M1 layout pass must not overwrite M2's frameContentHeight")

        let arrived = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard bookmark.viewport.hasInitialized,
                  !bookmark.viewport.isRestoring,
                  bookmark.viewport.restoration?.outcome == .arrived,
                  let openedFrame = bookmark.viewport.frames[entry],
                  let metrics = bookmark.viewport.metrics else { return false }
            return abs((metrics.normalizedOffset - openedFrame.lowerBound) - seed.distanceFromEntry) <= 1
        }
        XCTAssertTrue(arrived, "M2 must restore cleanly without stale M1 frameSink pollution")
        detachChild(m1)
        detachChild(m2)
    }

    /// Regression for P2 #2:
    /// A superseded `M1`'s `.task` resume, `readingScrollPhaseChanged`, `CompanionReadingTouchObserver`,
    /// and in-flight/cancelled `restoreReadingPosition` loop must not cancel, finish, or overwrite
    /// `M2`'s active restoration or viewport state.
    func testSupersededMountTaskPhaseAndTouchCannotCancelOrOverwriteActiveMountsRestoration() async throws {
        let service = NativeTopArchiveHeaderMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let settledItems = store.conversation(for: target).items.map { item -> CompanionTimelineItem in
            guard case .message(var message) = item, message.isStreaming else { return item }
            message.isStreaming = false
            return .message(message)
        }
        store.apply(.timeline(target, items: settledItems, sequence: 84_000, reset: true,
                              sessionID: store.conversation(for: target).sessionID))

        let oldBeforeResume = CompanionReadingRestoreProbe.beforeHistoryResume
        let oldDeliver = CompanionReadingRestoreProbe.deliver
        let (window, previous) = try makeKeyWindow()
        let rootVC = UIViewController()
        window.rootViewController = rootVC
        window.makeKeyAndVisible()
        defer {
            CompanionReadingRestoreProbe.beforeHistoryResume = oldBeforeResume
            CompanionReadingRestoreProbe.deliver = oldDeliver
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            store.stop()
        }

        func attachChild(_ view: some View) -> UIViewController {
            let child = UIHostingController(rootView: view)
            rootVC.addChild(child)
            child.view.frame = rootVC.view.bounds
            child.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            rootVC.view.addSubview(child.view)
            child.didMove(toParent: rootVC)
            return child
        }
        func detachChild(_ child: UIViewController) {
            child.willMove(toParent: nil)
            child.view.removeFromSuperview()
            child.removeFromParent()
        }
        func findTouchAnchor(in view: UIView?) -> CompanionReadingTouchObserver.Anchor? {
            guard let view else { return nil }
            if let anchor = view as? CompanionReadingTouchObserver.Anchor { return anchor }
            for sub in view.subviews {
                if let found = findTouchAnchor(in: sub) { return found }
            }
            return nil
        }

        let bookmark = store.readingBookmark(for: target)
        let viewportKey = ObjectIdentifier(bookmark.viewport)
        let entry = "message:reading-90"
        bookmark.position = .init(followsLatest: false, entryID: entry,
                                  distanceFromEntry: 24, offset: 0, shownEntries: 300)
        bookmark.hasMounted = true

        // Subcase A: M1's `.task` pauses at `beforeHistoryResume`; M2 mounts, claims ownership, and
        // pauses at `beforeHistoryResume` with its own restorationID; resuming M1's `.task` while
        // superseded must NOT overwrite M2's `hasInitialized`, `historyRevision`, or `restoration`.
        var continuations: [CheckedContinuation<Void, Never>] = []
        defer {
            for c in continuations { c.resume() }
            continuations.removeAll()
        }
        CompanionReadingRestoreProbe.beforeHistoryResume = { _ in
            await withCheckedContinuation { continuations.append($0) }
        }

        let m1A = attachChild(NavigationStack { CompanionConversationView(store: store, agent: agent) }.environment(\.scenePhase, .active))
        let m1APaused = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return continuations.count == 1
        }
        XCTAssertTrue(m1APaused)

        let m2A = attachChild(NavigationStack { CompanionConversationView(store: store, agent: agent) }.environment(\.scenePhase, .active))
        let m2APaused = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return continuations.count == 2
        }
        XCTAssertTrue(m2APaused)
        let m2ARestorationID = try XCTUnwrap(bookmark.viewport.restoration?.id)
        XCTAssertTrue(bookmark.viewport.isRestoring)
        XCTAssertFalse(bookmark.viewport.hasInitialized)

        // Resume superseded M1's `.task` while M2 is still paused at the yield.
        continuations.removeFirst().resume()
        try await pump(window, cycles: 8)
        XCTAssertEqual(bookmark.viewport.restoration?.id, m2ARestorationID,
                       "Superseded M1 `.task` resume must not overwrite M2's restoration")
        XCTAssertNil(bookmark.viewport.restoration?.outcome,
                     "Superseded M1 `.task` resume must not cancel/finish M2's restoration")
        XCTAssertTrue(bookmark.viewport.isRestoring)
        XCTAssertFalse(bookmark.viewport.hasInitialized,
                       "Superseded M1 `.task` resume must not flip M2's hasInitialized")

        // Resume M2 and verify it arrives cleanly, then clean up Subcase A.
        continuations.removeFirst().resume()
        let m2AArrived = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized && !bookmark.viewport.isRestoring
                && bookmark.viewport.restoration?.outcome == .arrived
        }
        XCTAssertTrue(m2AArrived)
        detachChild(m1A)
        detachChild(m2A)
        try await pump(window, cycles: 4)

        // Subcase B: M1 is actively polling in `restoreReadingPosition` (deliver returns false),
        // with captured `m1DrivePhase` and `m1TouchAnchor`. M2 mounts and enters its own active
        // restoration. Firing M1's touch observer, M1's scroll phase transitions, M1's polling loop,
        // and detaching M1 (cancelling M1's task) must leave M2's active restoration intact.
        CompanionReadingRestoreProbe.beforeHistoryResume = nil
        bookmark.position = .init(followsLatest: false, entryID: entry,
                                  distanceFromEntry: 24, offset: 0, shownEntries: 300)

        var allowDeliver = false
        var m1DrivePhase: ((ScrollPhase) -> Void)?
        var captureM1Phase = true
        CompanionReadingRestoreProbe.deliver = { _, _, _, phaseChanged in
            if captureM1Phase && m1DrivePhase == nil {
                m1DrivePhase = phaseChanged
            }
            return allowDeliver
        }

        let m1B = attachChild(NavigationStack { CompanionConversationView(store: store, agent: agent) }.environment(\.scenePhase, .active))
        let m1BActive = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return m1DrivePhase != nil
                && bookmark.viewport.restoration != nil
                && bookmark.viewport.isRestoring
                && findTouchAnchor(in: m1B.view) != nil
        }
        XCTAssertTrue(m1BActive)
        let m1BRestorationID = try XCTUnwrap(bookmark.viewport.restoration?.id)
        let m1BTouchAnchor = try XCTUnwrap(findTouchAnchor(in: m1B.view))
        let driveM1Phase = try XCTUnwrap(m1DrivePhase)
        let m1BToken = try XCTUnwrap(CompanionReadingMountRegistry.active[viewportKey])

        // Mount M2 while M1 is still attached and polling inside `restoreReadingPosition`.
        captureM1Phase = false
        let m2B = attachChild(NavigationStack { CompanionConversationView(store: store, agent: agent) }.environment(\.scenePhase, .active))
        let m2BActive = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard let activeToken = CompanionReadingMountRegistry.active[viewportKey],
                  activeToken != m1BToken,
                  let rest = bookmark.viewport.restoration,
                  rest.id != m1BRestorationID,
                  rest.outcome == nil else { return false }
            return bookmark.viewport.isRestoring
        }
        XCTAssertTrue(m2BActive)
        let m2BRestorationID = try XCTUnwrap(bookmark.viewport.restoration?.id)

        // Fire M1's touch observer, M1's scroll phase transitions, let M1's 50 ms restore loop tick,
        // and detach M1 to cancel M1's sleeping restore task.
        m1BTouchAnchor.touchBegan(at: CGPoint(x: 10, y: 10))
        driveM1Phase(.tracking)
        driveM1Phase(.interacting)
        driveM1Phase(.idle)
        try await Task.sleep(for: .milliseconds(120))
        try await pump(window, cycles: 5)

        XCTAssertEqual(bookmark.viewport.restoration?.id, m2BRestorationID)
        XCTAssertNil(bookmark.viewport.restoration?.outcome,
                     "Superseded M1 touch/phase/restore loop must not cancel M2's active restoration")
        XCTAssertTrue(bookmark.viewport.isRestoring)
        XCTAssertFalse(bookmark.viewport.isInteracting,
                       "Superseded M1 scroll phase must not mutate M2's isInteracting")
        XCTAssertFalse(bookmark.viewport.gesture.hasStarted,
                       "Superseded M1 scroll phase must not mutate M2's gesture")

        detachChild(m1B)
        try await Task.sleep(for: .milliseconds(80))
        try await pump(window, cycles: 5)
        XCTAssertEqual(bookmark.viewport.restoration?.id, m2BRestorationID)
        XCTAssertNil(bookmark.viewport.restoration?.outcome,
                     "Detaching/cancelling superseded M1 must not cancel M2's active restoration")
        XCTAssertTrue(bookmark.viewport.isRestoring)

        // Allow M2 to deliver its scroll and verify clean arrival.
        allowDeliver = true
        let m2BArrived = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized
                && !bookmark.viewport.isRestoring
                && bookmark.viewport.restoration?.outcome == .arrived
        }
        XCTAssertTrue(m2BArrived, "M2 restoration must complete cleanly after superseded M1 callbacks and teardown")
        detachChild(m2B)
    }

    /// Regression for P3 #3 and P3 #4:
    /// 1. Monotonic `CompanionReadingMountToken` ordering never loses track of an older mount even
    ///    after >300 intervening mounts (past the old 256-entry dictionary pruning threshold).
    /// 2. A prewarmer without `readingBookmarkOverride` cannot pollute a visibly-owned shared viewport,
    ///    while a prewarmer with its own `readingBookmarkOverride` still populates its private viewport.
    func testMonotonicMountTokensNeverPruneAndNonOverridePrewarmerCannotPolluteVisiblyOwnedViewport() async throws {
        // Part 1: Monotonic token ordering across >300 intervening mounts.
        do {
            let sharedViewport = CompanionReadingViewport()
            let oldToken = CompanionReadingMountRegistry.makeToken()
            defer {
                CompanionReadingMountRegistry.release(viewport: sharedViewport, mountToken: oldToken)
            }
            XCTAssertFalse(CompanionReadingMountRegistry.claim(viewport: sharedViewport, mountToken: oldToken))

            for _ in 0..<320 {
                let transientViewport = CompanionReadingViewport()
                let transientToken = CompanionReadingMountRegistry.makeToken()
                CompanionReadingMountRegistry.claim(viewport: transientViewport, mountToken: transientToken)
                CompanionReadingMountRegistry.release(viewport: transientViewport, mountToken: transientToken)
            }

            let newerToken = CompanionReadingMountRegistry.makeToken()
            defer {
                CompanionReadingMountRegistry.release(viewport: sharedViewport, mountToken: newerToken)
            }
            XCTAssertGreaterThan(newerToken.generation, oldToken.generation)
            XCTAssertTrue(CompanionReadingMountRegistry.claim(viewport: sharedViewport, mountToken: newerToken))
            XCTAssertFalse(CompanionReadingMountRegistry.claim(viewport: sharedViewport, mountToken: oldToken),
                           "Older token must never reclaim ownership after >300 intervening mounts")
            XCTAssertTrue(CompanionReadingMountRegistry.isOwner(of: sharedViewport, mountToken: newerToken))
            XCTAssertFalse(CompanionReadingMountRegistry.isOwner(of: sharedViewport, mountToken: oldToken))
        }

        // Part 2: Non-override prewarmer cannot pollute a visibly-owned shared viewport's active
        // restoration/geometry/bookmark, whereas an override prewarmer populates its private viewport.
        let service = NativeTopArchiveHeaderMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let settledItems = store.conversation(for: target).items.map { item -> CompanionTimelineItem in
            guard case .message(var message) = item, message.isStreaming else { return item }
            message.isStreaming = false
            return .message(message)
        }
        store.apply(.timeline(target, items: settledItems, sequence: 85_000, reset: true,
                              sessionID: store.conversation(for: target).sessionID))

        let oldBeforeResume = CompanionReadingRestoreProbe.beforeHistoryResume
        let (window, previous) = try makeKeyWindow()
        let rootVC = UIViewController()
        window.rootViewController = rootVC
        window.makeKeyAndVisible()
        defer {
            CompanionReadingRestoreProbe.beforeHistoryResume = oldBeforeResume
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            store.stop()
        }

        func attachChild(_ view: some View) -> UIViewController {
            let child = UIHostingController(rootView: view)
            rootVC.addChild(child)
            child.view.frame = rootVC.view.bounds
            child.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            rootVC.view.addSubview(child.view)
            child.didMove(toParent: rootVC)
            return child
        }
        func detachChild(_ child: UIViewController) {
            child.willMove(toParent: nil)
            child.view.removeFromSuperview()
            child.removeFromParent()
        }

        let bookmark = store.readingBookmark(for: target)
        let viewportKey = ObjectIdentifier(bookmark.viewport)
        bookmark.position = .init(followsLatest: false, entryID: "message:reading-90",
                                  distanceFromEntry: 18, offset: 0, shownEntries: 300)
        bookmark.hasMounted = true

        // Pause visible M1 at `beforeHistoryResume` so M1 holds an active restoration on the shared viewport.
        var resumeM1: CheckedContinuation<Void, Never>?
        defer { resumeM1?.resume(); resumeM1 = nil }
        CompanionReadingRestoreProbe.beforeHistoryResume = { _ in
            if resumeM1 == nil {
                await withCheckedContinuation { resumeM1 = $0 }
            }
        }

        let visibleMount = attachChild(NavigationStack { CompanionConversationView(store: store, agent: agent) }.environment(\.scenePhase, .active))
        let m1Paused = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return resumeM1 != nil && bookmark.viewport.restoration != nil
        }
        XCTAssertTrue(m1Paused)
        let m1Token = try XCTUnwrap(CompanionReadingMountRegistry.active[viewportKey])
        let m1RestorationID = try XCTUnwrap(bookmark.viewport.restoration?.id)

        // Mount a prewarming view WITHOUT `readingBookmarkOverride` while M1 owns the shared viewport.
        let nonOverridePrewarm = attachChild(CompanionConversationView(store: store, agent: agent, isPrewarming: true).environment(\.scenePhase, .active))
        try await pump(window, cycles: 10)
        XCTAssertEqual(CompanionReadingMountRegistry.active[viewportKey], m1Token,
                       "Non-override prewarmer must not claim ownership of visibly-owned viewport")
        XCTAssertEqual(bookmark.viewport.restoration?.id, m1RestorationID,
                       "Non-override prewarmer must not overwrite visibly-owned viewport's restoration")
        XCTAssertNil(bookmark.viewport.restoration?.outcome,
                     "Non-override prewarmer must not cancel visibly-owned viewport's restoration")
        XCTAssertTrue(bookmark.viewport.isRestoring)
        XCTAssertFalse(bookmark.viewport.hasInitialized,
                       "Non-override prewarmer must not mutate visibly-owned viewport's hasInitialized")
        detachChild(nonOverridePrewarm)
        try await pump(window, cycles: 4)

        // Mount a prewarming view WITH a private `readingBookmarkOverride`: must populate its own
        // private viewport while leaving M1's visibly-owned shared viewport untouched.
        let privateBookmark = CompanionReadingBookmark()
        let overridePrewarm = attachChild(CompanionConversationView(store: store, agent: agent, isPrewarming: true, readingBookmarkOverride: privateBookmark).environment(\.scenePhase, .active))
        let privateReady = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return privateBookmark.viewport.hasInitialized && !privateBookmark.viewport.frames.isEmpty
        }
        XCTAssertTrue(privateReady, "Prewarmer with private readingBookmarkOverride must still populate its private viewport")
        XCTAssertEqual(CompanionReadingMountRegistry.active[viewportKey], m1Token)
        XCTAssertEqual(bookmark.viewport.restoration?.id, m1RestorationID)
        XCTAssertNil(bookmark.viewport.restoration?.outcome)

        detachChild(overridePrewarm)
        resumeM1?.resume()
        resumeM1 = nil
        let m1Arrived = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized && !bookmark.viewport.isRestoring
                && bookmark.viewport.restoration?.outcome == .arrived
        }
        XCTAssertTrue(m1Arrived, "Visible M1 must finish restoring cleanly after prewarmers detach")
        detachChild(visibleMount)
    }

    /// Regression for strict `CompanionReadingMountRegistry.isOwner`, unconditional clear on active
    /// `isVisibilityManaged == true` `.onDisappear`, and fenced `onAccessibilityFocusInSettled`.
    func testStrictOwnershipUnconditionalManagedClearAndFencedVoiceOverFocus() async throws {
        // Part 1: Unit contract — `isOwner` is strictly `active[key] == mountToken` (false when nil).
        do {
            let viewport = CompanionReadingViewport()
            let key = ObjectIdentifier(viewport)
            let m1Token = CompanionReadingMountRegistry.makeToken()
            let prewarmToken = CompanionReadingMountRegistry.makeToken()
            defer {
                CompanionReadingMountRegistry.release(viewport: viewport, mountToken: m1Token)
                CompanionReadingMountRegistry.release(viewport: viewport, mountToken: prewarmToken)
            }

            XCTAssertNil(CompanionReadingMountRegistry.active[key])
            XCTAssertFalse(CompanionReadingMountRegistry.isOwner(of: viewport, mountToken: m1Token),
                           "Unclaimed viewport must not report an unmounted token as owner")
            XCTAssertFalse(CompanionReadingMountRegistry.isOwner(of: viewport, mountToken: prewarmToken),
                           "Unclaimed viewport must not report a prewarmer token as owner")

            CompanionReadingMountRegistry.claim(viewport: viewport, mountToken: m1Token)
            XCTAssertTrue(CompanionReadingMountRegistry.isOwner(of: viewport, mountToken: m1Token))
            XCTAssertFalse(CompanionReadingMountRegistry.isOwner(of: viewport, mountToken: prewarmToken))

            XCTAssertTrue(CompanionReadingMountRegistry.release(viewport: viewport, mountToken: m1Token))
            XCTAssertNil(CompanionReadingMountRegistry.active[key])
            XCTAssertFalse(CompanionReadingMountRegistry.isOwner(of: viewport, mountToken: m1Token),
                           "Released mount must not remain owner when active[key] == nil")
            XCTAssertFalse(CompanionReadingMountRegistry.isOwner(of: viewport, mountToken: prewarmToken),
                           "Non-override prewarmer must not become owner when active[key] == nil")
            XCTAssertFalse(CompanionReadingMountRegistry.claim(viewport: viewport, mountToken: m1Token),
                           "Late teardown body re-evaluation must not re-claim a released mount")
            XCTAssertNil(CompanionReadingMountRegistry.active[key])
            XCTAssertFalse(CompanionReadingMountRegistry.claim(viewport: viewport, mountToken: m1Token, allowReappear: true))
            XCTAssertTrue(CompanionReadingMountRegistry.isOwner(of: viewport, mountToken: m1Token),
                          "Genuine .onAppear (allowReappear: true) must reclaim when unclaimed")
            XCTAssertTrue(CompanionReadingMountRegistry.release(viewport: viewport, mountToken: m1Token))
        }

        // Part 2: Hosted proof for non-override prewarmer on unclaimed viewport, `isVisibilityManaged == true`
        // active vs. superseded `.onDisappear`, and fenced `onAccessibilityFocusInSettled`.
        let service = NativeTopArchiveHeaderMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let settledItems = store.conversation(for: target).items.map { item -> CompanionTimelineItem in
            guard case .message(var message) = item, message.isStreaming else { return item }
            message.isStreaming = false
            return .message(message)
        }
        store.apply(.timeline(target, items: settledItems, sequence: 87_000, reset: true,
                              sessionID: store.conversation(for: target).sessionID))

        let (window, previous) = try makeKeyWindow()
        let rootVC = UIViewController()
        window.rootViewController = rootVC
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            store.stop()
        }

        func attachChild(_ view: some View) -> UIViewController {
            let child = UIHostingController(rootView: view)
            rootVC.addChild(child)
            child.view.frame = rootVC.view.bounds
            child.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            rootVC.view.addSubview(child.view)
            child.didMove(toParent: rootVC)
            return child
        }
        func detachChild(_ child: UIViewController) {
            child.willMove(toParent: nil)
            child.view.removeFromSuperview()
            child.removeFromParent()
        }

        let bookmark = store.readingBookmark(for: target)
        let viewportKey = ObjectIdentifier(bookmark.viewport)
        XCTAssertNil(CompanionReadingMountRegistry.active[viewportKey])

        // 2a. Non-override prewarmer against an unclaimed viewport must not populate shared viewport geometry.
        let unclaimedPrewarm = attachChild(
            CompanionConversationView(store: store, agent: agent, isPrewarming: true)
                .environment(\.scenePhase, .active)
        )
        try await pump(window, cycles: 10)
        XCTAssertNil(CompanionReadingMountRegistry.active[viewportKey],
                     "Non-override prewarmer must never claim an unclaimed shared viewport")
        XCTAssertNil(bookmark.viewport.metrics,
                     "Non-override prewarmer must not write metrics to an unclaimed shared viewport")
        XCTAssertNil(bookmark.viewport.nativeMetrics,
                     "Non-override prewarmer must not write nativeMetrics to an unclaimed shared viewport")
        XCTAssertTrue(bookmark.viewport.frames.isEmpty,
                      "Non-override prewarmer must not write frames to an unclaimed shared viewport")
        XCTAssertFalse(bookmark.viewport.hasInitialized,
                       "Non-override prewarmer must not initialize an unclaimed shared viewport")
        detachChild(unclaimedPrewarm)
        try await pump(window, cycles: 4)

        // 2b. `isVisibilityManaged == true` disappearing as the active owner clears stale geometry,
        //     and a late `onAccessibilityFocusInSettled` callback on the released mount is ignored.
        let managedM1 = attachChild(
            NavigationStack {
                CompanionConversationView(store: store, agent: agent, isVisible: true)
            }.environment(\.scenePhase, .active)
        )
        let m1Ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized
                && !bookmark.viewport.frames.isEmpty
                && (bookmark.viewport.metrics != nil || bookmark.viewport.nativeMetrics != nil)
                && CompanionReadingMountRegistry.active[viewportKey] != nil
        }
        XCTAssertTrue(m1Ready, "Managed M1 must initialize and claim the shared viewport")
        let m1SettledVC = try XCTUnwrap(findSettledHostController(in: managedM1))
        let m1FocusCallback = try XCTUnwrap(m1SettledVC.onAccessibilityFocusInSettled)

        detachChild(managedM1)
        let m1Released = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return CompanionReadingMountRegistry.active[viewportKey] == nil
        }
        XCTAssertTrue(m1Released, "Managed M1 must release ownership on disappear")
        XCTAssertNil(bookmark.viewport.metrics,
                     "Active isVisibilityManaged mount disappearing must clear stale metrics")
        XCTAssertNil(bookmark.viewport.nativeMetrics,
                     "Active isVisibilityManaged mount disappearing must clear stale nativeMetrics")
        XCTAssertTrue(bookmark.viewport.frames.isEmpty,
                      "Active isVisibilityManaged mount disappearing must clear stale frames")
        XCTAssertNil(bookmark.viewport.frameContentHeight,
                     "Active isVisibilityManaged mount disappearing must clear stale frameContentHeight")

        // Late VoiceOver focus callback on released M1 (active[key] == nil) must be ignored.
        let sentinelPosition = CompanionReadingPosition(
            followsLatest: true,
            entryID: "message:sentinel",
            distanceFromEntry: 7,
            offset: 42,
            shownEntries: 300
        )
        bookmark.position = sentinelPosition
        m1FocusCallback(.revealed(normalizedOffset: 333))
        m1FocusCallback(.pausedInPlace(liveNormalizedOffset: 222))
        XCTAssertEqual(bookmark.position, sentinelPosition,
                       "onAccessibilityFocusInSettled must be ignored when mount no longer owns readingViewport")

        // 2c. Superseded `isVisibilityManaged == true` mount: late disappear after M2 claimed must NOT
        //     clear M2's geometry, and superseded M1's VoiceOver focus callback must not mutate M2's bookmark.
        let managedM1B = attachChild(
            NavigationStack {
                CompanionConversationView(store: store, agent: agent, isVisible: true)
            }.environment(\.scenePhase, .active)
        )
        let m1BReady = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized
                && !bookmark.viewport.frames.isEmpty
                && CompanionReadingMountRegistry.active[viewportKey] != nil
        }
        XCTAssertTrue(m1BReady)
        let m1BToken = try XCTUnwrap(CompanionReadingMountRegistry.active[viewportKey])
        let m1BFocusCallback = try XCTUnwrap(findSettledHostController(in: managedM1B)?.onAccessibilityFocusInSettled)

        // Mount M2 while M1B is still attached so M2 supersedes M1B before M1B's `.onDisappear`.
        let managedM2 = attachChild(
            NavigationStack {
                CompanionConversationView(store: store, agent: agent, isVisible: true)
            }.environment(\.scenePhase, .active)
        )
        let m2Ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard let active = CompanionReadingMountRegistry.active[viewportKey], active != m1BToken else {
                return false
            }
            return bookmark.viewport.hasInitialized
                && !bookmark.viewport.frames.isEmpty
                && (bookmark.viewport.metrics != nil || bookmark.viewport.nativeMetrics != nil)
        }
        XCTAssertTrue(m2Ready, "M2 must supersede M1B and populate fresh geometry")
        let m2Token = try XCTUnwrap(CompanionReadingMountRegistry.active[viewportKey])
        let m2PositionBeforeLateFocus = bookmark.position

        // Superseded M1B VoiceOver focus callback must be ignored while M2 owns the viewport.
        m1BFocusCallback(.revealed(normalizedOffset: 777))
        m1BFocusCallback(.pausedInPlace(liveNormalizedOffset: 555))
        XCTAssertEqual(bookmark.position, m2PositionBeforeLateFocus,
                       "Superseded mount's onAccessibilityFocusInSettled must not mutate M2's bookmark")

        // Late disappear of superseded M1B must NOT clear M2's geometry or release M2's ownership.
        detachChild(managedM1B)
        try await pump(window, cycles: 8)
        XCTAssertEqual(CompanionReadingMountRegistry.active[viewportKey], m2Token,
                       "Superseded M1B disappear must not release M2's ownership")
        XCTAssertFalse(bookmark.viewport.frames.isEmpty,
                       "Superseded M1B disappear must not clear M2's frames")
        XCTAssertTrue(bookmark.viewport.metrics != nil || bookmark.viewport.nativeMetrics != nil,
                      "Superseded M1B disappear must not clear M2's metrics")

        detachChild(managedM2)
        let m2Released = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return CompanionReadingMountRegistry.active[viewportKey] == nil
        }
        XCTAssertTrue(m2Released)
    }

    /// Regression (P2-1): A following-mode chat that disappears (e.g. covered by a pushed route or
    /// `.fullScreenCover`) and reappears without layout changes must republish `viewport.frames`,
    /// `viewport.frameContentHeight`, and `viewportVisibility` cleanly instead of staying empty/nil.
    func testFollowingModeReappearRepublishesFramesHeightAndVisibility() async throws {
        let service = NativeTopArchiveHeaderMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let settledItems = store.conversation(for: target).items.map { item -> CompanionTimelineItem in
            guard case .message(var message) = item, message.isStreaming else { return item }
            message.isStreaming = false
            return .message(message)
        }
        store.apply(.timeline(target, items: settledItems, sequence: 88_000, reset: true,
                              sessionID: store.conversation(for: target).sessionID))

        let bookmark = store.readingBookmark(for: target)
        bookmark.position.followsLatest = true
        let viewportKey = ObjectIdentifier(bookmark.viewport)

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            store.stop()
        }

        let initialReady = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard bookmark.viewport.hasInitialized,
                  !bookmark.viewport.frames.isEmpty,
                  bookmark.viewport.frameContentHeight != nil,
                  CompanionReadingMountRegistry.active[viewportKey] != nil,
                  let visibility = self.findSettledHostController(in: host)?.hostingController?.rootView.refs.viewportVisibility else {
                return false
            }
            return bookmark.viewport.frames.keys.contains(where: { visibility.isVisible($0) })
        }
        XCTAssertTrue(initialReady, "Following-mode chat must initialize with frames, content height, and visible entries")

        let visibility = try XCTUnwrap(findSettledHostController(in: host)?.hostingController?.rootView.refs.viewportVisibility)
        let initialFrameCount = bookmark.viewport.frames.count
        let initialHeight = try XCTUnwrap(bookmark.viewport.frameContentHeight)
        let initiallyVisibleIDs = bookmark.viewport.frames.keys.filter { visibility.isVisible($0) }
        XCTAssertFalse(initiallyVisibleIDs.isEmpty, "At least one entry must be marked visible before cover")

        // Present a full-screen cover over the chat (identical to `.fullScreenCover` such as Terminal)
        // so `CompanionConversationTranscript` keeps its `@State` `frameSink` while `.onDisappear` runs.
        let cover = UIViewController()
        cover.modalPresentationStyle = .fullScreen
        cover.view.backgroundColor = .systemBackground
        host.present(cover, animated: false)

        let disappeared = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return CompanionReadingMountRegistry.active[viewportKey] == nil
        }
        XCTAssertTrue(disappeared, "Presenting a full-screen cover must fire .onDisappear and release ownership")
        XCTAssertTrue(bookmark.viewport.frames.isEmpty, ".onDisappear must clear viewport.frames")
        XCTAssertNil(bookmark.viewport.frameContentHeight, ".onDisappear must clear viewport.frameContentHeight")
        XCTAssertTrue(initiallyVisibleIDs.allSatisfy { !visibility.isVisible($0) },
                      ".onDisappear must reset viewportVisibility")

        // Dismiss the cover with zero layout changes.
        cover.dismiss(animated: false)

        let reappeared = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return CompanionReadingMountRegistry.active[viewportKey] != nil
                && !bookmark.viewport.frames.isEmpty
                && bookmark.viewport.frameContentHeight != nil
                && bookmark.viewport.frames.keys.contains(where: { visibility.isVisible($0) })
        }
        XCTAssertTrue(reappeared,
                      "Following-mode reappear without layout changes must repopulate frames, content height, and viewportVisibility")
        XCTAssertEqual(bookmark.viewport.frames.count, initialFrameCount,
                       "Republished frame count must match the pre-disappear layout")
        XCTAssertEqual(try XCTUnwrap(bookmark.viewport.frameContentHeight), initialHeight, accuracy: 0.5,
                       "Republished frameContentHeight must match the pre-disappear layout")
    }

    /// Regression (P2-2): Overlapping cover dismiss where `M1.onAppear` runs BEFORE `M2.onDisappear`
    /// must mint a fresh monotonic token for `M1`, take over ownership cleanly (clearing `M2`'s stale
    /// geometry), bind `M1`'s `frameSink`, repopulate frames, and remain active owner after `M2.onDisappear`.
    /// Also verifies `CompanionReadingMountRegistry.claim(..., allowReappear: true)` is atomic on rejection.
    func testOverlappingCoverDismissReappearBeforeDisappearAndAtomicClaim() async throws {
        // Part 1: Unit contract — rejected `claim(..., allowReappear: true)` must leave `releasedTokenSet` untouched.
        do {
            let viewport = CompanionReadingViewport()
            let key = ObjectIdentifier(viewport)
            let t1 = CompanionReadingMountRegistry.makeToken()
            let t2 = CompanionReadingMountRegistry.makeToken()
            defer {
                CompanionReadingMountRegistry.release(viewport: viewport, mountToken: t1)
                CompanionReadingMountRegistry.release(viewport: viewport, mountToken: t2)
            }

            CompanionReadingMountRegistry.claim(viewport: viewport, mountToken: t1)
            XCTAssertTrue(CompanionReadingMountRegistry.release(viewport: viewport, mountToken: t1))

            CompanionReadingMountRegistry.claim(viewport: viewport, mountToken: t2)
            XCTAssertEqual(CompanionReadingMountRegistry.active[key], t2)

            // Rejected reappear claim for older token t1 while newer t2 owns viewport must have zero side effects.
            XCTAssertFalse(CompanionReadingMountRegistry.claim(viewport: viewport, mountToken: t1, allowReappear: true),
                           "Older token must be rejected when a newer token owns the viewport")
            XCTAssertEqual(CompanionReadingMountRegistry.active[key], t2)

            // After t2 releases, a non-reappear claim for t1 must STILL fail because t1 stayed in `releasedTokenSet`.
            XCTAssertTrue(CompanionReadingMountRegistry.release(viewport: viewport, mountToken: t2))
            XCTAssertNil(CompanionReadingMountRegistry.active[key])
            XCTAssertFalse(CompanionReadingMountRegistry.claim(viewport: viewport, mountToken: t1, allowReappear: false),
                           "Rejected allowReappear claim must not evict token from releasedTokenSet (atomic claim)")
            XCTAssertNil(CompanionReadingMountRegistry.active[key])
        }

        // Part 2: Hosted overlapping dismiss (`M1` disappears -> `M2` claims -> `M1.onAppear` BEFORE `M2.onDisappear`).
        let service = NativeTopArchiveHeaderMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let settledItems = store.conversation(for: target).items.map { item -> CompanionTimelineItem in
            guard case .message(var message) = item, message.isStreaming else { return item }
            message.isStreaming = false
            return .message(message)
        }
        store.apply(.timeline(target, items: settledItems, sequence: 89_000, reset: true,
                              sessionID: store.conversation(for: target).sessionID))

        final class ManualAppearanceContainer: UIViewController {
            override var shouldAutomaticallyForwardAppearanceMethods: Bool { false }
        }

        let (window, previous) = try makeKeyWindow()
        let container = ManualAppearanceContainer()
        window.rootViewController = container
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            store.stop()
        }

        func attachChild(_ view: some View) -> UIViewController {
            let child = UIHostingController(rootView: view)
            container.addChild(child)
            child.view.frame = container.view.bounds
            child.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.view.addSubview(child.view)
            child.didMove(toParent: container)
            child.beginAppearanceTransition(true, animated: false)
            child.endAppearanceTransition()
            return child
        }

        let bookmark = store.readingBookmark(for: target)
        let viewportKey = ObjectIdentifier(bookmark.viewport)

        // 1. Mount M1 and wait for initial layout and ownership.
        let m1 = attachChild(
            NavigationStack {
                CompanionConversationView(store: store, agent: agent)
            }.environment(\.scenePhase, .active)
        )
        let m1Ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized
                && !bookmark.viewport.frames.isEmpty
                && bookmark.viewport.frameContentHeight != nil
                && CompanionReadingMountRegistry.active[viewportKey] != nil
        }
        XCTAssertTrue(m1Ready, "M1 must initialize and claim the shared viewport")
        let m1InitialToken = try XCTUnwrap(CompanionReadingMountRegistry.active[viewportKey])
        let m1Sink = try XCTUnwrap(findSettledHostController(in: m1)?.hostingController?.rootView.frameSink)

        // 2. Disappear M1 (removing its view from the window fires `.onDisappear` while keeping
        //    the `UIHostingController` and SwiftUI `@State` alive, just like a full-screen cover).
        m1.beginAppearanceTransition(false, animated: false)
        m1.view.removeFromSuperview()
        m1.endAppearanceTransition()
        let m1Disappeared = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return CompanionReadingMountRegistry.active[viewportKey] == nil
        }
        XCTAssertTrue(m1Disappeared, "M1 must release ownership on disappear")

        // 3. Mount M2 sharing the same `readingViewport` (as in `CompanionReviewView` `.fullScreenCover`).
        let m2 = attachChild(
            NavigationStack {
                CompanionConversationView(store: store, agent: agent)
            }.environment(\.scenePhase, .active)
        )
        let m2Ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard let active = CompanionReadingMountRegistry.active[viewportKey],
                  active.generation > m1InitialToken.generation else { return false }
            return bookmark.viewport.hasInitialized
                && !bookmark.viewport.frames.isEmpty
                && bookmark.viewport.frameContentHeight != nil
        }
        XCTAssertTrue(m2Ready, "M2 must claim the shared viewport with a newer generation token")
        let m2Token = try XCTUnwrap(CompanionReadingMountRegistry.active[viewportKey])
        XCTAssertGreaterThan(m2Token.generation, m1InitialToken.generation)

        // Plant a sentinel stale frame entry owned by M2 to prove M1's takeover clears M2's geometry.
        bookmark.viewport.frames["message:m2-stale-sentinel"] = 0...12

        // 4. Overlapping cover dismiss: re-add M1's view so M1.onAppear runs BEFORE M2.onDisappear.
        m1.beginAppearanceTransition(true, animated: false)
        m1.view.frame = container.view.bounds
        container.view.addSubview(m1.view)
        m1.endAppearanceTransition()

        let m1Reclaimed = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard let active = CompanionReadingMountRegistry.active[viewportKey],
                  active.generation > m2Token.generation else { return false }
            return !bookmark.viewport.frames.isEmpty
                && bookmark.viewport.frameContentHeight != nil
        }
        XCTAssertTrue(m1Reclaimed, "Reappearing M1 must mint a newer token, take over from M2, and republish frames")
        let m1ReappearToken = try XCTUnwrap(CompanionReadingMountRegistry.active[viewportKey])
        XCTAssertGreaterThan(m1ReappearToken.generation, m2Token.generation)
        XCTAssertNil(bookmark.viewport.frames["message:m2-stale-sentinel"],
                     "M1 takeover must clear M2's stale geometry before republishing M1's frames")
        XCTAssertTrue(CompanionReadingMountRegistry.canSinkWrite(m1Sink, to: bookmark.viewport),
                      "M1's frameSink must be bound as the active sink after takeover")

        // 5. Late M2.onDisappear runs after M1 has already taken over.
        m2.beginAppearanceTransition(false, animated: false)
        m2.endAppearanceTransition()
        m2.willMove(toParent: nil)
        m2.view.removeFromSuperview()
        m2.removeFromParent()
        try await pump(window, cycles: 10)

        XCTAssertEqual(CompanionReadingMountRegistry.active[viewportKey], m1ReappearToken,
                       "Late M2.onDisappear must not release M1's ownership")
        XCTAssertFalse(bookmark.viewport.frames.isEmpty,
                       "Late M2.onDisappear must not clear M1's republished frames")
        XCTAssertNotNil(bookmark.viewport.frameContentHeight,
                        "Late M2.onDisappear must not clear M1's republished frameContentHeight")
        XCTAssertTrue(CompanionReadingMountRegistry.canSinkWrite(m1Sink, to: bookmark.viewport),
                      "M1's frameSink must remain bound after late M2.onDisappear")

        // Clean up M1.
        m1.beginAppearanceTransition(false, animated: false)
        m1.endAppearanceTransition()
        m1.willMove(toParent: nil)
        m1.view.removeFromSuperview()
        m1.removeFromParent()
        let m1FinalReleased = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return CompanionReadingMountRegistry.active[viewportKey] == nil
        }
        XCTAssertTrue(m1FinalReleased)
    }
}
