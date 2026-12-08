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

    func testCachedRootWarmupKeepsDispatcherBadgeRendered() async throws {
        try await assertCachedRootWarmupPreservesUnreadDispatcherBadge(checksRenderedBadge: true)
    }

    private func assertCachedRootWarmupPreservesUnreadDispatcherBadge(showsSidebar: Bool = false, checksRenderedBadge: Bool = false) async throws {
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
        // UIKit can keep a badge label mounted without painting it (the pinned iPad
        // search-role item). Require the native red badge pixels beneath each glyph.
        func snapshot() -> UIImage {
            UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
        }
        func containsBadgePixels(_ frame: CGRect, image: CGImage) -> Bool {
            let scale = CGFloat(image.width) / window.bounds.width
            let pixels = CGRect(x: frame.minX * scale, y: frame.minY * scale,
                                width: frame.width * scale, height: frame.height * scale).integral
            guard let crop = image.cropping(to: pixels) else { return false }
            let width = crop.width, height = crop.height
            let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            var rgba = [UInt8](repeating: 0, count: width * height * 4)
            return rgba.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) -> Bool in
                guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                    bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: bitmapInfo) else { return false }
                context.draw(crop, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
                let channels = bytes.bindMemory(to: UInt8.self)
                var red = 0
                for offset in stride(from: 0, to: channels.count, by: 4) {
                    let r = Int(channels[offset]), g = Int(channels[offset + 1]), b = Int(channels[offset + 2])
                    if r > 180 && r > g + 60 && r > b + 60 { red += 1 }
                }
                return red > width * height / 4
            }
        }
        func renderedBadgeCount(_ view: UIView, clippedTo clip: CGRect, image: CGImage) -> Int {
            guard !view.isHidden, view.alpha > 0.01, view.layer.opacity > 0.01 else { return 0 }
            let frame = view.convert(view.bounds, to: window)
            let childClip = view.clipsToBounds ? clip.intersection(frame) : clip
            guard !childClip.isNull else { return 0 }
            let visible = clip.intersection(frame)
            let badge = (view as? UILabel)?.text == "1" && !frame.isEmpty &&
                visible.width >= frame.width - 0.5 && visible.height >= frame.height - 0.5 &&
                containsBadgePixels(frame, image: image)
            return (badge ? 1 : 0) + view.subviews.reduce(0) { $0 + renderedBadgeCount($1, clippedTo: childClip, image: image) }
        }
        func badgeCount() -> Int {
            guard let image = snapshot().cgImage else { return 0 }
            return renderedBadgeCount(root.view, clippedTo: window.bounds, image: image)
        }
        func captureBadges(_ name: String) {
            let attachment = XCTAttachment(image: snapshot())
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        if checksRenderedBadge {
            for _ in 0..<100 where badgeCount() != 1 { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertEqual(badgeCount(), 1, "The fixture begins with only the visible Needs you badge")
        }
        store.apply(.upsert(target, .message(.init(id: "unread-arrival", role: .assistant, text: "New cached reply", timestamp: Date())), sequence: 2))
        for _ in 0..<250 where dispatcherItem()?.badgeValue != "1" { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(try XCTUnwrap(dispatcherItem()).badgeValue, "1")
        if checksRenderedBadge {
            for _ in 0..<100 where badgeCount() != 2 { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertEqual(badgeCount(), 2, "Both Needs you and Dispatcher must visibly render their unread badges")
            captureBadges("Unread Dispatcher badge before cached warmup")
        }
        // The real root owns both the native warm-up and the unread checkpoint. Require
        // actual preparation so a skipped warm-up cannot make this assertion vacuously pass.
        func preparedController(_ controller: UIViewController) -> UIHostingController<AnyView>? {
            if let hosting = controller as? UIHostingController<AnyView>, hosting.viewIfLoaded?.isHidden == true { return hosting }
            return controller.children.lazy.compactMap { preparedController($0) }.first
        }
        XCTAssertNil(preparedController(root))
        XCTAssertTrue(window.isKeyWindow, "The mounted fixture must be eligible for idle preparation")
        root.rootView = content.environment(\.scenePhase, .active)
        for _ in 0..<50 where preparedController(root) == nil { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertNotNil(preparedController(root))
        XCTAssertTrue(window.isKeyWindow, "The fixture must stay eligible through preparation")
        // Re-read the currently installed tab, since SwiftUI may replace native tab objects.
        XCTAssertEqual(try XCTUnwrap(dispatcherItem()).badgeValue, "1", "Hidden preparation cannot acknowledge an unread reply")
        if showsSidebar { XCTAssertFalse(tabs.sidebar.isHidden) }
        if checksRenderedBadge {
            XCTAssertEqual(badgeCount(), 2, "Hidden preparation must preserve the rendered Dispatcher badge")
            captureBadges("Unread Dispatcher badge after cached warmup")
        }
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
