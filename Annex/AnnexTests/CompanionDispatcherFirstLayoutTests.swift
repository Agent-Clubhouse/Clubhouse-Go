import XCTest
import SwiftUI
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
        owner.update(content: content, presented: false, reduceMotion: false,
                     warmupContent: content, warmupKey: "cached-history")
        for _ in 0..<100 where clock.sleeperCount == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(clock.sleeperCount, 1)
        clock.advance(by: .seconds(2))
        await owner.warmup?.value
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
        for _ in 0..<100 where clock.sleeperCount == 0 { try await Task.sleep(for: .milliseconds(10)) }
        clock.advance(by: .seconds(2)); await owner.warmup?.value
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
    nonisolated deinit {}
    func events() -> AsyncStream<CompanionEvent> { AsyncStream { $0.finish() } }
    func history(for target: CompanionTarget) async throws -> CompanionHistory {
        historyReads += 1
        return .init(items: [.message(.init(id: "cached-message", role: .assistant, text: "A cached reply", timestamp: Date()))], lastSequence: 1, sessionID: "cached")
    }
    func settings(for target: CompanionTarget) async throws -> CompanionAgentSettings {
        settingsReads += 1
        throw CompanionServiceError.unavailable("Warmup cannot read settings")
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
