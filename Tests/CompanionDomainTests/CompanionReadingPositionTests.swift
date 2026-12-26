import Foundation
import Observation
import Testing
@testable import CompanionDomain

struct CompanionReadingPositionTests {
    @Test func rotationPreservesPausedMarkerRelativeToNavigationBar() {
        // #1319, iPhone 17. The 13 preceding messages each lose a 22pt line.
        // Model the marker inside its padded row, retaining the half-pixel AX residual.
        let portraitOffset = 1340 + 1.0 / 3
        let distance = 10 + 1.0 / 6
        let portraitTop = portraitOffset + distance - 8 - 22
        let landscapeTop = portraitTop - 13 * 22
        let portrait = ["176": portraitTop...(portraitTop + 96)]
        let landscape = ["176": landscapeTop...(landscapeTop + 74)]
        var position = CompanionReadingPosition(followsLatest: false)
        position.capture(offset: portraitOffset, frames: portrait, headerClearance: 8)
        #expect(position.entryID == "176")

        // Reflow can precede the compact bar. The same bookmark must then absorb
        // the clearance change exactly once, even without another row movement.
        let reflow = position.restoredOffset(frames: landscape, headerClearance: 8)
        #expect(abs(reflow - (1054 + 1.0 / 3)) < 1e-9)
        let landscapeOffset = position.restoredOffset(frames: landscape, headerClearance: 0)
        #expect(abs(landscapeTop + 22 - landscapeOffset - distance) < 1e-9)
        let landscapeAX = landscapeTop + 22 - 1.0 / 6
        #expect(abs(landscapeAX - reflow - 2) < 1e-9)
        #expect(abs(landscapeAX - landscapeOffset - 10) < 1e-9)

        position.capture(offset: landscapeOffset, frames: landscape, headerClearance: 0)
        #expect(position.restoredOffset(frames: landscape, headerClearance: 0) == landscapeOffset)
        #expect(abs(position.restoredOffset(frames: portrait, headerClearance: 8) - portraitOffset) < 1e-9)
        #expect(!position.followsLatest)
    }

    @Test func headerClearanceDoesNotMoveTopJumpsOrMissingEntries() {
        let frames: [String: ClosedRange<Double>] = ["row": 24...200]
        var position = CompanionReadingPosition(followsLatest: false)
        position.capture(offset: 0, frames: frames, headerClearance: 0)
        #expect(position.restoredOffset(frames: frames, headerClearance: 8) == 0)
        let jump = CompanionReadingPosition(followsLatest: false, entryID: "row")
        #expect(jump.restoredOffset(frames: frames, headerClearance: 8) == 24)
        position.capture(offset: 50, frames: frames, headerClearance: 8)
        #expect(position.restoredOffset(frames: [:], headerClearance: 0) == 50)
        #expect(position.restoredOffset(frames: ["row": 124...300], headerClearance: 8) == 150)
    }

    @Test(arguments: [0.0, 0.4, 0.6]) func captureRequiresHalfAPointOfVisibleEntryWithoutMovingTheRestore(overlap: Double) {
        let frames: [String: ClosedRange<Double>] = ["previous": 0...(100 + overlap), "next": (100 + overlap)...200]
        var position = CompanionReadingPosition(followsLatest: false)
        position.capture(offset: 100, frames: frames)
        #expect(position.entryID == (overlap > CompanionReadingPosition.minimumVisibleExtent ? "previous" : "next"))
        #expect(position.restoredOffset(frames: frames) == 100)
        let shifted = frames.mapValues { ($0.lowerBound + 250)...($0.upperBound + 250) }
        #expect(position.restoredOffset(frames: shifted) == 350,
                "Changing which boundary row is captured must not change the restored pixel")
    }
    @Test @MainActor func stalledRestorationExhaustsItsBudgetWithoutLosingTheReadingBookmark() {
        let bookmark = CompanionReadingBookmark()
        bookmark.position = .init(followsLatest: false, entryID: "message:reading", distanceFromEntry: 8, offset: 400)
        let viewport = bookmark.viewport
        let revision = UUID()
        var restore = CompanionReadingRestoration(revision: revision, startedAt: 0)
        let metrics = CompanionScrollMetrics(offset: 100, contentHeight: 1_000, containerHeight: 500)
        #expect(restore.next(now: 0, revision: revision, followsLatest: false, metrics: nil,
                             frameContentHeight: nil, proposedOffset: 400) == .wait)
        #expect(restore.next(now: 0, revision: revision, followsLatest: false, metrics: metrics,
                             frameContentHeight: 900, proposedOffset: 400) == .wait)
        for attempt in 0..<CompanionReadingRestoration.maximumAttempts {
            #expect(restore.next(now: Double(attempt) / 100, revision: revision, followsLatest: false,
                                 metrics: metrics, frameContentHeight: 1_000, proposedOffset: 400 + Double(attempt)) == .scroll(400),
                    "Streaming layout cannot move an already chosen restoration target")
        }
        #expect(restore.next(now: 0.5, revision: revision, followsLatest: false, metrics: metrics,
                             frameContentHeight: 1_000, proposedOffset: 450) == .finish(.exhausted))
        viewport.restoration = restore
        viewport.isRestoring = true
        viewport.restoreOffset = 400
        viewport.finishRestoration(.exhausted, now: 0.5)
        #expect(viewport.preserveBookmarkUntilUserAction && !viewport.isRestoring && viewport.restoreOffset == nil)
        #expect(bookmark.position.entryID == "message:reading" && bookmark.position.offset == 400)
        viewport.clearGeometry()
        #expect(!viewport.preserveBookmarkUntilUserAction && viewport.restoration == nil)
        #expect(!bookmark.position.followsLatest && bookmark.position.distanceFromEntry == 8)
    }

    @Test func restorationStopsOnArrivalGenerationChangeNavigationOrDeadline() {
        let revision = UUID()
        let atEnd = CompanionScrollMetrics(offset: 500, contentHeight: 1_000, containerHeight: 500)
        var arrived = CompanionReadingRestoration(revision: revision, startedAt: 0)
        #expect(arrived.next(now: 0, revision: revision, followsLatest: false, metrics: atEnd,
                             frameContentHeight: 1_000, proposedOffset: 900) == .finish(.arrived),
                "An entry beyond the new bottom is restored to the clamped destination")
        var changed = CompanionReadingRestoration(revision: revision, startedAt: 0)
        #expect(changed.next(now: 0, revision: UUID(), followsLatest: false, metrics: nil,
                             frameContentHeight: nil, proposedOffset: nil) == .finish(.generation))
        #expect(changed.next(now: 0, revision: revision, followsLatest: true, metrics: nil,
                             frameContentHeight: nil, proposedOffset: nil) == .finish(.navigation))
        #expect(changed.next(now: CompanionReadingRestoration.maximumDuration, revision: revision,
                             followsLatest: false, metrics: nil, frameContentHeight: nil,
                             proposedOffset: nil) == .wait,
                "Pre-layout waiting uses maximumLayoutWait before the post-layout delivery budget starts")
        #expect(changed.next(now: CompanionReadingRestoration.maximumLayoutWait, revision: revision,
                             followsLatest: false, metrics: nil, frameContentHeight: nil,
                             proposedOffset: nil) == .finish(.exhausted))
        changed.outcome = .touch
        #expect(changed.next(now: 0, revision: revision, followsLatest: false, metrics: atEnd,
                             frameContentHeight: 1_000, proposedOffset: 400) == .finish(.touch))
    }

    /// #1208: pre-layout waiting is bounded by `maximumLayoutWait`; the 2 s `maximumDuration`
    /// delivery window starts when layout is first ready, and pre-layout touch cancels without jumping.
    @Test func delayedLayoutUsesPreLayoutCeilingAndStartsDeliveryWindowOnReadiness() {
        let revision = UUID()
        let metrics = CompanionScrollMetrics(offset: 0, contentHeight: 6_000, containerHeight: 700)
        // (a) Layout ready at 2.9 s -> attempt 1 fires and restores.
        var delayed = CompanionReadingRestoration(revision: revision, startedAt: 0)
        #expect(delayed.next(now: 2.5, revision: revision, followsLatest: false,
                             metrics: metrics, frameContentHeight: 5_000, proposedOffset: 1_200) == .wait)
        #expect(delayed.deliveryStartedAt == nil && delayed.attempts == 0)
        #expect(delayed.next(now: 2.9, revision: revision, followsLatest: false,
                             metrics: metrics, frameContentHeight: 6_000, proposedOffset: 1_200) == .scroll(1_200))
        #expect(delayed.deliveryStartedAt == 2.9 && delayed.attempts == 1)
        let arrived = CompanionScrollMetrics(offset: 1_200, contentHeight: 6_000, containerHeight: 700)
        #expect(delayed.next(now: 3.0, revision: revision, followsLatest: false,
                             metrics: arrived, frameContentHeight: 6_000, proposedOffset: 1_200) == .finish(.arrived))
        // (b) Layout never ready -> exhausts at maximumLayoutWait.
        var neverReady = CompanionReadingRestoration(revision: revision, startedAt: 0)
        #expect(neverReady.next(now: CompanionReadingRestoration.maximumLayoutWait - 0.01, revision: revision,
                                followsLatest: false, metrics: nil, frameContentHeight: nil, proposedOffset: nil) == .wait)
        #expect(neverReady.next(now: CompanionReadingRestoration.maximumLayoutWait, revision: revision,
                                followsLatest: false, metrics: nil, frameContentHeight: nil, proposedOffset: nil) == .finish(.exhausted))
        #expect(neverReady.attempts == 0)
        // (c) Touch before layout is ready -> .touch with no later jump.
        var touched = CompanionReadingRestoration(revision: revision, startedAt: 0)
        #expect(touched.next(now: 0.2, revision: revision, followsLatest: false,
                             metrics: nil, frameContentHeight: nil, proposedOffset: nil) == .wait)
        touched.outcome = .touch
        #expect(touched.next(now: 2.9, revision: revision, followsLatest: false,
                             metrics: metrics, frameContentHeight: 6_000, proposedOffset: 1_200) == .finish(.touch))
        #expect(touched.attempts == 0)
        // (d) Layout ready at 2.9 s, then 2 s delivery budget exhausts at 2.9 + maximumDuration.
        var stalledDelivery = CompanionReadingRestoration(revision: revision, startedAt: 0)
        #expect(stalledDelivery.next(now: 2.9, revision: revision, followsLatest: false,
                                     metrics: metrics, frameContentHeight: 6_000, proposedOffset: 1_200) == .scroll(1_200))
        #expect(stalledDelivery.next(now: 2.9 + CompanionReadingRestoration.maximumDuration - 0.01, revision: revision,
                                     followsLatest: false, metrics: metrics, frameContentHeight: 6_000,
                                     proposedOffset: 1_200) == .scroll(1_200))
        #expect(stalledDelivery.next(now: 2.9 + CompanionReadingRestoration.maximumDuration, revision: revision,
                                     followsLatest: false, metrics: metrics, frameContentHeight: 6_000,
                                     proposedOffset: 1_200) == .finish(.exhausted))
    }

    @Test @MainActor func bookmarkOwnsOneViewportWhileGeometryResetsOnUnmount() {
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionPreviewService.target
        let bookmark = store.readingBookmark(for: target)
        let viewport = bookmark.viewport
        bookmark.position = .init(followsLatest: false, entryID: "message:anchor", distanceFromEntry: 8, offset: 400, shownEntries: 300)
        for _ in 0..<20 { #expect(store.readingBookmark(for: target).viewport === viewport) }
        viewport.frames = ["message:anchor": 392...500]
        viewport.hasInitialized = true
        viewport.nativeMetrics = .init(offset: 400, contentHeight: 1_000, containerHeight: 500)
        viewport.metrics = .init(offset: 400, contentHeight: 1_000, containerHeight: 500)
        viewport.clearGeometry()
        #expect(viewport.frames.isEmpty && viewport.metrics == nil && !viewport.hasInitialized)
        #expect(viewport.nativeMetrics == nil)
        #expect(bookmark.position.entryID == "message:anchor" && bookmark.position.offset == 400)
        #expect(bookmark.position.shownEntries == 300 && !bookmark.position.followsLatest)
    }
    @Test func swiftUIAvailableViewportDoesNotCountComposerAndKeyboardInsetsTwice() {
        let bottom = CompanionScrollMetrics(offset: 500, contentHeight: 1_000, availableHeight: 500, topInset: 0, bottomInset: 166)
        #expect(bottom.maximumOffset == 500 && bottom.isAtTrueBottom)
        #expect(!CompanionReadingPosition(followsLatest: false).showsLatestButton(bottom))
        let keyboard = CompanionScrollMetrics(offset: 800, contentHeight: 1_000, availableHeight: 200, topInset: 0, bottomInset: 466)
        #expect(keyboard.isAtTrueBottom)
    }
    @Test func slowUpwardGestureAccumulatesFractionalSamples() {
        var gesture = CompanionReadingGesture()
        gesture.begin(at: 500)
        let first = gesture.movedUp(to: 499.6)
        let second = gesture.movedUp(to: 499.2)
        let third = gesture.movedUp(to: 498.8)
        #expect(!first && !second && third)
        gesture.end()
        gesture.begin(at: 500)
        let down = gesture.movedUp(to: 510)
        let reversed = gesture.movedUp(to: 508.5)
        #expect(!down && reversed, "Changing direction is measured from the gesture's highest offset")
    }
    @Test func firstPanDeltaSurvivesBothGeometryAndPhaseDeliveryOrders() {
        let before = CompanionScrollMetrics(offset: 500, contentHeight: 1_000, containerHeight: 500)
        let current = CompanionScrollMetrics(offset: 497, contentHeight: 1_000, containerHeight: 500)
        for last in [before, current] {
            var gesture = CompanionReadingGesture()
            gesture.begin(at: current, last: last, beforeLast: before)
            let paused = gesture.movedUp(to: 497)
            #expect(paused)
        }
        var keyboard = current; keyboard.containerHeight = 300
        var gesture = CompanionReadingGesture()
        gesture.begin(at: keyboard, last: before, beforeLast: nil)
        let paused = gesture.movedUp(to: 497)
        #expect(!paused, "A layout change is not itself an upward gesture")
    }
    @Test func nativeScrollToTopRecognizesTheFinalSubpixelAnimationStep() {
        let old = CompanionScrollMetrics(offset: -99.2, contentHeight: 5_000, containerHeight: 500, topInset: 100)
        let top = CompanionScrollMetrics(offset: -100, contentHeight: 5_000, containerHeight: 500, topInset: 100)
        #expect(top.didScrollUp(from: old))
        var keyboard = top; keyboard.containerHeight = 300
        #expect(!keyboard.didScrollUp(from: old))
        var initialLayout = old; initialLayout.contentHeight = 0
        #expect(!top.didScrollUp(from: initialLayout))
    }
    @Test func nativeUpwardScrollPausesBeforeReachingTopIncludingDuringGrowth() {
        let bottom = CompanionScrollMetrics(offset: 4_500, contentHeight: 5_000, containerHeight: 500)
        for height in [5_000.0, 5_100, 8_000] {
            let underway = CompanionScrollMetrics(offset: 4_400, contentHeight: height, containerHeight: 500)
            #expect(underway.didScrollUp(from: bottom))
            #expect(underway.normalizedOffset > 1, "Do not wait for the end of the native animation")
        }
    }
    @Test func streamedLayoutRollbackDoesNotPauseButANativeJumpStillDoes() {
        // Recorded iPad stream-on startup: publish the new bottom, briefly
        // restore the preceding offset, then settle at the new bottom again.
        let before = CompanionScrollMetrics(offset: 812.5, contentHeight: 1_680.5, containerHeight: 868)
        let bottom = CompanionScrollMetrics(offset: 831.5, contentHeight: 1_699.5, containerHeight: 868)
        var rollback = bottom; rollback.offset = before.offset
        #expect(!rollback.didScrollUp(from: bottom, beforeLast: before))
        var underway = bottom; underway.offset = 730
        #expect(underway.didScrollUp(from: bottom, beforeLast: before))
        var largeGrowth = bottom; largeGrowth.contentHeight = 5_000; largeGrowth.offset = 4_132
        var largeJump = largeGrowth; largeJump.offset -= 400
        #expect(largeJump.didScrollUp(from: largeGrowth, beforeLast: before), "Growth must not hide a genuine first native step")
    }
    @Test(arguments: [
        CompanionScrollMetrics(offset: 3_118.67, contentHeight: 3_372, containerHeight: 421.67, topInset: 8, bottomInset: 168.33),
        CompanionScrollMetrics(offset: 3_118.67, contentHeight: 3_372, containerHeight: 732.67, topInset: 28, bottomInset: 168.33),
        CompanionScrollMetrics(offset: 3_118.67, contentHeight: 3_372, containerHeight: 732.67, topInset: 8, bottomInset: 479.33)
    ]) func deferredViewportOrInsetRollbackIsNotUserIntent(pinned: CompanionScrollMetrics) {
        // First case is main's recorded 311pt keyboard adjustment, rounded to hundredths.
        let before = CompanionScrollMetrics(offset: 2_807.67, contentHeight: 3_372, containerHeight: 732.67,
                                            topInset: 8, bottomInset: 168.33)
        var rollback = pinned
        rollback.offset = before.normalizedOffset - rollback.topInset
        #expect(!rollback.didScrollUp(from: pinned, beforeLast: before))
        var nativeJump = rollback
        nativeJump.offset -= 100
        #expect(nativeJump.didScrollUp(from: pinned, beforeLast: before),
                "A different upward move is not explained by that layout rollback")
        #expect(rollback.didScrollUp(from: pinned, beforeLast: pinned),
                "Once dimensions are stable, the same movement still recognizes non-pan user scrolling")
        #expect(rollback.didScrollUp(from: pinned, beforeLast: pinned, currentViewport: rollback),
                "Stable UIKit geometry must preserve non-pan intent, not disable the fallback")
        #expect(!rollback.didScrollUp(from: pinned, beforeLast: pinned, currentViewport: before),
                "A duplicate pinned sample cannot erase UIKit's concurrent layout change")
    }
    @Test func followingRepinsAnOffsetOnlyRollbackAfterRotation() {
        // #1412: the reflowed rows are already 12,565 pt tall when the viewport shrinks.
        let portrait = CompanionScrollMetrics(offset: 11_863.33, contentHeight: 12_565,
                                              containerHeight: 932, bottomInset: 230.33)
        var landscape = portrait
        landscape.containerHeight = 396
        landscape.offset = landscape.maximumOffset
        #expect(portrait.isAtTrueBottom && landscape.isAtTrueBottom)
        #expect(abs(landscape.maximumOffset - 12_399.33) < 0.01)

        // The resize writer already saw the correct bottom and finished. Only the
        // offset changes in this sample, so no later layout is needed to recover.
        var rollback = landscape
        rollback.offset = portrait.offset
        #expect(abs(landscape.maximumOffset - rollback.normalizedOffset - 536) < 0.01)
        let scrolledUp = rollback.didScrollUp(from: landscape, beforeLast: portrait)
        #expect(!scrolledUp)
        #expect(rollback.needsBottomPin(after: landscape, scrolledUp: scrolledUp))
        #expect(!rollback.needsBottomPin(after: rollback, scrolledUp: false))
        #expect(!landscape.needsBottomPin(after: rollback, scrolledUp: false))

        // With no preceding resize, the identical upward motion is user intent.
        let nativeUp = rollback.didScrollUp(from: landscape, beforeLast: landscape)
        #expect(nativeUp)
        #expect(!rollback.needsBottomPin(after: landscape, scrolledUp: nativeUp))
    }

    @Test func layoutChangesAndFollowingAStreamAreNotUpwardScrolling() {
        let bottom = CompanionScrollMetrics(offset: 4_500, contentHeight: 5_000, containerHeight: 500)
        let up = CompanionScrollMetrics(offset: 4_400, contentHeight: 5_000, containerHeight: 500)
        var keyboard = up; keyboard.containerHeight = 300
        var topInset = up; topInset.topInset = 20
        var bottomInset = up; bottomInset.bottomInset = 200
        var shrink = up; shrink.contentHeight = 4_900
        let unchanged = bottom
        let waitingForLayout = CompanionScrollMetrics(offset: 4_500, contentHeight: 5_100, containerHeight: 500)
        let following = CompanionScrollMetrics(offset: 4_600, contentHeight: 5_100, containerHeight: 500)
        for metrics in [keyboard, topInset, bottomInset, shrink, unchanged, waitingForLayout, following] {
            #expect(!metrics.didScrollUp(from: bottom))
        }
    }
    @Test func latestIndicatorStaysHiddenWhenDragOrKeyboardLeavesUsAtBottom() {
        // A drag pauses following before geometry changes. The indicator must use actual geometry too.
        let bookmark = CompanionReadingPosition(followsLatest: false)
        let bottom = CompanionScrollMetrics(offset: 540, contentHeight: 1_000, containerHeight: 500, bottomInset: 40)
        #expect(!bookmark.showsLatestButton(bottom))
    }
    @Test func latestIndicatorStaysHiddenWhileFollowingEvenAwayFromBottom() {
        let above = CompanionScrollMetrics(offset: 0, contentHeight: 1_000, containerHeight: 500)
        #expect(!CompanionReadingPosition(followsLatest: true).showsLatestButton(above))
        #expect(CompanionReadingPosition(followsLatest: false).showsLatestButton(above))
    }
    @Test func latestTracksKeyboardAndSafeArea() {
        #expect(CompanionScrollMetrics(offset: 540, contentHeight: 1_000, containerHeight: 500, bottomInset: 40).isAtLatest)
        #expect(!CompanionScrollMetrics(offset: 100, contentHeight: 1_000, containerHeight: 500, bottomInset: 40).isAtLatest)
        #expect(CompanionScrollMetrics(offset: 840, contentHeight: 1_000, containerHeight: 200, bottomInset: 40).isAtLatest)
    }
    @Test func bookmarkSurvivesPrependAndResizeAboveVisibleEntry() {
        var bookmark = CompanionReadingPosition(followsLatest: false)
        bookmark.capture(offset: 110, frames: ["a": 0...100, "b": 100...200, "c": 200...300])
        #expect(bookmark.entryID == "b")
        #expect(bookmark.restoredOffset(frames: ["b": 500...600]) == 510)
        #expect(bookmark.restoredOffset(frames: [:]) == 110)
    }
    @Test func incomingRowsAndStreamingSlicesCannotEvictTheReadingAnchor() {
        let rows = (1...200).map { CompanionTimelineRow.item(.message(.init(id: "m\($0)", role: .assistant, text: "Reply \($0)"))) }
        let pinned = CompanionTimelineWindow(rows: rows, limit: 10, retaining: "message:m150:slice:0")
        // Short replies use the timeline row id as their first slice id.
        let anchorID = CompanionTimelineEntry.entries(for: [rows[149]])[0].id
        let window = CompanionTimelineWindow(rows: rows, limit: 10, retaining: anchorID)
        #expect(window.entries.contains { $0.id == anchorID })
        #expect(window.entries.count >= 51)
        #expect(pinned.hiddenCount == 190, "An absent bookmark must not prepare hidden history")
    }
    @Test func bounceTinyScrollAndKeyboardRecomputeActualBottom() {
        for offset in [540.0, 545, 539, 525] {
            let metrics = CompanionScrollMetrics(offset: offset, contentHeight: 1_000, containerHeight: 500, bottomInset: 40)
            #expect(metrics.isAtLatest)
            #expect(CompanionReadingPosition(followsLatest: false).showsLatestButton(metrics) == !metrics.isAtTrueBottom)
        }
        #expect(!CompanionScrollMetrics(offset: 523, contentHeight: 1_000, containerHeight: 500, bottomInset: 40).isAtLatest)
        #expect(CompanionScrollMetrics(offset: -100, contentHeight: 200, containerHeight: 800, topInset: 100, bottomInset: 50).isAtLatest)
    }
    @Test func aReplyIsAQuestionOrAVisibleAnswerFromTheMainAgent() {
        func hasReply(_ item: CompanionTimelineItem, budget: Int? = nil) -> Bool {
            let rows: [CompanionTimelineRow] = [.item(.message(.init(id: "user", role: .user, text: "Hello"))), .item(item)]
            return CompanionTimelineEntry.hasReply(in: budget.map { CompanionTimelineEntry.entries(for: rows, budget: $0) }
                ?? CompanionTimelineEntry.entries(for: rows))
        }
        func reply(_ text: String) -> CompanionTimelineItem { .message(.init(id: "reply", role: .assistant, text: text)) }
        #expect(!CompanionTimelineEntry.hasReply(in: []))
        #expect(hasReply(.question(.init(id: "q", prompts: []))))
        #expect(hasReply(reply("Done")) && hasReply(reply("\n\n  .")) && hasReply(reply("TASK_RESULT:abc done")))
        #expect(hasReply(reply(String(repeating: "Reply.\n\n", count: 200)), budget: 100), "A long reply is split into slices")
        for blank in ["", " \n\t\u{A0}\u{2003}", "TASK_RESULT:abc  \n"] { #expect(!hasReply(reply(blank))) }
        #expect(!hasReply(.message(.init(id: "system", role: .system, text: "Thinking"))))
        #expect(!hasReply(.message(.init(id: "helper", role: .user, text: "[FROM:Builder] Hi", source: "mcp"))))
    }
}

private final class ReadingFollowInvalidations: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func record() { lock.lock(); defer { lock.unlock() }; count += 1 }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

@MainActor struct CompanionReadingFollowObservationTests {
    @Test func onlySemanticFollowFlipsInvalidateObserversAcrossRealMutationPaths() {
        let bookmark = CompanionReadingBookmark()
        let invalidations = ReadingFollowInvalidations()
        func observe() {
            withObservationTracking { _ = bookmark.followsLatest } onChange: { invalidations.record() }
        }
        observe()
        for pixel in 0..<100 {
            bookmark.position.offset = Double(pixel)
            bookmark.position.entryID = "message:\(pixel)"
            bookmark.position.distanceFromEntry = Double(pixel) / 2
            bookmark.position.capture(offset: Double(pixel), frames: ["message:anchor": 0...200])
        }
        bookmark.position = .init(followsLatest: true, entryID: "replacement", offset: 400)
        bookmark.hasMounted = true
        bookmark.viewport.frames = ["message:anchor": 0...200]
        bookmark.viewport.metrics = .init(offset: 0, contentHeight: 2_000, containerHeight: 500)
        bookmark.viewport.nativeMetrics = .init(offset: 0, contentHeight: 2_000, containerHeight: 300, bottomInset: 200)
        bookmark.viewport.clearGeometry()
        #expect(bookmark.followsLatest && invalidations.value == 0,
                "Pixel, capture, replacement and keyboard/layout geometry are not follow-mode transitions")
        bookmark.position.followsLatest = false
        #expect(!bookmark.followsLatest && invalidations.value == 1)
        observe()
        bookmark.position.offset = 800
        bookmark.position.capture(offset: 800, frames: ["message:older": 750...900])
        bookmark.position = .init(followsLatest: false, entryID: "same-mode", offset: 900)
        bookmark.viewport.metrics = .init(offset: 1_500, contentHeight: 2_000, containerHeight: 500)
        #expect(!bookmark.followsLatest && invalidations.value == 1,
                "Even geometric at-bottom cannot change an explicitly paused follow mode")
        bookmark.position = .init(followsLatest: true)
        #expect(bookmark.followsLatest && invalidations.value == 2)
    }
}
