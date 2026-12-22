import XCTest
import SwiftUI
import UIKit
import ClubhouseTransport
@testable import ClubhouseGo

/// Hosted reading-frame sink delivery and position generations for the settled transcript (Refs #1313).
@MainActor final class CompanionSettledHostFrameSinkTests: CompanionSettledHostTestCase {
    func testLayoutFrameSinkCommitPendingConsumesStaleSignalAndNotifiesOnSubsequentLayout() async throws {
        let sink = CompanionLayoutFrameSink()
        let signal = CompanionLayoutFrameSignal()
        let viewport = CompanionReadingViewport()
        let visibility = CompanionTranscriptViewportVisibility()
        viewport.metrics = CompanionScrollMetrics(offset: 0, contentHeight: 600, containerHeight: 400, topInset: 0, bottomInset: 0)
        sink.bind(viewport: viewport, signal: signal, visibility: visibility)
        sink.shouldNotifySignal = true

        // Layout #1 defers frames and queues an async post-layout signal.
        sink.updateSettled(localFrames: ["m-1": 0...100, "m-2": 110...210])
        sink.updateRoot(topPadding: 24, settledOriginY: 0, tailOriginY: nil, contentHeight: 220)
        XCTAssertTrue(viewport.frames.isEmpty, "Deferred layout frames must wait until commit")
        XCTAssertEqual(signal.revision, 0)

        // Synchronous caller consumes pending frames before the queued task runs.
        sink.commitPending(to: viewport)
        XCTAssertEqual(viewport.frames["m-1"], 24...124)
        XCTAssertEqual(viewport.frameContentHeight, 244)

        // When the stale queued task wakes, it must still update viewport visibility without bumping signal.
        await Task.yield()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(signal.revision, 0,
                       "A stale post-layout wake after synchronous commitPending must not bump frameSignal")
        XCTAssertTrue(visibility.isVisible("m-1"),
                      "Viewport visibility must still refresh even when the stale signal bump is suppressed")

        // A newer layout after commitPending must still schedule and notify normally.
        sink.updateSettled(localFrames: ["m-1": 0...100, "m-2": 110...260])
        sink.updateRoot(topPadding: 24, settledOriginY: 0, tailOriginY: nil, contentHeight: 270)
        await Task.yield()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(signal.revision, 1, "A newer layout after commitPending must notify frameSignal")
        sink.commitPending(to: viewport)
        XCTAssertEqual(viewport.frameContentHeight, 294)

        // Flipping shouldNotifySignal from false -> true after a visibility-only tail update must not
        // spuriously bump signal when the async visibility task wakes.
        sink.shouldNotifySignal = false
        sink.updateTail(localFrames: ["t-1": 0...40])
        sink.updateRoot(topPadding: 24, settledOriginY: 0, tailOriginY: 270, contentHeight: 310)
        sink.shouldNotifySignal = true
        await Task.yield()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(signal.revision, 1,
                       "Flipping shouldNotifySignal after a visibility-only recompute must not bump frameSignal")
    }

    func testSynchronousJumpAfterPendingLayoutDoesNotTriggerSpuriousScrollToOrDuplicateSave() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))
        let items: [CompanionTimelineItem] = (0..<30).map { index in
            .message(.init(
                id: "jump-race-\(index)",
                role: index.isMultiple(of: 2) ? .user : .assistant,
                text: "Jump race message \(index) with enough text to wrap across multiple lines when width changes."
            ))
        }
        store.apply(.timeline(target, items: items, sequence: 50_000, reset: true, sessionID: "jump-race"))

        let bookmark = store.readingBookmark(for: target)
        bookmark.position = CompanionReadingPosition(followsLatest: false, entryID: "message:jump-race-2", offset: 0, shownEntries: 300)
        bookmark.hasMounted = true

        var triggerStopJump: ((String?, Bool) -> Void)?
        let oldStopJump = CompanionReadingRestoreProbe.stopJumpController
        let oldDeliver = CompanionReadingRestoreProbe.deliver
        let oldOpening = CompanionReadingOpeningProbe.record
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
            CompanionReadingRestoreProbe.deliver = oldDeliver
            CompanionReadingOpeningProbe.record = oldOpening
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        let arrived = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.restoration?.outcome == .arrived
                && triggerStopJump != nil
                && bookmark.viewport.frames["message:jump-race-10"] != nil
        }
        XCTAssertTrue(arrived, "Paused transcript must arrive before jump race check")
        try await pump(window, cycles: 6)
        let jumpHandler = try XCTUnwrap(triggerStopJump)
        let initialWidthFrame = try XCTUnwrap(bookmark.viewport.frames["message:jump-race-10"])

        var spuriousDeliveries = 0
        var frameEventsAfterJump = 0
        CompanionReadingRestoreProbe.deliver = { _, attempt, _, _ in
            if attempt == 0 { spuriousDeliveries += 1 }
            return true
        }
        CompanionReadingOpeningProbe.record = { sample in
            if sample.target == target && sample.phase == .frames { frameEventsAfterJump += 1 }
        }

        // Trigger a real settled layout pass (narrowing width so row heights grow), then synchronously
        // invoke `jump(to:)` on the same MainActor turn before any async fallback task wakes.
        // (`onScrollGeometryChange` may already consume synchronously during `window.layoutIfNeeded()`;
        // after `jumpHandler`, no stale post-layout task may re-fire `handleReadingFramesUpdated`.)
        window.frame = CGRect(x: 0, y: 0, width: 320, height: 852)
        window.layoutIfNeeded()
        frameEventsAfterJump = 0
        spuriousDeliveries = 0
        jumpHandler("message:jump-race-10", true)

        // Let the queued post-layout task wake without triggering another layout change.
        await Task.yield()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(spuriousDeliveries, 0,
                       "Consuming pending frames in jump(to:) must suppress any stale handleReadingFramesUpdated scrollTo")
        XCTAssertEqual(frameEventsAfterJump, 0,
                       "Stale queued post-layout task must not re-fire handleReadingFramesUpdated after jump consumed pending frames")
        XCTAssertEqual(bookmark.position.entryID, "message:jump-race-10")
        let narrowedFrame = try XCTUnwrap(bookmark.viewport.frames["message:jump-race-10"])
        XCTAssertNotEqual(narrowedFrame, initialWidthFrame,
                          "Synchronous jump must commit the fresh narrowed frames immediately")

        // A newer layout pass after the jump must still notify handleReadingFramesUpdated normally.
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.layoutIfNeeded()
        let notifiedAfterLaterLayout = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return frameEventsAfterJump >= 1
        }
        XCTAssertTrue(notifiedAfterLaterLayout,
                      "A subsequent layout change after synchronous jump must still notify handleReadingFramesUpdated")
    }

    func testEmitThenSynchronousConsumeBeforeOnChangeDeliverySkipsHandlerSaveAndScroll() async throws {
        // 1. Unit contract on CompanionLayoutFrameSink: after the queued task bumps signal.revision,
        // a synchronous consumer claims the unhandled update bit so the later handler call gets false.
        let sink = CompanionLayoutFrameSink()
        let signal = CompanionLayoutFrameSignal()
        let viewport = CompanionReadingViewport()
        let visibility = CompanionTranscriptViewportVisibility()
        viewport.metrics = CompanionScrollMetrics(offset: 0, contentHeight: 600, containerHeight: 400, topInset: 0, bottomInset: 0)
        sink.bind(viewport: viewport, signal: signal, visibility: visibility)
        sink.shouldNotifySignal = true

        sink.updateSettled(localFrames: ["m-1": 0...100])
        sink.updateRoot(topPadding: 24, settledOriginY: 0, tailOriginY: nil, contentHeight: 100)
        await Task.yield()
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertEqual(signal.revision, 1, "Queued wake must emit frameSignal revision")

        let firstClaim = sink.commitPending(to: viewport)
        XCTAssertTrue(firstClaim, "Synchronous consumer before .onChange delivery must claim the unhandled layout update")
        XCTAssertEqual(viewport.frames["m-1"], 24...124)

        let secondClaim = sink.commitPending(to: viewport)
        XCTAssertFalse(secondClaim, "Late .onChange handler delivery after synchronous consume must not claim the already-handled update")

        // 2. Mounted view contract: emit (queued task bumps signal) -> synchronous jump consumes BEFORE
        // SwiftUI delivers .onChange -> .onChange delivery must not trigger save or scrollTo.
        let store = CompanionStore(service: CompanionPreviewService())
        let target = CompanionPreviewService.target
        store.apply(.hosts(CompanionPreviewService.hosts(now: .now)))
        await store.load(target)
        let agent = try XCTUnwrap(store.agent(for: target))
        let items: [CompanionTimelineItem] = (0..<30).map { index in
            .message(.init(
                id: "emit-consume-\(index)",
                role: index.isMultiple(of: 2) ? .user : .assistant,
                text: "Emit-then-consume message \(index) with enough text to wrap across multiple lines when width narrows."
            ))
        }
        store.apply(.timeline(target, items: items, sequence: 51_000, reset: true, sessionID: "emit-consume"))

        let bookmark = store.readingBookmark(for: target)
        bookmark.position = CompanionReadingPosition(followsLatest: false, entryID: "message:emit-consume-2", offset: 0, shownEntries: 300)
        bookmark.hasMounted = true

        var boundSink: CompanionLayoutFrameSink?
        let oldBind = CompanionSettledEnvironmentProbe.onFrameSinkBind
        CompanionSettledEnvironmentProbe.onFrameSinkBind = { sink, _ in boundSink = sink }
        var triggerStopJump: ((String?, Bool) -> Void)?
        let oldStopJump = CompanionReadingRestoreProbe.stopJumpController
        let oldDeliver = CompanionReadingRestoreProbe.deliver
        let oldOpening = CompanionReadingOpeningProbe.record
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
            CompanionSettledEnvironmentProbe.onFrameSinkBind = oldBind
            CompanionReadingRestoreProbe.stopJumpController = oldStopJump
            CompanionReadingRestoreProbe.deliver = oldDeliver
            CompanionReadingOpeningProbe.record = oldOpening
            window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop()
        }

        let arrived = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.restoration?.outcome == .arrived
                && triggerStopJump != nil
                && boundSink != nil
                && bookmark.viewport.frames["message:emit-consume-10"] != nil
        }
        XCTAssertTrue(arrived)
        try await pump(window, cycles: 6)
        let jumpHandler = try XCTUnwrap(triggerStopJump)
        let mountedSink = try XCTUnwrap(boundSink)

        var spuriousDeliveries = 0
        var frameEventsAfterJump = 0
        var savedFromFramesHandler = 0
        var lastOpeningPhase: CompanionReadingOpeningProbe.Phase?
        var signalBumps = 0
        var jumpedInsideEmitHook = false
        let oldSignalBump = CompanionSettledEnvironmentProbe.onFrameSignalBump
        defer { CompanionSettledEnvironmentProbe.onFrameSignalBump = oldSignalBump }
        CompanionSettledEnvironmentProbe.onFrameSignalBump = { _ in
            signalBumps += 1
            guard !jumpedInsideEmitHook else { return }
            jumpedInsideEmitHook = true
            XCTAssertEqual(frameEventsAfterJump, 0,
                           "Precondition: SwiftUI .onChange must not have delivered handleReadingFramesUpdated when frameSignal.revision emits")
            jumpHandler("message:emit-consume-10", true)
        }
        CompanionReadingRestoreProbe.deliver = { _, attempt, _, _ in
            if attempt == 0 { spuriousDeliveries += 1 }
            return true
        }
        CompanionReadingOpeningProbe.record = { sample in
            guard sample.target == target else { return }
            if sample.phase == .frames { frameEventsAfterJump += 1 }
            if sample.phase == .saved && lastOpeningPhase == .frames { savedFromFramesHandler += 1 }
            lastOpeningPhase = sample.phase
        }

        // Exercise the async `frameSignal` fallback path (row-frame shift without a ScrollGeometry change)
        // so `onScrollGeometryChange` does not consume it first. The synchronous jump runs directly inside
        // `onFrameSignalBump` (immediately after `frameSignal.revision &+= 1` and deterministically
        // before SwiftUI delivers `.onChange(of: frameSignal.revision)`).
        var shiftedLocal: [String: ClosedRange<Double>] = [:]
        for (id, range) in bookmark.viewport.frames {
            shiftedLocal[id] = max(0, range.lowerBound - 24 + 2)...max(0, range.upperBound - 24 + 2)
        }
        mountedSink.updateSettled(localFrames: shiftedLocal)
        let emitted = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(2)) {
            signalBumps > 0 && jumpedInsideEmitHook
        }
        XCTAssertTrue(emitted, "Precondition: frameSignal.revision must emit and trigger the synchronous jump inside the emit hook")
        // Flush SwiftUI so the already-emitted .onChange(of: frameSignal.revision) delivers now.
        window.layoutIfNeeded()
        try await pump(window, cycles: 5)

        XCTAssertEqual(spuriousDeliveries, 0,
                       "Late .onChange delivery after emit -> synchronous consume must not fire handleReadingFramesUpdated scrollTo")
        XCTAssertEqual(frameEventsAfterJump, 0,
                       "Late .onChange delivery after emit -> synchronous consume must skip handleReadingFramesUpdated")
        XCTAssertEqual(savedFromFramesHandler, 0,
                       "Late .onChange delivery after emit -> synchronous consume must not save from handleReadingFramesUpdated")
    }

    func testConsumeThenNewLayoutBeforeOldQueuedTaskRunsDeliversExactlyOneNotificationWithLatestFrames() async throws {
        let sink = CompanionLayoutFrameSink()
        let signal = CompanionLayoutFrameSignal()
        let viewport = CompanionReadingViewport()
        let visibility = CompanionTranscriptViewportVisibility()
        viewport.metrics = CompanionScrollMetrics(offset: 0, contentHeight: 600, containerHeight: 400, topInset: 0, bottomInset: 0)
        sink.bind(viewport: viewport, signal: signal, visibility: visibility)
        sink.shouldNotifySignal = true

        // Layout #1 queues Task #1.
        sink.updateSettled(localFrames: ["m-1": 0...100])
        sink.updateRoot(topPadding: 24, settledOriginY: 0, tailOriginY: nil, contentHeight: 100)
        XCTAssertEqual(signal.revision, 0)

        // Synchronous consume claims Layout #1 BEFORE Task #1 wakes.
        XCTAssertTrue(sink.commitPending(to: viewport))
        XCTAssertEqual(viewport.frameContentHeight, 124)

        // New Layout #2 arrives BEFORE Task #1 wakes.
        sink.updateSettled(localFrames: ["m-1": 0...180])
        sink.updateRoot(topPadding: 24, settledOriginY: 0, tailOriginY: nil, contentHeight: 180)

        // Task #1 wakes and emits exactly one notification for the latest frames.
        await Task.yield()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(signal.revision, 1, "Consume -> new layout before old queued task must emit exactly one notification")
        XCTAssertTrue(sink.commitPending(to: viewport), "Handler must claim the new layout update")
        XCTAssertEqual(viewport.frames["m-1"], 24...204, "Handler must receive the latest frames")
        XCTAssertEqual(viewport.frameContentHeight, 204)

        await Task.yield()
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertEqual(signal.revision, 1, "No second notification may fire after the latest frames were claimed")
    }

    func testEmitThenNewLayoutBeforeDeliveryHandlesLatestFramesOnceWithoutLoss() async throws {
        let sink = CompanionLayoutFrameSink()
        let signal = CompanionLayoutFrameSignal()
        let viewport = CompanionReadingViewport()
        let visibility = CompanionTranscriptViewportVisibility()
        viewport.metrics = CompanionScrollMetrics(offset: 0, contentHeight: 600, containerHeight: 400, topInset: 0, bottomInset: 0)
        sink.bind(viewport: viewport, signal: signal, visibility: visibility)
        sink.shouldNotifySignal = true

        // Layout #1 emits revision 1.
        sink.updateSettled(localFrames: ["m-1": 0...100])
        sink.updateRoot(topPadding: 24, settledOriginY: 0, tailOriginY: nil, contentHeight: 100)
        await Task.yield()
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertEqual(signal.revision, 1)

        // Before delivery of revision 1, Layout #2 supersedes it with newer frames.
        sink.updateSettled(localFrames: ["m-1": 0...220])
        sink.updateRoot(topPadding: 24, settledOriginY: 0, tailOriginY: nil, contentHeight: 220)

        // Delivery of revision 1 handles Layout #2 (latest frames) once.
        XCTAssertTrue(sink.commitPending(to: viewport))
        XCTAssertEqual(viewport.frames["m-1"], 24...244, "Delivery must commit the latest superseded frames without loss")
        XCTAssertEqual(viewport.frameContentHeight, 244)

        // Layout #2's queued task wakes after the latest frames were already handled: no duplicate bump or claim.
        await Task.yield()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(signal.revision, 1, "Already-handled superseded layout must not emit a duplicate notification")
        XCTAssertFalse(sink.commitPending(to: viewport), "Latest frames must be handled only once")
    }

    func testDirectWrittenFramesWithSettledChangeStillReachHandler() async throws {
        let sink = CompanionLayoutFrameSink()
        let signal = CompanionLayoutFrameSignal()
        let viewport = CompanionReadingViewport()
        let visibility = CompanionTranscriptViewportVisibility()
        viewport.metrics = CompanionScrollMetrics(offset: 0, contentHeight: 600, containerHeight: 400, topInset: 0, bottomInset: 0)
        sink.bind(viewport: viewport, signal: signal, visibility: visibility)
        sink.shouldNotifySignal = false

        // Direct write with settledChanged == true leaves pendingFrames == nil, yet must still reach handler.
        sink.updateSettled(localFrames: ["m-1": 0...100])
        sink.updateRoot(topPadding: 24, settledOriginY: 0, tailOriginY: nil, contentHeight: 100)
        XCTAssertEqual(viewport.frames["m-1"], 24...124)
        XCTAssertEqual(viewport.frameContentHeight, 124)

        await Task.yield()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(signal.revision, 1, "Directly written frames with a settled change must still notify frameSignal")
        XCTAssertTrue(sink.commitPending(to: viewport),
                      "Handler must claim the direct-write settled change even though pendingFrames is nil")
        XCTAssertFalse(sink.commitPending(to: viewport), "Second claim after handler ran must return false")

        // A subsequent tail-only direct write (settledChanged == false) must not notify or mark unhandled.
        sink.updateTail(localFrames: ["t-1": 0...40])
        sink.updateRoot(topPadding: 24, settledOriginY: 0, tailOriginY: 100, contentHeight: 140)
        await Task.yield()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(signal.revision, 1, "Tail-only direct write must stay silent")
        XCTAssertFalse(sink.commitPending(to: viewport))
    }

    /// Regression for #1316 reopen stall (1a): if `frameSignal.revision` advances before SwiftUI's
    /// `.onChange(of: frameSignal.revision)` registers its initial value, `initial: true` must still
    /// commit the staged pending frames, while an empty/no-op initial mount must emit 0 `.saved` and
    /// 0 empty-frames `.frames` handler passes.
    func testFrameSignalBumpedBeforeOnChangeRegistersCommitsPendingFramesWithoutEmptyPass() async throws {
        // Part A: empty chat mount with `initial: true` must produce 0 `.saved` and 0 empty `.frames` passes.
        do {
            let store = CompanionStore(service: SettledHostMockService())
            let target = CompanionPreviewService.target
            let hosts = CompanionPreviewService.hosts(now: .now)
            store.apply(.hosts(hosts))
            await store.load(target)
            store.apply(.timeline(target, items: [], sequence: 1000, reset: true, sessionID: "empty-init"))
            let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

            var emptyFrameProbes = 0
            var savedProbes = 0
            let oldRecord = CompanionReadingOpeningProbe.record
            defer { CompanionReadingOpeningProbe.record = oldRecord }
            CompanionReadingOpeningProbe.record = { sample in
                guard sample.target == target else { return }
                if sample.phase == .frames { emptyFrameProbes += 1 }
                if sample.phase == .saved { savedProbes += 1 }
            }

            let (window, previous) = try makeKeyWindow()
            let host = UIHostingController(rootView: NavigationStack {
                CompanionConversationView(store: store, agent: agent)
            }.environment(\.scenePhase, .active))
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }
            try await pump(window, cycles: 8)
            XCTAssertEqual(emptyFrameProbes, 0, "Empty chat mount must not run a frames handler pass with empty frames")
            XCTAssertEqual(savedProbes, 0, "Initial mount with nothing pending must not cause an extra save")
        }

        // Part B: pre-bump `frameSignal.revision` (0 -> 1) inside `onFrameSinkBind` before `.onChange`
        // registers, while holding all future wakes; `initial: true` must still commit the staged frames.
        let service = NativeTopArchiveHeaderMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let oldBind = CompanionSettledEnvironmentProbe.onFrameSinkBind
        let oldDefer = CompanionSettledEnvironmentProbe.deferFrameSignalWake
        let oldRecord = CompanionReadingOpeningProbe.record
        defer {
            CompanionSettledEnvironmentProbe.onFrameSinkBind = oldBind
            CompanionSettledEnvironmentProbe.deferFrameSignalWake = oldDefer
            CompanionReadingOpeningProbe.record = oldRecord
        }
        var preBumped = false
        var framesHandlerRuns = 0
        CompanionSettledEnvironmentProbe.deferFrameSignalWake = { _ in true }
        CompanionReadingOpeningProbe.record = { sample in
            if sample.target == target && sample.phase == .frames {
                framesHandlerRuns += 1
            }
        }
        CompanionSettledEnvironmentProbe.onFrameSinkBind = { sink, signal in
            guard !preBumped else { return }
            preBumped = true
            sink.shouldNotifySignal = true
            sink.updateTail(localFrames: ["message:pre-bumped": 10...90])
            sink.updateRoot(topPadding: 24, settledOriginY: nil, tailOriginY: 0, contentHeight: 500)
            signal.bump()
        }

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

        let committed = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(3)) {
            window.layoutIfNeeded()
            return preBumped && framesHandlerRuns >= 1
        }
        XCTAssertTrue(committed, ".onChange(of: frameSignal.revision, initial: true) must commit pending frames even when revision bumped before registration")
    }

    /// Regression for #1316 reopen stall (2): even when every `frameSignal` wake is missed/dropped,
    /// `restoreReadingPosition` must claim pending frames on its 50 ms loop, restore a paused remount
    /// within a few frames (asserting `attempts` and elapsed duration), and keep total `.saved` count
    /// at 1 when the delayed signal wakes later.
    func testPausedRemountRecoversFromMissedFrameSignalWakeWithinMillisecondsAndWithoutDoubleSave() async throws {
        let service = NativeTopArchiveHeaderMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let (window, previous) = try makeKeyWindow()
        let container = UIViewController()
        window.rootViewController = container
        window.makeKeyAndVisible()
        var hosted: UIViewController?
        func mount() {
            let child = UIHostingController(rootView: NavigationStack {
                CompanionConversationView(store: store, agent: agent)
            }.environment(\.scenePhase, .active))
            container.addChild(child)
            child.view.frame = container.view.bounds
            child.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.view.addSubview(child.view)
            child.didMove(toParent: container)
            hosted = child
        }
        func unmount() {
            guard let child = hosted else { return }
            child.willMove(toParent: nil)
            child.view.removeFromSuperview()
            child.removeFromParent()
            hosted = nil
        }
        defer { unmount(); window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

        mount()
        let bookmark = store.readingBookmark(for: target)
        let firstReady = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized && bookmark.viewport.metrics?.isAtTrueBottom == true
        }
        XCTAssertTrue(firstReady)
        let entryID = "message:reading-100"
        let firstFrame = try XCTUnwrap(bookmark.viewport.frames[entryID])
        let seed = CompanionReadingPosition(followsLatest: false, entryID: entryID,
            distanceFromEntry: 8, offset: firstFrame.lowerBound + 8, shownEntries: bookmark.position.shownEntries)

        // Finish the preview fixture's live streaming tail (`message:reading-helper`) before remount,
        // matching `CompanionReadingOpeningTests.exactTopOpeningArrivesWithoutANumericCorrection`, so a
        // background deferred-Markdown snapshot (#959) does not emit an unrelated post-arrival re-save.
        let settledItems = store.conversation(for: target).items.map { item -> CompanionTimelineItem in
            guard case .message(var message) = item, message.isStreaming else { return item }
            message.isStreaming = false
            return .message(message)
        }
        store.apply(.timeline(target, items: settledItems, sequence: 100_000, reset: true,
                              sessionID: store.conversation(for: target).sessionID))
        try await pump(window, cycles: 5)

        unmount()
        try await pump(window, cycles: 3)

        var withheldReleases: [@MainActor () -> Void] = []
        var savedCount = 0
        let oldDefer = CompanionSettledEnvironmentProbe.deferFrameSignalWake
        let oldRecord = CompanionReadingOpeningProbe.record
        defer {
            CompanionSettledEnvironmentProbe.deferFrameSignalWake = oldDefer
            CompanionReadingOpeningProbe.record = oldRecord
        }
        CompanionSettledEnvironmentProbe.deferFrameSignalWake = { release in
            withheldReleases.append(release)
            return true
        }
        CompanionReadingOpeningProbe.record = { sample in
            if sample.target == target && sample.phase == .saved { savedCount += 1 }
        }

        bookmark.position = seed
        let startUptime = ProcessInfo.processInfo.systemUptime
        mount()
        let restored = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(2)) {
            window.layoutIfNeeded()
            guard bookmark.viewport.hasInitialized,
                  !bookmark.viewport.isRestoring,
                  bookmark.viewport.restoration?.outcome == .arrived,
                  let frame = bookmark.viewport.frames[entryID],
                  let metrics = bookmark.viewport.metrics else { return false }
            return abs((metrics.normalizedOffset - frame.lowerBound) - seed.distanceFromEntry) <= 1
        }
        let elapsedSeconds = ProcessInfo.processInfo.systemUptime - startUptime
        XCTAssertTrue(restored, "Paused remount must recover from missed frameSignal wakes via restoreReadingPosition instead of stalling until 8 s exhaustion")
        XCTAssertEqual(bookmark.viewport.restoration?.outcome, .arrived)
        XCTAssertLessThanOrEqual(bookmark.viewport.restoration?.attempts ?? 99, 2,
                                 "Recovery must converge in at most 2 restore attempts")
        XCTAssertLessThan(elapsedSeconds, 1.5,
                          "Recovery from a missed wake must complete well under 1.5 s (50 ms poll, not 8 s wait)")
        XCTAssertEqual(savedCount, 1, "Arrival must emit exactly one .saved sample")

        // Now release all withheld wakes: the claim bit must prevent any duplicate save or stray scroll.
        CompanionSettledEnvironmentProbe.deferFrameSignalWake = nil
        let releases = withheldReleases
        withheldReleases.removeAll()
        for release in releases { release() }
        try await pump(window, cycles: 8)
        XCTAssertEqual(savedCount, 1, "Late frameSignal wake after restoreReadingPosition claimed frames must not cause a duplicate save")
    }

    /// Regression for #1316 :376 snap-back: after paused restoration arrives at `seed` (46.33), if a
    /// newer `readingScrollPosition.scrollTo(y:)` command moves to +600 pt while a deferred frame
    /// signal for the unmoved entry is still pending, `handleReadingFramesUpdated` must NOT scroll
    /// the viewport back to the old 46.33 seed offset.
    func testLateFrameSignalAfterNewerPositionCommandWithUnmovedEntryDoesNotSnapBackToOldSeed() async throws {
        let service = NativeTopArchiveHeaderMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        var boundSink: CompanionLayoutFrameSink?
        let oldBind = CompanionSettledEnvironmentProbe.onFrameSinkBind
        CompanionSettledEnvironmentProbe.onFrameSinkBind = { sink, _ in boundSink = sink }
        var synchronizePosition: (@MainActor (Double) -> Void)?
        let oldPosController = CompanionReadingRestoreProbe.positionController
        let oldDefer = CompanionSettledEnvironmentProbe.deferFrameSignalWake
        CompanionReadingRestoreProbe.positionController = { incoming, move in
            if incoming == target { synchronizePosition = move }
        }
        defer {
            CompanionSettledEnvironmentProbe.onFrameSinkBind = oldBind
            CompanionReadingRestoreProbe.positionController = oldPosController
            CompanionSettledEnvironmentProbe.deferFrameSignalWake = oldDefer
        }

        let (window, previous) = try makeKeyWindow()
        let container = UIViewController()
        window.rootViewController = container
        window.makeKeyAndVisible()
        var hosted: UIViewController?
        func mount() {
            let child = UIHostingController(rootView: NavigationStack {
                CompanionConversationView(store: store, agent: agent)
            }.environment(\.scenePhase, .active))
            container.addChild(child)
            child.view.frame = container.view.bounds
            child.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.view.addSubview(child.view)
            child.didMove(toParent: container)
            hosted = child
        }
        func unmount() {
            guard let child = hosted else { return }
            child.willMove(toParent: nil)
            child.view.removeFromSuperview()
            child.removeFromParent()
            hosted = nil
        }
        defer { unmount(); window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

        mount()
        let bookmark = store.readingBookmark(for: target)
        let ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized && bookmark.viewport.metrics?.isAtTrueBottom == true
        }
        XCTAssertTrue(ready)
        let entryID = "message:reading-100"
        let firstFrame = try XCTUnwrap(bookmark.viewport.frames[entryID])
        let seed = CompanionReadingPosition(followsLatest: false, entryID: entryID,
            distanceFromEntry: 8, offset: firstFrame.lowerBound + 8, shownEntries: bookmark.position.shownEntries)

        // Finish the preview fixture's live streaming tail (`message:reading-helper`) before remount,
        // matching `CompanionReadingOpeningTests.exactTopOpeningArrivesWithoutANumericCorrection`, so a
        // background deferred-Markdown snapshot (#959) does not emit an unrelated post-arrival re-save.
        let settledItems = store.conversation(for: target).items.map { item -> CompanionTimelineItem in
            guard case .message(var message) = item, message.isStreaming else { return item }
            message.isStreaming = false
            return .message(message)
        }
        store.apply(.timeline(target, items: settledItems, sequence: 100_000, reset: true,
                              sessionID: store.conversation(for: target).sessionID))
        try await pump(window, cycles: 5)

        unmount()
        try await pump(window, cycles: 3)
        bookmark.position = seed
        mount()
        let arrived = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard bookmark.viewport.hasInitialized,
                  !bookmark.viewport.isRestoring,
                  bookmark.viewport.restoration?.outcome == .arrived,
                  synchronizePosition != nil,
                  let frame = bookmark.viewport.frames[entryID],
                  let metrics = bookmark.viewport.metrics else { return false }
            return abs((metrics.normalizedOffset - frame.lowerBound) - seed.distanceFromEntry) <= 1
        }
        XCTAssertTrue(arrived)
        let sink = try XCTUnwrap(boundSink)

        // 1. Primary path: a real tail height growth commits synchronously via `onScrollGeometryChange`.
        store.apply(.upsert(target, .message(.init(id: "reading-helper", role: .assistant,
            text: "Tail grew slightly while paused below entry-100.\n\nExtra paragraph line 1.\n\nExtra paragraph line 2.",
            isStreaming: false, subagentID: "preview-helper")), sequence: nil))
        let tailSynced = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard let metrics = bookmark.viewport.metrics,
                  let frameH = bookmark.viewport.frameContentHeight else { return false }
            return abs(metrics.contentHeight - frameH) < 1
        }
        XCTAssertTrue(tailSynced)

        // 2. Fallback path: stage a held async `frameSignal` batch (row-frame update without a
        //    ScrollGeometry change, where `entryID` stays unmoved) while holding its wake.
        var pendingReleases: [@MainActor () -> Void] = []
        CompanionSettledEnvironmentProbe.deferFrameSignalWake = { release in
            pendingReleases.append(release)
            return true
        }
        sink.updateTail(localFrames: ["message:reading-helper": 0...140])
        let tailPending = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return !pendingReleases.isEmpty
        }
        XCTAssertTrue(tailPending, "Precondition: non-ScrollGeometry tail update must stage a pending fallback frame wake")

        // Issue the exact :374-:375 paired position move to +600 pt while the tail wake is still pending.
        let openedFrame = try XCTUnwrap(bookmark.viewport.frames[entryID])
        let travel = 600.0
        let targetOffset = openedFrame.lowerBound + travel
        let scroll = try XCTUnwrap(findScrollView(in: window))
        try XCTUnwrap(synchronizePosition)(targetOffset)
        scroll.setContentOffset(CGPoint(x: 0, y: targetOffset - scroll.adjustedContentInset.top), animated: false)
        let movedToTarget = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return abs((bookmark.viewport.metrics?.normalizedOffset ?? -1) - targetOffset) <= 1
        }
        XCTAssertTrue(movedToTarget)

        // Release the held frame wake: `handleReadingFramesUpdated` must NOT snap back to the old 46.33 seed!
        CompanionSettledEnvironmentProbe.deferFrameSignalWake = nil
        let releases = pendingReleases
        pendingReleases.removeAll()
        for release in releases { release() }
        try await pump(window, cycles: 10)

        let finalOffset = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
        XCTAssertEqual(finalOffset, targetOffset, accuracy: 2,
                       "Late frameSignal for an unmoved entry must not snap back to the old seed offset after a newer position command")
        XCTAssertEqual(bookmark.position.offset, targetOffset, accuracy: 2)
    }

    /// Deterministic regression for the hosted 2/3 failure on 0b5c9476e:
    /// After a position command (`synchronizePosition(targetOffset)`) advances `positionGeneration`,
    /// a FRESH current-generation frame batch whose saved entry did NOT move arrives in the SAME
    /// `onScrollGeometryChange` callback BEFORE `targetOffset` is saved. Because the saved entry
    /// did not move, `handleReadingFramesUpdated` must NOT compensate back to the old bookmark
    /// (`46.33`) and must instead keep the viewport at `targetOffset` (`~638`) and recapture it.
    func testCurrentGenerationBatchForUnmovedEntryInSameGeometryCallbackDoesNotSnapBackToOldBookmark() async throws {
        let service = NativeTopArchiveHeaderMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        var boundSink: CompanionLayoutFrameSink?
        let oldBind = CompanionSettledEnvironmentProbe.onFrameSinkBind
        CompanionSettledEnvironmentProbe.onFrameSinkBind = { sink, _ in boundSink = sink }
        var synchronizePosition: (@MainActor (Double) -> Void)?
        let oldPosition = CompanionReadingRestoreProbe.positionController
        CompanionReadingRestoreProbe.positionController = { t, handler in
            if t == target { synchronizePosition = handler }
        }
        defer {
            CompanionSettledEnvironmentProbe.onFrameSinkBind = oldBind
            CompanionReadingRestoreProbe.positionController = oldPosition
        }

        let (window, previous) = try makeKeyWindow()
        var host: UIHostingController<AnyView>?
        func mount() {
            let controller = UIHostingController(rootView: AnyView(
                NavigationStack {
                    CompanionConversationView(store: store, agent: agent)
                }.environment(\.scenePhase, .active)
            ))
            host = controller
            window.rootViewController = controller
            window.makeKeyAndVisible()
        }
        defer { window.isHidden = true; window.rootViewController = nil; host = nil; previous?.makeKey(); store.stop() }

        let settledItems = store.conversation(for: target).items.map { item -> CompanionTimelineItem in
            guard case .message(var message) = item, message.isStreaming else { return item }
            message.isStreaming = false
            return .message(message)
        }
        store.apply(.timeline(target, items: settledItems, sequence: 100_500, reset: true,
                              sessionID: store.conversation(for: target).sessionID))

        mount()
        let bookmark = store.readingBookmark(for: target)
        let entryID = "message:reading-100"
        let mounted = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized
                && bookmark.viewport.frames[entryID] != nil
                && boundSink != nil
                && synchronizePosition != nil
        }
        XCTAssertTrue(mounted)
        let firstFrame = try XCTUnwrap(bookmark.viewport.frames[entryID])
        let seed = CompanionReadingPosition(followsLatest: false, entryID: entryID,
            distanceFromEntry: 8, offset: firstFrame.lowerBound + 8, shownEntries: bookmark.position.shownEntries)
        window.rootViewController = nil; host = nil
        try await pump(window, cycles: 3)
        bookmark.position = seed
        mount()

        let arrived = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard bookmark.viewport.hasInitialized,
                  !bookmark.viewport.isRestoring,
                  bookmark.viewport.restoration?.outcome == .arrived,
                  synchronizePosition != nil,
                  boundSink != nil,
                  let frame = bookmark.viewport.frames[entryID],
                  let metrics = bookmark.viewport.metrics else { return false }
            return abs((metrics.normalizedOffset - frame.lowerBound) - seed.distanceFromEntry) <= 1
        }
        XCTAssertTrue(arrived)

        let sink = try XCTUnwrap(boundSink)
        let scroll = try XCTUnwrap(findScrollView(in: window))
        let openedFrame = try XCTUnwrap(bookmark.viewport.frames[entryID])
        let targetOffset = openedFrame.lowerBound + 600.0
        var straySnapBacks: [Double] = []
        let oldDeliver = CompanionReadingRestoreProbe.deliver
        CompanionReadingRestoreProbe.deliver = { _, attempt, offset, _ in
            if attempt == 0 { straySnapBacks.append(offset) }
            return true
        }
        defer { CompanionReadingRestoreProbe.deliver = oldDeliver }

        // 1. Position command advances `positionGeneration` while `bookmark.position` still holds `seed` (~46.33).
        try XCTUnwrap(synchronizePosition)(targetOffset)
        // 2. A FRESH layout batch stamped at that CURRENT generation arrives with `entryID` UNMOVED
        //    (only the tail entry frame changed) BEFORE `onScrollGeometryChange` saves `targetOffset`.
        sink.updateTail(localFrames: ["message:reading-helper": 0...145])
        XCTAssertTrue(sink.hasPendingCommit, "Precondition: current-generation unmoved batch must be pending for the same geometry callback")
        // 3. Deliver the new scroll offset so `onScrollGeometryChange` runs `handleReadingFramesUpdated`
        //    on that current-generation batch before saving `targetOffset`.
        scroll.setContentOffset(CGPoint(x: 0, y: targetOffset - scroll.adjustedContentInset.top), animated: false)

        let movedToTarget = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return abs((bookmark.viewport.metrics?.normalizedOffset ?? -1) - targetOffset) <= 2
                && abs(bookmark.position.offset - targetOffset) <= 2
        }
        try await pump(window, cycles: 8)
        let finalOffset = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
        XCTAssertTrue(movedToTarget,
                      "Current-generation batch for an unmoved entry must not snap back to old seed (target=\(targetOffset), final=\(finalOffset), bookmark=\(bookmark.position), stray=\(straySnapBacks))")
        XCTAssertTrue(straySnapBacks.isEmpty,
                      "Unmoved entry must never trigger a compensation scrollTo (got \(straySnapBacks))")
        XCTAssertEqual(finalOffset, targetOffset, accuracy: 2)
        XCTAssertEqual(bookmark.position.offset, targetOffset, accuracy: 2)
    }

    /// Verifies `CompanionLayoutFrameSink.positionGeneration` stamps every deferred frame batch so
    /// an older batch delivered after `advancePositionGeneration()` still updates `viewport.frames`
    /// and `frameContentHeight` (`claimed == true`) while reporting `isCurrentGeneration == false`,
    /// and a newer batch measured after the command reports `isCurrentGeneration == true`.
    func testLayoutFrameSinkPositionGenerationSeparatesStaleAndCurrentBatches() {
        let viewport = CompanionReadingViewport()
        let signal = CompanionLayoutFrameSignal()
        let visibility = CompanionTranscriptViewportVisibility()
        let sink = CompanionLayoutFrameSink()
        sink.shouldNotifySignal = true
        sink.bind(viewport: viewport, signal: signal, visibility: visibility)

        // Batch 1 staged at generation 0; then a scroll writer advances generation to 1 before commit.
        sink.updateTail(localFrames: ["message:old": 0...100])
        sink.updateRoot(topPadding: 24, settledOriginY: nil, tailOriginY: 0, contentHeight: 120)
        sink.advancePositionGeneration()

        let staleCommit = sink.commitPendingWithGeneration(to: viewport)
        XCTAssertTrue(staleCommit.claimed)
        XCTAssertFalse(staleCommit.isCurrentGeneration, "Batch measured before advancePositionGeneration must be marked stale")
        XCTAssertEqual(viewport.frames["message:old"], 24...124, "Stale batch must still update viewport frames for observers")
        XCTAssertEqual(viewport.frameContentHeight, 144)

        // Batch 2 measured after generation 1 is current.
        sink.updateTail(localFrames: ["message:new": 0...200])
        sink.updateRoot(topPadding: 24, settledOriginY: nil, tailOriginY: 0, contentHeight: 220)
        let currentCommit = sink.commitPendingWithGeneration(to: viewport)
        XCTAssertTrue(currentCommit.claimed)
        XCTAssertTrue(currentCommit.isCurrentGeneration, "Batch measured at current generation must be marked current")
        XCTAssertEqual(viewport.frames["message:new"], 24...224)
        XCTAssertEqual(viewport.frameContentHeight, 244)
    }

    /// Ordering matrix covering the remaining scroll-position writers:
    /// jump, Latest, native top, Show earlier, drag, and rotation/resize compensation.
    /// (Restoration and `positionController` are covered in dedicated tests above.)
    /// In every case, an old deferred frame batch measured BEFORE the writer ran is delivered AFTER
    /// the command; the newer command must win while frames/observers still update cleanly.
    func testOldDeferredFrameBatchAfterEachScrollPositionWriterLetsNewerCommandWin() async throws {
        let store = CompanionStore(service: SettledHostMockService())
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })
        let items: [CompanionTimelineItem] = (0..<200).map { index in
            .message(.init(id: "ord-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant,
                           text: "Ordering test row \(index) with steady multiline content for distinct offsets."))
        }
        store.apply(.timeline(target, items: items, sequence: 50_000, reset: true, sessionID: "writer-ordering"))

        var boundSink: CompanionLayoutFrameSink?
        let oldBind = CompanionSettledEnvironmentProbe.onFrameSinkBind
        CompanionSettledEnvironmentProbe.onFrameSinkBind = { sink, _ in boundSink = sink }
        var stopJump: (@MainActor (String?, Bool) -> Void)?
        var jumpLatest: (@MainActor () -> Void)?
        let oldStop = CompanionReadingRestoreProbe.stopJumpController
        let oldLatest = CompanionReadingRestoreProbe.latestController
        let oldDefer = CompanionSettledEnvironmentProbe.deferFrameSignalWake
        CompanionReadingRestoreProbe.stopJumpController = { t, handler in if t == target { stopJump = handler } }
        CompanionReadingRestoreProbe.latestController = { t, handler in if t == target { jumpLatest = handler } }
        defer {
            CompanionSettledEnvironmentProbe.onFrameSinkBind = oldBind
            CompanionReadingRestoreProbe.stopJumpController = oldStop
            CompanionReadingRestoreProbe.latestController = oldLatest
            CompanionSettledEnvironmentProbe.deferFrameSignalWake = oldDefer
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
            return bookmark.viewport.hasInitialized
                && bookmark.viewport.metrics?.isAtTrueBottom == true
                && stopJump != nil && jumpLatest != nil && boundSink != nil
        }
        XCTAssertTrue(ready)
        let scroll = try XCTUnwrap(findScrollView(in: window))
        let jumpHandler = try XCTUnwrap(stopJump)
        let latestHandler = try XCTUnwrap(jumpLatest)
        let sink = try XCTUnwrap(boundSink)
        var fallbackTick = 0

        func stageOldTailBatch(_ label: String) async throws -> [@MainActor () -> Void] {
            // Drain any in-flight layout/geometry ticks first so `onScrollGeometryChange` on iOS 26.5
            // does not consume the fallback batch synchronously before the async wake task runs.
            try await pump(window, cycles: 3)
            var releases: [@MainActor () -> Void] = []
            CompanionSettledEnvironmentProbe.deferFrameSignalWake = { release in
                releases.append(release)
                return true
            }
            fallbackTick += 1
            let shouldNotifyBefore = sink.shouldNotifySignal
            let followsBefore = bookmark.position.followsLatest
            // Stage a real async fallback frame batch (without changing ScrollGeometry so
            // `onScrollGeometryChange` does not consume it before the writer runs).
            sink.updateTail(localFrames: ["message:ord-199": 0...Double(80 + fallbackTick * 10)])
            let hasPendingAfter = sink.hasPendingCommit
            let staged = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
                return !releases.isEmpty
            }
            XCTAssertTrue(staged,
                          "Precondition(\(label)): non-ScrollGeometry tail update must stage a deferred fallback frame batch (shouldNotify=\(shouldNotifyBefore), follows=\(followsBefore), hasPendingAfter=\(hasPendingAfter), hasPendingNow=\(sink.hasPendingCommit), offset=\(scroll.contentOffset.y + scroll.adjustedContentInset.top))")
            return releases
        }

        func releaseAll(_ releases: [@MainActor () -> Void]) {
            CompanionSettledEnvironmentProbe.deferFrameSignalWake = nil
            for release in releases { release() }
        }

        // Pause near mid-window via the real jump controller so SwiftUI's `scrollPosition` moves off
        // `edge: .bottom` (preventing iOS 26.5's `.bottom` anchor from snapping back during pump)
        // and `shouldNotifySignal` becomes `true`.
        jumpHandler("message:ord-100", false)
        let paused = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return !bookmark.position.followsLatest
                && sink.shouldNotifySignal
                && (bookmark.viewport.metrics?.normalizedOffset ?? 0) > 800
        }
        XCTAssertTrue(paused)

        // 1. Jump writer: stage old batch -> jump to ord-120 -> deliver old batch -> ord-120 wins.
        let jumpReleases = try await stageOldTailBatch("jump")
        let jumpTargetID = "message:ord-120"
        let jumpTargetLower = try XCTUnwrap(bookmark.viewport.frames[jumpTargetID]?.lowerBound)
        jumpHandler(jumpTargetID, true)
        releaseAll(jumpReleases)
        let jumped = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return abs(Double(scroll.contentOffset.y + scroll.adjustedContentInset.top) - jumpTargetLower) <= 4
        }
        XCTAssertTrue(jumped, "Jump target must win when an older deferred frame batch delivers after jump(to:)")

        // 2. Drag writer: stage old batch -> drag to offset 2400 -> deliver old batch -> 2400 wins.
        let dragReleases = try await stageOldTailBatch("drag")
        bookmark.viewport.isInteracting = true
        scroll.setContentOffset(CGPoint(x: 0, y: 2400 - scroll.adjustedContentInset.top), animated: false)
        let dragged = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return abs(bookmark.position.offset - 2400) <= 4
        }
        bookmark.viewport.isInteracting = false
        XCTAssertTrue(dragged)
        releaseAll(dragReleases)
        try await pump(window, cycles: 8)
        XCTAssertEqual(Double(scroll.contentOffset.y + scroll.adjustedContentInset.top), 2400, accuracy: 4,
                       "User drag must win when an older deferred frame batch delivers after the drag")

        // 3. Native top writer: stage old batch -> status-bar tap -> deliver old batch -> top (0) wins.
        let topReleases = try await stageOldTailBatch("top")
        XCTAssertTrue(scroll.delegate?.scrollViewShouldScrollToTop?(scroll) ?? false)
        scroll.setContentOffset(CGPoint(x: 0, y: -scroll.adjustedContentInset.top), animated: false)
        let atTop = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return !bookmark.viewport.isScrollingToTop && abs(Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)) <= 1
        }
        XCTAssertTrue(atTop)
        releaseAll(topReleases)
        try await pump(window, cycles: 8)
        XCTAssertEqual(Double(scroll.contentOffset.y + scroll.adjustedContentInset.top), 0, accuracy: 1,
                       "Native scroll-to-top must win when an older deferred frame batch delivers after arrival")

        // 4. Show earlier writer: stage old pre-prepend batch -> invoke Show earlier -> release old batch
        //    alongside new post-prepend layout -> reader's message (`ord-50`) stays in place!
        let readerID = "message:ord-50"
        let anchorBeforeEarlier = try XCTUnwrap(bookmark.viewport.frames[readerID])
        let visualBeforeEarlier = anchorBeforeEarlier.lowerBound - Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
        let earlierOldReleases = try await stageOldTailBatch("earlier")
        jumpHandler(nil, false)
        releaseAll(earlierOldReleases)
        let prepended = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.frames["message:ord-0"] != nil
                && Double(scroll.contentOffset.y + scroll.adjustedContentInset.top) > 500
        }
        XCTAssertTrue(prepended, "Show earlier prepend compensation must still run when an older pre-prepend batch delivers after it")
        let anchorAfterEarlier = try XCTUnwrap(bookmark.viewport.frames[readerID])
        let offsetAfterEarlier = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
        XCTAssertEqual(anchorAfterEarlier.lowerBound - offsetAfterEarlier, visualBeforeEarlier, accuracy: 4,
                       "Reader's message must stay in place after Show earlier despite an older batch delivering")

        // 5. Latest writer: stage old paused batch -> tap Latest -> deliver old batch -> Latest/bottom wins.
        let latestReleases = try await stageOldTailBatch("latest")
        latestHandler()
        releaseAll(latestReleases)
        let atLatest = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.position.followsLatest && bookmark.viewport.metrics?.isAtTrueBottom == true
        }
        XCTAssertTrue(atLatest, "Latest jump must win when an older paused frame batch delivers after it")

        // 6. Rotation / resize compensation writer: stage a paused batch, resume following, rotate
        //    portrait -> landscape while releasing the old batch -> bottom/following stays pinned.
        let originalFrame = window.frame
        let landscapeHeight = Double(min(originalFrame.width, originalFrame.height))
        window.frame = CGRect(x: 0, y: 0, width: max(originalFrame.width, originalFrame.height),
                              height: min(originalFrame.width, originalFrame.height))
        let rotatedAtBottom = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(15)) {
            window.layoutIfNeeded()
            guard let metrics = bookmark.viewport.metrics else { return false }
            return metrics.containerHeight <= landscapeHeight + 1
                && abs((bookmark.viewport.frameContentHeight ?? -1) - metrics.contentHeight) < 1
                && bookmark.position.followsLatest
                && metrics.isAtTrueBottom
        }
        let rotMetrics = bookmark.viewport.metrics
        XCTAssertTrue(rotatedAtBottom,
                      "Rotation compensation while following must keep the viewport pinned at bottom (follows=\(bookmark.position.followsLatest), offset=\(rotMetrics?.normalizedOffset ?? -1), max=\(rotMetrics?.maximumOffset ?? -1), contentH=\(rotMetrics?.contentHeight ?? -1), frameH=\(bookmark.viewport.frameContentHeight ?? -1), containerH=\(rotMetrics?.containerHeight ?? -1), atBottom=\(rotMetrics?.isAtTrueBottom ?? false))")
        try await pump(window, cycles: 8)
        let settledRotMetrics = try XCTUnwrap(bookmark.viewport.metrics)
        XCTAssertTrue(bookmark.position.followsLatest && settledRotMetrics.isAtTrueBottom,
                      "Rotation compensation while following must stay pinned at bottom after settling (follows=\(bookmark.position.followsLatest), offset=\(settledRotMetrics.normalizedOffset), max=\(settledRotMetrics.maximumOffset), contentH=\(settledRotMetrics.contentHeight), frameH=\(bookmark.viewport.frameContentHeight ?? -1))")
        window.frame = originalFrame
    }

    /// Regression for P2-A: when content ABOVE the reader grows during a drag, the reader's bookmark
    /// must match the coherent post-growth frames on drag release (whether committed synchronously in
    /// `onScrollGeometryChange` or via a stale fallback batch commit) so neither an unrelated later
    /// layout pass nor reopening the chat jumps.
    func testGrowthAboveReaderDuringDragRebasesBookmarkOnStaleBatchCommitWithoutReopenOrLayoutJump() async throws {
        let service = SettledHostMockService()
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let longSwapBlock = (0..<10).map { "Equal-height swap paragraph \($0) shifting rows above the reader without changing total height." }.joined(separator: "\n\n")
        let shortSwapText = "Drag rebase message swap row with steady single-block height."
        var items: [CompanionTimelineItem] = (0..<40).map { index in
            .message(.init(
                id: "drag-rebase-\(index)",
                role: index.isMultiple(of: 2) ? .user : .assistant,
                text: index == 38 ? longSwapBlock : (index == 2 ? shortSwapText : "Drag rebase message \(index) with steady multiline content for clear row offsets.")
            ))
        }
        service.customHistoryItems = items
        service.customHistorySessionID = "drag-rebase"
        store.apply(.timeline(target, items: items, sequence: 60_000, reset: true, sessionID: "drag-rebase"))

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

        let (window, previous) = try makeKeyWindow()
        var host: UIHostingController<AnyView>? = UIHostingController(rootView: AnyView(
            NavigationStack {
                CompanionConversationView(store: store, agent: agent)
            }.environment(\.scenePhase, .active)
        ))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true; window.rootViewController = nil; host = nil; previous?.makeKey(); store.stop()
        }

        let bookmark = store.readingBookmark(for: target)
        let ready = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.hasInitialized
                && bookmark.viewport.metrics?.isAtTrueBottom == true
                && stopJump != nil && boundSink != nil
                && bookmark.viewport.frames["message:drag-rebase-20"] != nil
        }
        XCTAssertTrue(ready)
        let scroll = try XCTUnwrap(findScrollView(in: window))
        let jumpHandler = try XCTUnwrap(stopJump)
        let sink = try XCTUnwrap(boundSink)

        // Pause cleanly via jump so `followLatest == false` and `readingScrollPosition` is not `.bottom`.
        let initialAnchorID = "message:drag-rebase-18"
        let initialAnchorLower = try XCTUnwrap(bookmark.viewport.frames[initialAnchorID]?.lowerBound)
        jumpHandler(initialAnchorID, false)
        let paused = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return !bookmark.position.followsLatest
                && !bookmark.viewport.isRestoring
                && abs((bookmark.viewport.metrics?.normalizedOffset ?? 0) - initialAnchorLower) <= 4
                && abs((bookmark.viewport.frameContentHeight ?? -1) - (bookmark.viewport.metrics?.contentHeight ?? -2)) < 1
        }
        XCTAssertTrue(paused)
        try await pump(window, cycles: 8)
        let preGrowthContentHeight = try XCTUnwrap(bookmark.viewport.metrics?.contentHeight)
        let preGrowthEntryID = try XCTUnwrap(bookmark.position.entryID)
        let preGrowthEntryLower = try XCTUnwrap(bookmark.viewport.frames[preGrowthEntryID]?.lowerBound)

        // Part 1 (Primary path): User is dragging while a settled row ABOVE grows by >200 pt.
        bookmark.viewport.isInteracting = true
        let expandedAbove = (0..<14).map { "Expanded above paragraph \($0) adding substantial vertical height above the reader." }.joined(separator: "\n\n")
        let expandedItem: CompanionTimelineItem = .message(.init(id: "drag-rebase-1", role: .assistant, text: expandedAbove))
        items[1] = expandedItem
        service.customHistoryItems = items
        store.apply(.upsert(target, expandedItem, sequence: 60_001))

        let grewDuringDrag = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard let metrics = bookmark.viewport.metrics,
                  let frameHeight = bookmark.viewport.frameContentHeight else { return false }
            return metrics.contentHeight > preGrowthContentHeight + 150 && abs(metrics.contentHeight - frameHeight) < 1
        }
        XCTAssertTrue(grewDuringDrag, "Primary consumer must commit coherent post-growth frames during the drag")

        let dragEndOffset = initialAnchorLower + 12
        scroll.setContentOffset(CGPoint(x: 0, y: dragEndOffset - scroll.adjustedContentInset.top), animated: false)
        let dragMoved = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return abs((bookmark.viewport.metrics?.normalizedOffset ?? 0) - dragEndOffset) <= 2
                && abs(bookmark.position.offset - dragEndOffset) <= 2
        }
        XCTAssertTrue(dragMoved)
        bookmark.viewport.isInteracting = false
        try await pump(window, cycles: 6)

        let postGrowthOldEntryFrame = try XCTUnwrap(bookmark.viewport.frames[preGrowthEntryID])
        XCTAssertGreaterThan(postGrowthOldEntryFrame.lowerBound, preGrowthEntryLower + 150,
                             "Precondition: growth above must shift \(preGrowthEntryID) down by >150 pt")
        let offsetAfterDrag = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
        XCTAssertEqual(offsetAfterDrag, dragEndOffset, accuracy: 4,
                       "Growth during drag must not jump the viewport after drag release")
        let rebasedEntryID = try XCTUnwrap(bookmark.position.entryID)
        let rebasedDistance = bookmark.position.distanceFromEntry
        XCTAssertNotEqual(rebasedEntryID, preGrowthEntryID,
                          "Saved bookmark after drag release must reflect the entry actually at dragEndOffset, not the shifted pre-growth entry")
        let rebasedRestoredOffset = bookmark.position.restoredOffset(
            frames: bookmark.viewport.frames,
            rows: store.timelineRows(for: target)
        )
        XCTAssertEqual(rebasedRestoredOffset, dragEndOffset, accuracy: 4)

        // Part 2 (Stale async fallback branch via real equal-height settled swap — zero fake frames):
        // Swap `drag-rebase-2` (above reader: short -> 10 paragraphs) and `drag-rebase-38` (below reader:
        // 10 paragraphs -> short) so settled rows shift by >300 pt with EQUAL total contentHeight.
        // Because `contentHeight` does not change, `onScrollGeometryChange` does not fire; the frame batch
        // stays pending and queues an async fallback wake. Advancing `positionGeneration` before releasing
        // that withheld wake deterministically exercises the stale async fallback branch (`!isCurrentGeneration`)
        // in `handleReadingFramesUpdated`, which must rebase the bookmark without issuing any `scrollTo`.
        let heightBeforeSwap = try XCTUnwrap(bookmark.viewport.metrics?.contentHeight)
        let entryBeforeSwapID = try XCTUnwrap(bookmark.position.entryID)
        let entryBeforeSwapLower = try XCTUnwrap(bookmark.viewport.frames[entryBeforeSwapID]?.lowerBound)
        let fallbackDragOffset = dragEndOffset
        var fallbackReleases: [@MainActor () -> Void] = []
        CompanionSettledEnvironmentProbe.deferFrameSignalWake = { release in
            fallbackReleases.append(release)
            return true
        }
        var fallbackScrollTargets: [Double] = []
        let oldDeliver = CompanionReadingRestoreProbe.deliver
        CompanionReadingRestoreProbe.deliver = { _, attempt, offset, _ in
            if attempt == 0 { fallbackScrollTargets.append(offset) }
            return true
        }
        defer { CompanionReadingRestoreProbe.deliver = oldDeliver }

        items[2] = .message(.init(id: "drag-rebase-2", role: .user, text: longSwapBlock))
        items[38] = .message(.init(id: "drag-rebase-38", role: .user, text: shortSwapText))
        service.customHistoryItems = items
        store.apply(.timeline(target, items: items, sequence: 60_002, reset: false, sessionID: "drag-rebase"))
        let wakeWithheld = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return !fallbackReleases.isEmpty
        }
        XCTAssertTrue(wakeWithheld, "Precondition: equal-height settled swap must withhold an async fallback wake")
        XCTAssertTrue(sink.hasPendingCommit,
                      "Precondition: equal-height swap must leave the fallback batch pending (not consumed by onScrollGeometryChange)")
        XCTAssertEqual(bookmark.viewport.metrics?.contentHeight ?? -1, heightBeforeSwap, accuracy: 1,
                       "Precondition: equal-height settled swap must keep total contentHeight unchanged")
        XCTAssertEqual(bookmark.viewport.frames[entryBeforeSwapID]?.lowerBound ?? -1, entryBeforeSwapLower, accuracy: 1,
                       "Precondition: shifted settled frames must not have committed before the withheld wake releases")

        // Advance `positionGeneration` (as drag/scroll ownership does) so the withheld fallback batch
        // commits with `!commit.isCurrentGeneration`.
        sink.advancePositionGeneration()
        CompanionSettledEnvironmentProbe.deferFrameSignalWake = nil
        for release in fallbackReleases { release() }
        fallbackReleases.removeAll()

        let swapFramesCommitted = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            guard let shiftedLower = bookmark.viewport.frames[entryBeforeSwapID]?.lowerBound else { return false }
            return shiftedLower > entryBeforeSwapLower + 150 && bookmark.position.entryID != entryBeforeSwapID
        }
        XCTAssertTrue(swapFramesCommitted,
                      "Stale async fallback batch must commit shifted frames and rebase bookmark.position.entryID")
        try await pump(window, cycles: 8)
        XCTAssertTrue(fallbackScrollTargets.isEmpty,
                      "Stale async fallback batch must rebase bookmark only and never call scrollTo (got \(fallbackScrollTargets))")
        XCTAssertEqual(Double(scroll.contentOffset.y + scroll.adjustedContentInset.top), fallbackDragOffset, accuracy: 4,
                       "Committing a stale async fallback swap batch must never move the scroll view")
        let fallbackRestored = bookmark.position.restoredOffset(
            frames: bookmark.viewport.frames,
            rows: store.timelineRows(for: target)
        )
        XCTAssertEqual(fallbackRestored, fallbackDragOffset, accuracy: 4,
                       "Bookmark after stale async fallback commit must be rebased to the coherent frames at fallbackDragOffset")

        // Unrelated tail layout pass below the reader must NOT jump!
        let tailUpdate: CompanionTimelineItem = .message(.init(
            id: "drag-rebase-39",
            role: .assistant,
            text: "Unrelated tail layout change below the reader.\n\nExtra line 1\n\nExtra line 2\n\nExtra line 3"
        ))
        items[39] = tailUpdate
        service.customHistoryItems = items
        store.apply(.upsert(target, tailUpdate, sequence: 60_003))
        try await pump(window, cycles: 15)
        let offsetAfterUnrelatedLayout = Double(scroll.contentOffset.y + scroll.adjustedContentInset.top)
        XCTAssertEqual(offsetAfterUnrelatedLayout, fallbackDragOffset, accuracy: 4,
                       "An unrelated layout pass after drag release must not jump the reader")

        let expectedReopenEntryID = try XCTUnwrap(bookmark.position.entryID)
        let expectedReopenDistance = bookmark.position.distanceFromEntry
        XCTAssertNotEqual(expectedReopenEntryID, preGrowthEntryID)

        // Reopening the chat must restore the rebased entry/distance, not jump to the pre-growth entry.
        window.rootViewController = nil
        host = nil
        try await Task.sleep(for: .milliseconds(50))

        let reopenedHost = UIHostingController(rootView: AnyView(
            NavigationStack {
                CompanionConversationView(store: store, agent: agent)
            }.environment(\.scenePhase, .active)
        ))
        host = reopenedHost
        window.rootViewController = reopenedHost
        window.makeKeyAndVisible()

        let reopened = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return bookmark.viewport.restoration?.outcome == .arrived
        }
        XCTAssertTrue(reopened, "Reopened chat must arrive at the rebased bookmark")
        try await pump(window, cycles: 8)
        let reopenedScroll = try XCTUnwrap(findScrollView(in: window))
        let reopenedOffset = Double(reopenedScroll.contentOffset.y + reopenedScroll.adjustedContentInset.top)
        XCTAssertEqual(bookmark.position.entryID, expectedReopenEntryID,
                       "Reopening the chat after drag release must restore the rebased entry, not the stale pre-growth entry")
        let reopenedEntryFrame = try XCTUnwrap(bookmark.viewport.frames[expectedReopenEntryID])
        XCTAssertEqual(reopenedOffset - reopenedEntryFrame.lowerBound, expectedReopenDistance, accuracy: 6,
                       "Reopening the chat after drag release must preserve the exact reading position within the rebased entry without jumping")
    }

    /// Regression for go-rev-1214 P2 (`.tracking` finger-down without movement) and P3 (`.idle` settling):
    /// neither `.tracking` nor `.idle` may advance `frameSink.positionGeneration`, so Show earlier or a
    /// growing preview keeps its layout compensation when a finger lands without moving or while settling;
    /// actual movement (`.interacting`, `.decelerating`) MUST advance `positionGeneration`.
    func testTrackingAndIdlePhasesDoNotAdvancePositionGeneration() async throws {
        let store = CompanionStore(service: SettledHostMockService())
        let target = CompanionPreviewService.target
        let hosts = CompanionPreviewService.hosts(now: .now)
        store.apply(.hosts(hosts))
        await store.load(target)
        let agent = try XCTUnwrap(hosts.flatMap(\.allAgents).first { $0.id == target })

        let items: [CompanionTimelineItem] = (0..<35).map { index in
            .message(.init(id: "phase-gen-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant,
                           text: "Phase generation row \(index) with steady height."))
        }
        store.apply(.timeline(target, items: items, sequence: 63_000, reset: true, sessionID: "phase-gen"))
        let bookmark = store.readingBookmark(for: target)
        bookmark.position = CompanionReadingPosition(followsLatest: false, entryID: "message:phase-gen-12", distanceFromEntry: 12, offset: 800, shownEntries: 150)
        bookmark.hasMounted = true

        var boundSink: CompanionLayoutFrameSink?
        var observedTrackingDelta: UInt64?
        var observedIdleDelta: UInt64?
        var observedInteractingDelta: UInt64?
        var observedDeceleratingDelta: UInt64?
        let oldBind = CompanionSettledEnvironmentProbe.onFrameSinkBind
        let oldDeliver = CompanionReadingRestoreProbe.deliver
        CompanionSettledEnvironmentProbe.onFrameSinkBind = { sink, _ in boundSink = sink }
        CompanionReadingRestoreProbe.deliver = { _, attempt, _, sendPhase in
            guard attempt >= 1, observedTrackingDelta == nil, let sink = boundSink else { return true }
            let gen0 = sink.positionGeneration
            sendPhase(.tracking)
            let genAfterTracking = sink.positionGeneration
            observedTrackingDelta = genAfterTracking &- gen0

            sendPhase(.idle)
            let genAfterIdle = sink.positionGeneration
            observedIdleDelta = genAfterIdle &- genAfterTracking

            sendPhase(.interacting)
            let genAfterInteracting = sink.positionGeneration
            observedInteractingDelta = genAfterInteracting &- genAfterIdle

            sendPhase(.decelerating)
            let genAfterDecelerating = sink.positionGeneration
            observedDeceleratingDelta = genAfterDecelerating &- genAfterInteracting

            sendPhase(.idle)
            return false
        }
        defer {
            CompanionSettledEnvironmentProbe.onFrameSinkBind = oldBind
            CompanionReadingRestoreProbe.deliver = oldDeliver
        }

        let (window, previous) = try makeKeyWindow()
        let host = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent)
        }.environment(\.scenePhase, .active))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey(); store.stop() }

        let tested = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(5)) {
            window.layoutIfNeeded()
            return observedDeceleratingDelta != nil
        }
        XCTAssertTrue(tested, "Precondition: restore deliver probe must run to exercise scroll phases")
        XCTAssertEqual(observedTrackingDelta, 0,
                       "Finger-down `.tracking` without movement must NOT advance positionGeneration")
        XCTAssertEqual(observedIdleDelta, 0,
                       "Settling `.idle` must NOT advance positionGeneration so growth above keeps view in place")
        XCTAssertGreaterThanOrEqual(observedInteractingDelta ?? 0, 1,
                                    "Actual drag `.interacting` must advance positionGeneration")
        XCTAssertGreaterThanOrEqual(observedDeceleratingDelta ?? 0, 1,
                                    "Actual momentum `.decelerating` must advance positionGeneration")
    }
}
