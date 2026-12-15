import XCTest
import SwiftUI
import ClubhouseTransport
@testable import ClubhouseGo

@MainActor final class CompanionDispatcherFirstLayoutTests: XCTestCase {
    func testFirstHostedLayoutIsReadyBeforeZoomStarts() async throws {
        try await assertFirstLayout(reduceMotion: false)
    }

    func testFirstHostedLayoutIsReadyBeforeReduceMotionStarts() async throws {
        try await assertFirstLayout(reduceMotion: true)
    }

    func testIdleWarmupLaysOutCachedContentWithoutExposingIt() async throws {
        let clock = ClubhouseGo.AnnexManualClock()
        let owner = CompanionDispatcherPresentationOwner(clock: clock.clock)
        let root = UIViewController()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = root; window.makeKeyAndVisible()
        owner.anchor.frame = root.view.bounds; root.view.addSubview(owner.anchor)
        defer { window.isHidden = true; window.rootViewController = nil; previousKeyWindow?.makeKeyAndVisible() }
        let recorder = DispatcherInitialLayoutRecorder()
        XCTAssertTrue(window.isKeyWindow, "Idle preparation requires a real key window")
        let content = AnyView(DispatcherInitialLayoutMarker(recorder: recorder).frame(maxWidth: .infinity, maxHeight: .infinity).ignoresSafeArea())
        let stages = DispatcherStageLog()
        let previousObserver = CompanionDispatcherWarmupDiagnostics.observe
        CompanionDispatcherWarmupDiagnostics.observe = { stage, _ in stages.stages.append(stage) }
        defer { CompanionDispatcherWarmupDiagnostics.observe = previousObserver }
        owner.update(content: content, presented: false, reduceMotion: false,
                     warmupContent: content, warmupKey: "cached-history")
        let warming = try XCTUnwrap(owner.warmup)
        // The shipping quiet checks run on a real main-queue timer; the injected clock only measures the quiet.
        // The first check proves the quiet period has started. The background-priority task can start seconds late.
        await waitForCondition(timeout: 30, "first quiet check") { stages.stages.contains(8) }
        clock.advance(by: .milliseconds(1700))
        let checked = stages.stages.filter { $0 == 8 }.count
        await waitForCondition(timeout: 5, "checks short of the quiet period") { stages.stages.filter { $0 == 8 }.count >= checked + 2 }
        XCTAssertFalse(stages.stages.contains(5), "1.7 s of quiet is not enough")
        XCTAssertNil(owner.hosting)
        clock.advance(by: .milliseconds(200))
        await warming.value
        XCTAssertTrue(window.isKeyWindow, "The fixture must remain eligible when the idle deadline fires")
        let hosting = try XCTUnwrap(owner.hosting)
        XCTAssertTrue(hosting.parent === root)
        XCTAssertTrue(recorder.sizes.contains(owner.anchor.bounds.size))
        XCTAssertTrue(hosting.view.isHidden)
        XCTAssertTrue(owner.anchor.accessibilityElementsHidden)
        XCTAssertFalse(owner.anchor.accessibilityViewIsModal)
        XCTAssertFalse(owner.anchor.isUserInteractionEnabled)
        owner.update(content: AnyView(Text("Deferred hidden snapshot")), presented: false, reduceMotion: false,
                     warmupContent: content, warmupKey: "cached-history")
        owner.reconcile()
        await Task.yield()
        hosting.view.layoutIfNeeded()
        func hasPreparedMarker(_ view: UIView) -> Bool {
            view is DispatcherInitialLayoutMarkerView || view.subviews.contains(where: hasPreparedMarker)
        }
        XCTAssertTrue(hasPreparedMarker(hosting.view), "Root reports must not discard the prepared graph before the first tap")
        owner.update(content: content, presented: true, reduceMotion: false)
        owner.reconcile()
        XCTAssertTrue(owner.hosting === hosting, "The first tap reuses the warmed native controller")
        await owner.stop().value
    }

    func testCompletedWarmupSurvivesSuspendAndResumeWithoutAnotherAttempt() async throws {
        let clock = ClubhouseGo.AnnexManualClock()
        let owner = CompanionDispatcherPresentationOwner(clock: clock.clock)
        let root = UIViewController()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = root; window.makeKeyAndVisible()
        owner.anchor.frame = root.view.bounds; root.view.addSubview(owner.anchor)
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKeyAndVisible() }
        let recorder = DispatcherInitialLayoutRecorder()
        let cached = AnyView(DispatcherInitialLayoutMarker(recorder: recorder))
        owner.update(content: AnyView(Color.clear), presented: false, reduceMotion: false,
                     warmupContent: cached, warmupKey: "structure")
        try await finishWarmup(owner, on: clock)
        let hosting = try XCTUnwrap(owner.hosting)
        let count = recorder.sizes.count
        XCTAssertGreaterThan(count, 0)
        owner.update(content: AnyView(Text("Unrelated inactive report")), presented: false, reduceMotion: false, active: false,
                     warmupContent: cached, warmupKey: "structure")
        owner.update(content: AnyView(Text("Unrelated active report")), presented: false, reduceMotion: false, active: true,
                     warmupContent: cached, warmupKey: "structure")
        await Task.yield()
        XCTAssertNil(owner.warmup, "Foregrounding cannot repeat synchronous preparation")
        XCTAssertEqual(clock.sleeperCount, 0)
        XCTAssertTrue(owner.hosting === hosting)
        XCTAssertEqual(recorder.sizes.count, count)
        XCTAssertTrue(hosting.view.isHidden)
        owner.update(content: cached, presented: true, reduceMotion: false)
        owner.reconcile()
        XCTAssertTrue(owner.hosting === hosting)
        XCTAssertFalse(hosting.view.isHidden)
        for _ in 0..<100 where owner.animator != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(owner.animator)
        owner.update(content: AnyView(Color.clear), presented: false, reduceMotion: false)
        owner.reconcile()
        for _ in 0..<100 where owner.animator != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(owner.animator)
        hosting.view.layoutIfNeeded()
        func markerIsMounted(_ view: UIView) -> Bool {
            view is DispatcherInitialLayoutMarkerView || view.subviews.contains(where: markerIsMounted)
        }
        XCTAssertFalse(markerIsMounted(hosting.view), "After the warm-up is consumed, closing must unmount the visible conversation and its tasks")
        XCTAssertTrue(hosting.view.isHidden)
        await owner.stop().value
    }

    func testVisibleDeceleratingScrollAbortsTheOneShotWarmup() async throws {
        let clock = ClubhouseGo.AnnexManualClock()
        let owner = CompanionDispatcherPresentationOwner(clock: clock.clock)
        let root = UIViewController()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = root; window.makeKeyAndVisible()
        let scrolling = DispatcherWarmupScrollView(frame: root.view.bounds)
        root.view.addSubview(scrolling)
        owner.anchor.frame = root.view.bounds; root.view.addSubview(owner.anchor)
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKeyAndVisible() }
        let content = AnyView(Text("Cached"))
        owner.update(content: content, presented: false, reduceMotion: false, warmupContent: content, warmupKey: "structure")
        let task = owner.warmup
        clock.advance(by: .seconds(2))
        await task?.value
        XCTAssertNil(owner.hosting, "Idle work must yield to visible scrolling")
        scrolling.simulatingDeceleration = false
        owner.update(content: content, presented: false, reduceMotion: false, warmupContent: content, warmupKey: "structure")
        XCTAssertNil(owner.warmup, "Reports cannot repeatedly retry an aborted one-shot")
        await owner.stop().value
    }

    func testOpeningBeforeIdleWarmupCancelsItAndUsesTheLayoutFallback() async throws {
        let clock = ClubhouseGo.AnnexManualClock()
        let owner = CompanionDispatcherPresentationOwner(clock: clock.clock)
        let root = UIViewController()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = root; window.makeKeyAndVisible()
        owner.anchor.frame = root.view.bounds; root.view.addSubview(owner.anchor)
        defer { window.isHidden = true; window.rootViewController = nil; previousKeyWindow?.makeKeyAndVisible() }
        let content = AnyView(Text("Cached conversation"))
        owner.update(content: content, presented: false, reduceMotion: false,
                     warmupContent: content, warmupKey: "cached-history")
        let warming = owner.warmup
        owner.update(content: content, presented: true, reduceMotion: false)
        owner.reconcile()
        await warming?.value
        XCTAssertTrue(warming?.isCancelled == true)
        XCTAssertFalse(try XCTUnwrap(owner.hosting).view.isHidden)
        XCTAssertEqual(clock.sleeperCount, 0)
        await owner.stop().value
    }

    func testRetirementCancelsIdleWarmupWithoutRetainingTheOwner() async {
        let clock = ClubhouseGo.AnnexManualClock()
        var owner: CompanionDispatcherPresentationOwner? = CompanionDispatcherPresentationOwner(clock: clock.clock)
        owner?.update(content: AnyView(Text("Hidden")), presented: false, reduceMotion: false,
                      warmupContent: AnyView(Text("Cached")), warmupKey: "cached-history")
        let warming = owner?.warmup
        weak var released = owner
        await owner?.stop().value
        owner = nil
        await warming?.value
        XCTAssertNil(released)
        XCTAssertTrue(warming?.isCancelled == true)
        XCTAssertEqual(clock.sleeperCount, 0)
    }

    /// Moves the injected clock until the warm-up ends. Its background-priority task can start seconds late on a loaded
    /// runner, so this keeps advancing instead of bounding the start.
    private func finishWarmup(_ owner: CompanionDispatcherPresentationOwner, on clock: ClubhouseGo.AnnexManualClock) async throws {
        let warming = try XCTUnwrap(owner.warmup)
        let ended = DispatcherStageLog()
        Task { @MainActor in await warming.value; ended.finished = true }
        await waitForCondition(timeout: 30, "warm-up finished") { clock.advance(by: .seconds(2)); return ended.finished }
    }

    /// Cold-started test processes can begin running before UIKit connects the initial window scene.
    private func connectedWindowScene() async throws -> UIWindowScene {
        await waitForCondition(timeout: 10, "window scene connected") {
            UIApplication.shared.connectedScenes.contains { $0 is UIWindowScene }
        }
        return try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    }

    // Live-clock versions of the abort and cancel paths. The tests above run the same main-queue timer checks with
    // an injected clock.

    func testLiveVisibleDeceleratingScrollAbortsTheOneShotWarmup() async throws {
        let stages = DispatcherStageLog()
        let previousObserver = CompanionDispatcherWarmupDiagnostics.observe
        CompanionDispatcherWarmupDiagnostics.observe = { stage, flags in
            stages.stages.append(stage)
            if stage == 9 { stages.abortFlags = flags }
        }
        defer { CompanionDispatcherWarmupDiagnostics.observe = previousObserver }
        let owner = CompanionDispatcherPresentationOwner()
        let root = UIViewController()
        let scene = try await connectedWindowScene()
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = root; window.makeKeyAndVisible()
        let scrolling = DispatcherWarmupScrollView(frame: root.view.bounds)
        root.view.addSubview(scrolling)
        owner.anchor.frame = root.view.bounds; root.view.addSubview(owner.anchor)
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKeyAndVisible() }
        let content = AnyView(Text("Cached"))
        owner.update(content: content, presented: false, reduceMotion: false, warmupContent: content, warmupKey: "structure")
        let task = try XCTUnwrap(owner.warmup)
        // The background-priority warm-up task can start and resume seconds late on a loaded runner (matching
        // `finishWarmup`'s 30 s budget); awaiting its exit still proves the timer's cancel handler stopped it.
        await waitForCondition(timeout: 30, "live quiet check aborted") { stages.stages.contains(9) }
        let ended = DispatcherStageLog()
        Task { @MainActor in await task.value; ended.finished = true }
        await waitForCondition(timeout: 30, "aborted warm-up task ended") { ended.finished }
        XCTAssertEqual(stages.abortFlags?["interacting"], true, "The abort must come from the visible scroll: \(stages.abortFlags ?? [:])")
        XCTAssertFalse(stages.stages.contains(5), "An aborted attempt must not reach preparation")
        XCTAssertNil(owner.hosting, "Idle work must yield to visible scrolling")
        XCTAssertNil(owner.warmup)
        scrolling.simulatingDeceleration = false
        owner.update(content: content, presented: false, reduceMotion: false, warmupContent: content, warmupKey: "structure")
        XCTAssertNil(owner.warmup, "Reports cannot repeatedly retry an aborted one-shot")
        await owner.stop().value
    }

    func testLiveOpeningBeforeIdleWarmupCancelsItAndUsesTheLayoutFallback() async throws {
        let stages = DispatcherStageLog()
        let previousObserver = CompanionDispatcherWarmupDiagnostics.observe
        CompanionDispatcherWarmupDiagnostics.observe = { stage, _ in stages.stages.append(stage) }
        defer { CompanionDispatcherWarmupDiagnostics.observe = previousObserver }
        let owner = CompanionDispatcherPresentationOwner()
        let root = UIViewController()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = root; window.makeKeyAndVisible()
        owner.anchor.frame = root.view.bounds; root.view.addSubview(owner.anchor)
        defer { window.isHidden = true; window.rootViewController = nil; previousKeyWindow?.makeKeyAndVisible() }
        let content = AnyView(Text("Cached conversation"))
        owner.update(content: content, presented: false, reduceMotion: false,
                     warmupContent: content, warmupKey: "cached-history")
        let warming = try XCTUnwrap(owner.warmup)
        owner.update(content: content, presented: true, reduceMotion: false)
        owner.reconcile()
        await warming.value
        XCTAssertTrue(warming.isCancelled)
        XCTAssertTrue(stages.stages.contains(6), "The live attempt must end through cancellation: \(stages.stages)")
        XCTAssertFalse(stages.stages.contains(5), "A cancelled attempt must not reach preparation")
        XCTAssertFalse(stages.stages.contains(8), "Cancelled before it started, the timer must never check")
        XCTAssertFalse(try XCTUnwrap(owner.hosting).view.isHidden)
        await owner.stop().value
    }

    func testLiveOpeningDuringRunningQuietChecksCancelsTheirTimer() async throws {
        let stages = DispatcherStageLog()
        let previousObserver = CompanionDispatcherWarmupDiagnostics.observe
        CompanionDispatcherWarmupDiagnostics.observe = { stage, _ in stages.stages.append(stage) }
        defer { CompanionDispatcherWarmupDiagnostics.observe = previousObserver }
        let owner = CompanionDispatcherPresentationOwner()
        let root = UIViewController()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = root; window.makeKeyAndVisible()
        owner.anchor.frame = root.view.bounds; root.view.addSubview(owner.anchor)
        defer { window.isHidden = true; window.rootViewController = nil; previousKeyWindow?.makeKeyAndVisible() }
        let content = AnyView(Text("Cached conversation"))
        owner.update(content: content, presented: false, reduceMotion: false,
                     warmupContent: content, warmupKey: "cached-history")
        let warming = try XCTUnwrap(owner.warmup)
        await waitForCondition(timeout: 5, "live quiet check running") { stages.stages.contains(8) }
        owner.update(content: content, presented: true, reduceMotion: false)
        owner.reconcile()
        await warming.value
        XCTAssertTrue(warming.isCancelled)
        XCTAssertTrue(stages.stages.contains(6), "The live attempt must end through cancellation: \(stages.stages)")
        XCTAssertFalse(stages.stages.contains(5), "A cancelled attempt must not reach preparation")
        XCTAssertFalse(stages.stages.contains(9), "Cancellation, not a later quiet check, must stop the timer")
        XCTAssertFalse(try XCTUnwrap(owner.hosting).view.isHidden)
        await owner.stop().value
    }

    func testLiveRetirementCancelsRunningQuietChecksWithoutRetainingTheOwner() async throws {
        let stages = DispatcherStageLog()
        let previousObserver = CompanionDispatcherWarmupDiagnostics.observe
        CompanionDispatcherWarmupDiagnostics.observe = { stage, _ in stages.stages.append(stage) }
        defer { CompanionDispatcherWarmupDiagnostics.observe = previousObserver }
        let root = UIViewController()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = root; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previousKeyWindow?.makeKeyAndVisible() }
        var owner: CompanionDispatcherPresentationOwner? = CompanionDispatcherPresentationOwner()
        let anchor = try XCTUnwrap(owner?.anchor)
        anchor.frame = root.view.bounds; root.view.addSubview(anchor)
        owner?.update(content: AnyView(Text("Hidden")), presented: false, reduceMotion: false,
                      warmupContent: AnyView(Text("Cached")), warmupKey: "cached-history")
        let warming = try XCTUnwrap(owner?.warmup)
        await waitForCondition(timeout: 5, "live quiet check running") { stages.stages.contains(8) }
        weak var released = owner
        await owner?.stop().value
        anchor.removeFromSuperview()
        owner = nil
        XCTAssertNil(released, "The running timer's callbacks must not retain the owner")
        await warming.value
        XCTAssertTrue(warming.isCancelled)
        XCTAssertTrue(stages.stages.contains(6), "The live attempt must end through cancellation: \(stages.stages)")
        XCTAssertFalse(stages.stages.contains(5), "A retired attempt must not reach preparation")
    }

    func testRenderOnlyWarmupKeepsTheDraftAndSavedReadingPositionAndDoesNotReadHistory() async throws {
        let service = DispatcherWarmupService()
        let store = CompanionStore(service: service)
        defer { store.shutdown() }
        let hosts = CompanionLargeCatalogFixture.hosts(hostCount: 1, projectsPerHost: 1, agentsPerProject: 1)
        store.apply(.hosts(hosts))
        let agent = try XCTUnwrap(hosts.first?.allAgents.first)
        await store.load(agent.id)
        XCTAssertEqual(service.historyReads, 1)
        store.setDraft("Keep my typed draft", for: agent.id)
        let saved = store.readingBookmark(for: agent.id)
        saved.position = CompanionReadingPosition(followsLatest: false)
        saved.position.entryID = "cached-message"; saved.position.offset = 40
        let before = saved.position
        let copy = CompanionReadingBookmark()
        copy.position = saved.position; copy.hasMounted = saved.hasMounted
        let controller = UIHostingController(rootView: NavigationStack {
            CompanionConversationView(store: store, agent: agent, isVisible: false,
                isPrewarming: true, readingBookmarkOverride: copy)
        })
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = controller; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previousKeyWindow?.makeKeyAndVisible() }
        controller.view.layoutIfNeeded()
        // Let the real mounted graph's tasks and reading layout run, not just its View initializer.
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(copy.hasMounted, "The cached transcript actually mounted")
        XCTAssertEqual(service.historyReads, 1, "A hidden render cannot authorize a canonical history read")
        XCTAssertEqual(service.settingsReads, 0)
        XCTAssertEqual(store.drafts[agent.id], "Keep my typed draft")
        XCTAssertEqual(saved.position, before)
        XCTAssertFalse(saved.hasMounted)
        XCTAssertNil(store.selection)
    }

    func testLiveIdleWarmupFinishesWithoutAwaitingOrEscalatingTheWarmupTask() async throws {
        let root = UIViewController()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = root; window.makeKeyAndVisible()
        let owner = CompanionDispatcherPresentationOwner()
        owner.anchor.frame = root.view.bounds; root.view.addSubview(owner.anchor)
        let prepared = expectation(description: "Idle full-size layout completed before the first open")
        let recorder = DispatcherInitialLayoutRecorder()
        recorder.didLayout = { [weak recorder] in
            recorder?.didLayout = nil
            prepared.fulfill()
        }
        defer { recorder.didLayout = nil; window.isHidden = true; window.rootViewController = nil; previousKeyWindow?.makeKeyAndVisible() }
        XCTAssertTrue(window.isKeyWindow, "Idle preparation requires a real key window")
        let content = AnyView(DispatcherInitialLayoutMarker(recorder: recorder).frame(maxWidth: .infinity, maxHeight: .infinity).ignoresSafeArea())
        owner.update(content: AnyView(Color.clear), presented: false, reduceMotion: false,
                     warmupContent: content, warmupKey: "cached-live-clock")
        // Awaiting owner.warmup.value would boost its priority and conceal the actual idle scheduling path.
        await fulfillment(of: [prepared], timeout: 3)
        XCTAssertTrue(window.isKeyWindow, "The fixture must remain eligible when the idle deadline fires")
        XCTAssertTrue(owner.hosting?.view.isHidden == true)
        XCTAssertTrue(owner.anchor.accessibilityElementsHidden)
        await owner.stop().value
    }

    /// #1069: the live quiet checks must keep time while the cooperative pool is saturated. When each 100 ms check
    /// suspended the `.background` task, its resume went through a low-QoS executor enqueue that the busy pool held
    /// back, so preparation missed the 3.5 s window (hosted iPad: one check completed, then none).
    func testLiveIdleWarmupKeepsItsQuietChecksOnTimeUnderABusyCooperativePool() async throws {
        let root = UIViewController()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = root; window.makeKeyAndVisible()
        let owner = CompanionDispatcherPresentationOwner()
        owner.anchor.frame = root.view.bounds; root.view.addSubview(owner.anchor)
        let recorder = DispatcherInitialLayoutRecorder()
        let prepared = DispatcherPreparedInstant()
        recorder.didLayout = { [weak recorder] in
            recorder?.didLayout = nil
            prepared.at = CACurrentMediaTime()
        }
        let content = AnyView(DispatcherInitialLayoutMarker(recorder: recorder).frame(maxWidth: .infinity, maxHeight: .infinity).ignoresSafeArea())
        // Diagnostics: each warm-up stage with its time, main-thread busy time, and a control chain of plain
        // main-queue callbacks covering the same 18 x 100 ms.
        let stages = DispatcherPauseRows()
        let stagesSince = CACurrentMediaTime()
        let previousObserver = CompanionDispatcherWarmupDiagnostics.observe
        CompanionDispatcherWarmupDiagnostics.observe = { stage, _ in stages.rows.append("s\(stage)@\(Int((CACurrentMediaTime() - stagesSince) * 1_000))") }
        defer { CompanionDispatcherWarmupDiagnostics.observe = previousObserver }
        let mainBusy = MainThreadBusyMeter()
        let control = MainQueueControlChain()
        let assertionWindow = 3.5
        // One non-yielding spinner per core occupies every cooperative thread for at most the assertion window.
        // Nothing after this point throws, so the spinners are always joined below; the defer also cancels them.
        let spinUntil = CACurrentMediaTime() + assertionWindow
        let spinners = (0..<ProcessInfo.processInfo.activeProcessorCount).map { _ in
            Task.detached(priority: .userInitiated) {
                while CACurrentMediaTime() < spinUntil, !Task.isCancelled {}
            }
        }
        defer {
            spinners.forEach { $0.cancel() }
            control.cancel()
            recorder.didLayout = nil; window.isHidden = true; window.rootViewController = nil; previousKeyWindow?.makeKeyAndVisible()
        }
        XCTAssertTrue(window.isKeyWindow, "Idle preparation requires a real key window")
        let updated = CACurrentMediaTime()
        mainBusy.start(); control.start(steps: 18, milliseconds: 100)
        owner.update(content: AnyView(Color.clear), presented: false, reduceMotion: false,
                     warmupContent: content, warmupKey: "cached-busy-pool")
        // Any wait here would resume through the same saturated pool, so join the spinners at the window's end; the
        // preparation timestamp is taken on the main thread as it happens.
        for spinner in spinners { await spinner.value }
        mainBusy.stop()
        let elapsed = prepared.at.map { $0 - updated }
        print("DISPATCHER_WARMUP_BUSY_POOL spinners=\(spinners.count) preparedAfterMS=\(elapsed.map { String(Int($0 * 1_000)) } ?? "none") " +
              "\(control.summary(since: updated)) mainBusy[\(mainBusy.summary)] \(stages.rows.joined(separator: " "))")
        XCTAssertLessThan(try XCTUnwrap(elapsed, "Idle preparation did not complete under a busy cooperative pool"), assertionWindow)
        XCTAssertTrue(owner.hosting?.view.isHidden == true)
        await owner.stop().value
    }

    func testWarmedConversationStartsItsPerformanceLeaseWhenOpened() async throws {
        let service = DispatcherWarmupService()
        let store = CompanionStore(service: service)
        let hosts = CompanionLargeCatalogFixture.hosts(hostCount: 1, projectsPerHost: 1, agentsPerProject: 1)
        store.apply(.hosts(hosts))
        let agent = try XCTUnwrap(hosts.first?.allAgents.first)
        await store.load(agent.id)
        let phase = DispatcherWarmupTestPhase()
        let source = AnnexTelemetry.shared
        let retiredLease = CompanionChatPerformance.start(target: agent.id)
        CompanionChatPerformance.stop(retiredLease)
        source.setEnabled(true)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        window.rootViewController = UIHostingController(rootView: DispatcherWarmupConversationFixture(store: store, agent: agent, phase: phase)
            .environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKeyAndVisible(); store.shutdown(); source.setEnabled(false) }
        try await Task.sleep(for: .milliseconds(200))
        _ = source.drainSummaries()
        CompanionChatPerformance.edit(target: agent.id, messageCount: 1)
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        XCTAssertNil(source.drainSummaries().first { $0.operation == .composerEditTurnDelay })
        phase.prewarming = false
        try await Task.sleep(for: .milliseconds(200))
        CompanionChatPerformance.edit(target: agent.id, messageCount: 1)
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        XCTAssertEqual(source.drainSummaries().first { $0.operation == .composerEditTurnDelay }?.count, 1,
                       "A warm-to-open transition must restart the performance task")
    }

    func testCachedRootWarmupPreservesUnreadDispatcherBadge() async throws {
        try await assertCachedRootWarmupPreservesUnreadDispatcherBadge()
    }

    func testCachedRootWarmupPreservesUnreadDispatcherBadgeInSidebar() async throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "The tab sidebar is an iPad layout")
        try await assertCachedRootWarmupPreservesUnreadDispatcherBadge(showsSidebar: true)
    }

    private func assertCachedRootWarmupPreservesUnreadDispatcherBadge(showsSidebar: Bool = false) async throws {
        let timeline = DispatcherWarmupTimeline()
        let previousObserver = CompanionDispatcherWarmupDiagnostics.observe
        CompanionDispatcherWarmupDiagnostics.observe = { stage, flags in timeline.record(stage, flags) }
        defer {
            CompanionDispatcherWarmupDiagnostics.observe = previousObserver
            timeline.stopMetering()
        }
        let service = DispatcherWarmupService()
        let store = CompanionStore(service: service)
        let hosts = CompanionPreviewService.hosts(now: Date(), dispatcher: true)
        store.apply(.hosts(hosts))
        let target = CompanionPreviewService.dispatcherTarget
        await store.load(target)
        let suite = "DispatcherWarmupUnread.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let preferences = CompanionPreferences(defaults: defaults)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        let content = CompanionRootView(store: store, preferences: preferences, onPair: {}, onSettings: {})
        // Hold idle preparation until the mounted native tab has displayed the unread badge.
        let root = UIHostingController(rootView: content.environment(\.scenePhase, .inactive))
        window.rootViewController = root; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKeyAndVisible(); store.shutdown(); defaults.removePersistentDomain(forName: suite) }
        func tabController(_ controller: UIViewController) -> UITabBarController? {
            (controller as? UITabBarController) ?? controller.children.lazy.compactMap { tabController($0) }.first
        }
        func dispatcherItem() -> UITabBarItem? {
            tabController(root)?.viewControllers?.first { $0.tabBarItem.title == "Dispatcher" }?.tabBarItem
        }
        // sidebarAdaptable mounts a floating bar on iPad, not a UITabBar in this hierarchy.
        // Read each child controller's native item, shared by the bar and sidebar, once installed.
        for _ in 0..<250 where dispatcherItem() == nil { try await Task.sleep(for: .milliseconds(20)) }
        let tabs = try XCTUnwrap(tabController(root))
        _ = try XCTUnwrap(dispatcherItem())
        if showsSidebar {
            tabs.mode = .tabSidebar
            tabs.sidebar.isHidden = false
            root.view.layoutIfNeeded()
            XCTAssertFalse(tabs.sidebar.isHidden)
        }
        store.apply(.upsert(target, .message(.init(id: "unread-arrival", role: .assistant, text: "New cached reply", timestamp: Date())), sequence: 2))
        for _ in 0..<250 where dispatcherItem()?.badgeValue != "1" { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(try XCTUnwrap(dispatcherItem()).badgeValue, "1")
        // The real root owns both the native warm-up and the unread checkpoint. Require
        // actual preparation so a skipped warm-up cannot make this assertion vacuously pass.
        func preparedController(_ controller: UIViewController) -> UIHostingController<AnyView>? {
            if let hosting = controller as? UIHostingController<AnyView>, hosting.viewIfLoaded?.isHidden == true { return hosting }
            return controller.children.lazy.compactMap { preparedController($0) }.first
        }
        XCTAssertNil(preparedController(root))
        XCTAssertTrue(window.isKeyWindow, "The mounted fixture must be eligible for idle preparation")
        timeline.mark("active")
        root.rootView = content.environment(\.scenePhase, .active)
        // Wait for the warm-up's own outcome: prepared, or an aborted quiet check that never retries.
        await waitForCondition(timeout: 5, "idle warm-up prepared or aborted") { timeline.finished }
        print("DISPATCHER_WARMUP_TIMELINE \(timeline.summary)")
        XCTAssertTrue(timeline.prepared, "Idle warm-up did not prepare: \(timeline.summary)")
        XCTAssertNotNil(preparedController(root))
        XCTAssertTrue(window.isKeyWindow, "The fixture must stay eligible through preparation")
        // Re-read the currently installed tab, since SwiftUI may replace native tab objects.
        XCTAssertEqual(try XCTUnwrap(dispatcherItem()).badgeValue, "1", "Hidden preparation cannot acknowledge an unread reply")
        if showsSidebar { XCTAssertFalse(tabs.sidebar.isHidden) }
        XCTAssertNil(store.selection)
        XCTAssertEqual(service.historyReads, 1)
    }

    func testRenderOnlyPreparationPreservesExplicitlyLoadedFileDetails() async throws {
        let service = DispatcherWarmupService()
        let store = CompanionStore(service: service)
        var hosts = CompanionPreviewService.hosts(now: Date(), dispatcher: true)
        hosts[0].richContentAvailable = true
        store.apply(.hosts(hosts))
        let target = CompanionPreviewService.dispatcherTarget
        await store.load(target)
        let phase = DispatcherWarmupTestPhase()
        phase.prewarming = false
        let details = DispatcherWarmupDetailsRecorder()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        window.rootViewController = UIHostingController(rootView: DispatcherWarmupDetailsFixture(store: store, target: target, phase: phase, recorder: details))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKeyAndVisible(); store.shutdown() }
        for _ in 0..<100 where details.presenter == nil { try await Task.sleep(for: .milliseconds(10)) }
        let file = CompanionContentReference.file("/tmp/cached/readme.md")
        await details.presenter?.loadDetails(file)
        for _ in 0..<100 where details.status == nil { try await Task.sleep(for: .milliseconds(10)) }
        let saved = try XCTUnwrap(details.status)
        XCTAssertEqual(service.contentReads, 1)
        phase.prewarming = true
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(details.renderOnly)
        await details.presenter?.loadDetails(file)
        XCTAssertEqual(service.contentReads, 1, "A hidden render cannot fetch file details")
        XCTAssertEqual(details.status, saved, "Already displayed metadata must not be replaced or cleared")
    }

    func testPlatformDurationAndRelativeDelayBothResume() async {
        let duration = expectation(description: "Task.sleep(for: 10ms) resumed")
        let relative = expectation(description: "Task.sleep(nanoseconds: 10ms) resumed")
        let wrapped = expectation(description: "AnnexClock.live.sleep(10ms) resumed")
        let first = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(10)); duration.fulfill() } catch { }
        }
        let second = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 10_000_000); relative.fulfill() } catch { }
        }
        let third = Task { @MainActor in
            do { try await ClubhouseGo.AnnexClock.live.sleep(.milliseconds(10)); wrapped.fulfill() } catch { }
        }
        defer { first.cancel(); second.cancel(); third.cancel() }
        await fulfillment(of: [duration, relative, wrapped], timeout: 2)
    }

    private func assertFirstLayout(reduceMotion: Bool) async throws {
        let root = UIViewController()
        root.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = root.view.bounds
        window.rootViewController = root; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previousKeyWindow?.makeKeyAndVisible() }
        let owner = CompanionDispatcherPresentationOwner()
        owner.anchor.frame = root.view.bounds
        root.view.addSubview(owner.anchor)
        let recorder = DispatcherInitialLayoutRecorder()
        // Admit synchronously on the real window before yielding to a display commit. This
        // observes native layout readiness, without racing the run loop's automatic layout.
        owner.update(content: AnyView(DispatcherInitialLayoutMarker(recorder: recorder)
            .frame(maxWidth: .infinity, maxHeight: .infinity).ignoresSafeArea()),
            presented: true, reduceMotion: reduceMotion)
        owner.reconcile()
        let controller = try XCTUnwrap(owner.hosting)
        XCTAssertTrue(controller.parent === root)
        let viewport = owner.anchor.bounds.size
        XCTAssertGreaterThan(viewport.width, 0)
        XCTAssertGreaterThan(viewport.height, 0)
        XCTAssertTrue(recorder.sizes.contains(viewport),
                      "The first animation must start with laid-out content, without depending on its first display callback")
        XCTAssertEqual(owner.transitionKind, reduceMotion ? "crossFade" : "zoom")
        await owner.stop().value
    }
}

@MainActor private final class DispatcherInitialLayoutRecorder {
    var sizes: [CGSize] = []
    var didLayout: (@MainActor () -> Void)?
    nonisolated deinit {}
}

@MainActor private struct DispatcherInitialLayoutMarker: UIViewRepresentable {
    let recorder: DispatcherInitialLayoutRecorder
    func makeUIView(context: Context) -> DispatcherInitialLayoutMarkerView {
        DispatcherInitialLayoutMarkerView(recorder: recorder)
    }
    func updateUIView(_ view: DispatcherInitialLayoutMarkerView, context: Context) {}
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: DispatcherInitialLayoutMarkerView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }
}

@MainActor private final class DispatcherInitialLayoutMarkerView: UIView {
    let recorder: DispatcherInitialLayoutRecorder
    init(recorder: DispatcherInitialLayoutRecorder) {
        self.recorder = recorder
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError("Test marker is created programmatically") }
    override func layoutSubviews() {
        super.layoutSubviews()
        recorder.sizes.append(bounds.size)
        recorder.didLayout?()
    }
    nonisolated deinit {}
}

@MainActor private final class DispatcherWarmupService: CompanionService {
    var historyReads = 0
    var settingsReads = 0
    var contentReads = 0
    nonisolated deinit {}
    func events() -> AsyncStream<CompanionEvent> { AsyncStream { $0.finish() } }
    func history(for target: CompanionTarget) async throws -> CompanionHistory {
        historyReads += 1
        return .init(items: [.message(.init(id: "cached-message", role: .assistant, text: "A cached reply", timestamp: Date()))], lastSequence: 1, sessionID: "cached", contentRoots: .init(paths: ["/tmp/cached"]))
    }
    func settings(for target: CompanionTarget) async throws -> CompanionAgentSettings {
        settingsReads += 1
        throw CompanionServiceError.unavailable("Warmup cannot read settings")
    }
    func resolveLink(_ href: String, target: CompanionTarget) async throws -> CompanionLinkTarget {
        .file(path: href, name: "readme.md", kind: "text", size: 5)
    }
    func content(_ reference: CompanionContentReference, target: CompanionTarget) async throws -> CompanionContent {
        contentReads += 1
        return CompanionContent(kind: "text", name: "readme.md", size: 5, text: "hello")
    }
    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt { XCTFail("No send during warmup"); return .init(clientCommandID: request.clientCommandID) }
    func cancel(_ target: CompanionTarget, clientCommandID: String) async throws { XCTFail("No cancel during warmup") }
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws { XCTFail("No answer during warmup") }
    func spawn(_ request: CompanionSpawnRequest) async throws -> CompanionCommandReceipt { XCTFail("No spawn during warmup"); return .init(clientCommandID: request.clientCommandID) }
    func reconnect(hostID: String) async {}
}

@MainActor private final class DispatcherWarmupScrollView: UIScrollView {
    var simulatingDeceleration = true
    override var isDecelerating: Bool { simulatingDeceleration }
    nonisolated deinit {}
}

@MainActor @Observable private final class DispatcherWarmupTestPhase {
    var prewarming = true
    nonisolated deinit {}
}
@MainActor private struct DispatcherWarmupConversationFixture: View {
    let store: CompanionStore
    let agent: CompanionAgent
    @Bindable var phase: DispatcherWarmupTestPhase
    var body: some View {
        NavigationStack {
            CompanionConversationView(store: store, agent: agent, isVisible: !phase.prewarming, isPrewarming: phase.prewarming)
        }
    }
}
@MainActor private final class DispatcherWarmupDetailsRecorder {
    var presenter: CompanionContentPresenter?
    var status: String?
    var renderOnly = false
    nonisolated deinit {}
}
@MainActor private struct DispatcherWarmupDetailsFixture: View {
    let store: CompanionStore
    let target: CompanionTarget
    @Bindable var phase: DispatcherWarmupTestPhase
    let recorder: DispatcherWarmupDetailsRecorder
    var body: some View {
        DispatcherWarmupDetailsProbe(renderOnly: phase.prewarming, recorder: recorder)
            .companionContentPreviews(store: store, target: target, renderOnly: phase.prewarming)
    }
}
@MainActor private struct DispatcherWarmupDetailsProbe: View {
    @Environment(\.companionContentPresenter) private var presenter
    let renderOnly: Bool
    let recorder: DispatcherWarmupDetailsRecorder
    var body: some View {
        Color.clear
            .task(id: renderOnly) { recorder.presenter = presenter; recorder.renderOnly = renderOnly }
            .onChange(of: presenter?.details[CompanionContentReference.file("/tmp/cached/readme.md").id]?.status, initial: true) { _, status in
                recorder.status = status
            }
    }
}

/// Each idle warm-up stage with its offset from the test's start, so a failure shows where the time went.
@MainActor private final class DispatcherWarmupTimeline {
    private let start = CACurrentMediaTime()
    private var rows: [String] = []
    private(set) var prepared = false
    private(set) var aborted = false
    var finished: Bool { prepared || aborted }

    private let mainBusy = MainThreadBusyMeter()
    var summary: String { (rows + ["mainBusy[\(mainBusy.summary)]"]).joined(separator: " ") }

    /// Marks a point in the timeline, restarts the outcome latches so only stages after it can end a wait, and
    /// starts metering main-thread busy time.
    func mark(_ label: String) {
        prepared = false; aborted = false
        rows.append("\(label)@\(elapsedMS)")
        mainBusy.start()
    }

    func stopMetering() { mainBusy.stop() }

    func record(_ stage: Int, _ flags: [String: Bool]) {
        if stage == 3 { prepared = true }
        if stage == 9 { aborted = true }
        let shown = flags.keys.sorted().map { flags[$0] == true ? $0 : "!" + $0 }.joined(separator: ",")
        rows.append("s\(stage)[\(shown)]@\(elapsedMS)")
    }

    private var elapsedMS: Int { Int((CACurrentMediaTime() - start) * 1_000) }
}

/// When the idle warm-up first laid out its hidden content.
@MainActor private final class DispatcherPreparedInstant {
    var at: CFTimeInterval?
}

/// Main-thread busy time from main run-loop wake-ups: total awake time and the longest single awake stretch.
@MainActor private final class MainThreadBusyMeter {
    private var observers: [CFRunLoopObserver] = []
    private var awakeSince: CFTimeInterval?
    private var totalMS = 0.0
    private var longestMS = 0.0
    var summary: String { "total=\(Int(totalMS))ms,longest=\(Int(longestMS))ms" }

    /// Wake-up is observed first (order 0) and sleep last (CFIndex.max), so Core Animation's beforeWaiting
    /// commit (order 2,000,000) and other late observers count as busy.
    func start() {
        guard observers.isEmpty else { return }
        awakeSince = CACurrentMediaTime()
        for (activity, order) in [(CFRunLoopActivity.afterWaiting, CFIndex(0)), (.beforeWaiting, CFIndex.max)] {
            let observer = CFRunLoopObserverCreateWithHandler(nil, activity.rawValue, true, order) { [weak self] _, activity in
                MainActor.assumeIsolated { self?.note(activity) }
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
            observers.append(observer!)
        }
    }

    func stop() {
        guard !observers.isEmpty else { return }
        note(.beforeWaiting)
        for observer in observers { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        observers = []
    }

    private func note(_ activity: CFRunLoopActivity) {
        let now = CACurrentMediaTime()
        if activity == .afterWaiting { awakeSince = now; return }
        guard let since = awakeSince else { return }
        let stretch = (now - since) * 1_000
        totalMS += stretch; longestMS = max(longestMS, stretch); awakeSince = nil
    }
}

/// Plain main-queue callbacks with no task suspension, as a control for the warm-up's pauses.
@MainActor private final class MainQueueControlChain {
    private(set) var finishedAt: CFTimeInterval?
    private(set) var completedSteps = 0
    private(set) var lastStepAt: CFTimeInterval?
    private var remaining = 0
    private var milliseconds = 0
    private var cancelled = false

    func start(steps: Int, milliseconds: Int) {
        remaining = steps; self.milliseconds = milliseconds; step()
    }

    /// Stops the chain so a late step cannot fire into a later test.
    func cancel() { cancelled = true }

    func summary(since start: CFTimeInterval) -> String {
        func ms(_ time: CFTimeInterval?) -> String { time.map { String(Int(($0 - start) * 1_000)) } ?? "none" }
        return "controlChainMS=\(ms(finishedAt)) controlSteps=\(completedSteps) controlLastStepMS=\(ms(lastStepAt))"
    }

    private func step() {
        guard !cancelled else { return }
        guard remaining > 0 else { finishedAt = CACurrentMediaTime(); return }
        remaining -= 1
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(milliseconds)) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.cancelled else { return }
                self.completedSteps += 1; self.lastStepAt = CACurrentMediaTime()
                self.step()
            }
        }
    }
}

/// Diagnostic rows recorded during one test.
@MainActor private final class DispatcherPauseRows {
    var rows: [String] = []
}

/// Warm-up diagnostic stages recorded during one test.
@MainActor private final class DispatcherStageLog {
    var stages: [Int] = []
    var abortFlags: [String: Bool]?
    var finished = false
}
