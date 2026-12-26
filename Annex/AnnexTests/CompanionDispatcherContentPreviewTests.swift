import XCTest
import SwiftUI
import AVKit
import AnnexTestSupport
import ClubhouseTransport
@testable import ClubhouseGo

/// #1058: a preview sheet opened from Dispatcher chat must survive `CompanionRootView` body evaluations
/// and rotation (which replace `CompanionDispatcherPresentation`'s child `UIHostingController.rootView`),
/// while still dismissing when rich-content availability or permission scope changes.
@MainActor final class CompanionDispatcherContentPreviewTests: XCTestCase {
    private var teardown: [() -> Void] = []
    override func tearDown() { teardown.reversed().forEach { $0() }; teardown = []; super.tearDown() }

    @Observable final class RootChurn {
        nonisolated deinit {}
        var tick = 0
        var size = CGSize(width: 393, height: 852)
    }

    private struct HostedRoot: View {
        let churn: RootChurn
        let store: CompanionStore
        let preferences: CompanionPreferences
        let presenterProbe: @MainActor (CompanionTarget, CompanionContentPresenter) -> Void
        let mediaProbe: CompanionMediaLoadProbe

        var body: some View {
            // Reading `churn.tick` mirrors real host/catalog/reply updates that re-evaluate CompanionRootView.
            let tick = churn.tick
            CompanionRootView(store: store, preferences: preferences, onPair: {}, onSettings: {},
                              pairedHostIDs: Set(store.hosts.map(\.id)), externalLaunchReady: true)
                .background(Color.clear.opacity(Double(tick % 2) * 0.001))
                .environment(\.scenePhase, .active)
                .environment(\.companionContentPresenterProbe, presenterProbe)
                .environment(\.companionMediaLoadProbe, mediaProbe)
        }
    }

    private struct LifecycleOutcome {
        var readsBefore: Int
        var readsAfter: Int
        var playableBefore: Int
        var playableAfter: Int
        var playerIdentityChanged: Bool
        var controllerIdentityChanged: Bool
        var missingPlayerSamples: Int
    }

    private func steadyClip() async throws -> Data {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("go-1058-steady-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        try await CompanionMediaSyntheticFixtures.steadyH264(frames: 60, to: file)
        return try Data(contentsOf: file)
    }

    private func makeDispatcherStore(clip: Data) async throws -> (CompanionMediaRouteService, CompanionStore, CompanionPreferences, [CompanionHost]) {
        let service = CompanionMediaRouteService()
        service.contents["video"] = CompanionContent(kind: "video", name: "steady.mp4", mimeType: "video/mp4", size: clip.count, bytes: clip)
        let store = CompanionStore(service: service)
        let target = CompanionPreviewService.dispatcherTarget
        var hosts = CompanionPreviewService.hosts(now: .now, dispatcher: true)
        let index = try XCTUnwrap(hosts.firstIndex { $0.id == target.hostID })
        hosts[index].richContentAvailable = true
        hosts[index].contentPermissionScope = "scope-1058"
        store.apply(.hosts(hosts))
        await store.load(target)
        let suite = "companion-1058-\(UUID().uuidString)"
        UserDefaults.standard.removePersistentDomain(forName: suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let preferences = CompanionPreferences(defaults: defaults)
        preferences.lastTab = .dispatcher
        teardown.append {
            store.shutdown()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        return (service, store, preferences, hosts)
    }

    private func mountDispatcher(store: CompanionStore, preferences: CompanionPreferences, churn: RootChurn,
                                 mediaProbe: CompanionMediaLoadProbe,
                                 file: StaticString = #filePath, line: UInt = #line) async throws
        -> (UIWindow, UIViewController, CompanionContentPresenter) {
        let dispatcherTarget = CompanionPreviewService.dispatcherTarget
        var appeared = false
        var capturedPresenter: CompanionContentPresenter?
        // Stage zero is the owner update behind the representable's ready guard.
        var presentation: [String: Bool]?
        let previous = CompanionDispatcherWarmupDiagnostics.observe
        CompanionDispatcherWarmupDiagnostics.observe = { stage, flags in
            if stage == 0 { presentation = flags }
            previous?(stage, flags)
        }
        defer { CompanionDispatcherWarmupDiagnostics.observe = previous }
        let host = HostedRoot(churn: churn, store: store, preferences: preferences,
                              presenterProbe: { target, presenter in
                                  if target == dispatcherTarget { capturedPresenter = presenter }
                              },
                              mediaProbe: mediaProbe)
            .onAppear { appeared = true }
        let (window, controller, close) = try CompanionMediaRouteHarness.host(host, size: churn.size)
        teardown.append(close)

        func waitForMount(_ phase: String, _ condition: @escaping @MainActor () -> Bool) async throws {
            if condition() { return }
            let start = ContinuousClock.now
            let outcome = await MainQueueConditionPoll.run(timeout: 10, condition)
            guard outcome != .met else { return }
            let elapsed = Int((ContinuousClock.now - start) / .milliseconds(1))
            _ = try XCTUnwrap(nil as Bool?, """
                Dispatcher \(phase) \(outcome) after \(elapsed) ms (appeared=\(appeared), isKeyWindow=\(window.isKeyWindow), \
                attached=\(controller.viewIfLoaded?.window === window), size=\(controller.viewIfLoaded?.bounds.size ?? .zero), \
                dispatcherPresentationReady=\(presentation != nil), \
                active=\(presentation?["active"] == true), presented=\(presentation?["presented"] == true), \
                children=\(controller.children.count), capturedPresenter=\(capturedPresenter != nil))
                """, file: file, line: line)
        }

        // Cold root appearance and publication by the child are distinct milestones (#1225, #1325).
        try await waitForMount("root appearance") {
            appeared && controller.viewIfLoaded?.window === window && !controller.view.bounds.isEmpty
        }
        try await waitForMount("chat presenter publication") { capturedPresenter != nil }
        return (window, controller, try XCTUnwrap(capturedPresenter, file: file, line: line))
    }

    private func runLifecycle() async throws -> LifecycleOutcome {
        let clip = try await steadyClip()
        let (service, store, preferences, initialHosts) = try await makeDispatcherStore(clip: clip)
        let churn = RootChurn()
        var playableCount = 0
        let mediaProbe = CompanionMediaLoadProbe(finished: { outcome in
            if case .playable = outcome { playableCount += 1 }
        })
        let (window, controller, presenter) = try await mountDispatcher(
            store: store, preferences: preferences, churn: churn, mediaProbe: mediaProbe)
        presenter.open(.image("video"))

        func currentControllers() -> [AVPlayerViewController] {
            CompanionMediaRouteHarness.playerViewControllers(from: controller)
        }
        func currentPlayer() -> AVPlayer? {
            currentControllers().first?.player ?? CompanionMediaRouteHarness.playerLayers(in: window.layer).first?.player
        }

        let loaded = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(15)) {
            playableCount >= 1 && currentPlayer()?.currentItem != nil
        }
        XCTAssertTrue(loaded, "The Dispatcher preview must load the synthetic MP4 once")
        let originalPlayer = ObjectIdentifier(try XCTUnwrap(currentPlayer()))
        let originalController = currentControllers().first.map { ObjectIdentifier($0) }
        let readsBefore = service.contentReads
        let playableBefore = playableCount

        var hosts = initialHosts
        var playerChanged = false
        var controllerChanged = false
        var missingSamples = 0
        let sizes = [CGSize(width: 393, height: 852), CGSize(width: 852, height: 393)]

        // Drive 20 real root body evaluations + host status updates + portrait/landscape size changes
        // while the preview sheet stays open over Dispatcher chat.
        for step in 1...20 {
            churn.tick = step
            let nextSize = sizes[step % sizes.count]
            churn.size = nextSize
            window.frame = CGRect(origin: .zero, size: nextSize)
            window.layoutIfNeeded()
            if !hosts[0].projects.isEmpty, !hosts[0].projects[0].agents.isEmpty {
                hosts[0].projects[0].agents[0].subtitle = "Tick \(step)"
                store.apply(.hosts(hosts))
            }
            try await Task.sleep(for: .milliseconds(35))
            let player = currentPlayer()
            if let player {
                if ObjectIdentifier(player) != originalPlayer { playerChanged = true }
            } else {
                missingSamples += 1
            }
            if let vc = currentControllers().first, let originalController, ObjectIdentifier(vc) != originalController {
                controllerChanged = true
            }
        }
        // Give any delayed reload triggered by the last step time to land.
        try await Task.sleep(for: .milliseconds(150))

        return LifecycleOutcome(readsBefore: readsBefore, readsAfter: service.contentReads,
                                playableBefore: playableBefore, playableAfter: playableCount,
                                playerIdentityChanged: playerChanged, controllerIdentityChanged: controllerChanged,
                                missingPlayerSamples: missingSamples)
    }

    private func dispatcherAfterPolling(in container: UIView, content: AnyView) async throws -> CompanionDispatcherPresentationOwner {
        let time = AnnexManualClock()
        let start = time.now
        let clock = AnnexClock(now: { time.now }, sleep: { @concurrent delay in time.advance(by: delay) })
        let owner = CompanionDispatcherPresentationOwner(clock: clock)
        owner.anchor.frame = container.bounds
        container.addSubview(owner.anchor)
        owner.update(content: content, presented: true, reduceMotion: true)
        try await waitUntilMet("detached Dispatcher polling to finish") { owner.scheduled == nil }
        XCTAssertEqual(time.now.timeIntervalSince(start), 120 * 0.016, accuracy: 0.001)
        XCTAssertNil(owner.hosting)
        return owner
    }

    func testLateWindowAttachmentMountsDispatcherAfterPollingEndsWithoutAnotherUpdate() async throws {
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        var appeared = false
        let content = AnyView(Text("Dispatcher").onAppear { appeared = true })
        let owner = try await dispatcherAfterPolling(in: container, content: content)
        // Attach only the ancestor. SwiftUI sends no second update to the anchor (#1325).
        let (window, root, close) = try CompanionMediaRouteHarness.host(controller: UIViewController())
        defer { close() }
        root.view.addSubview(container)
        try await waitUntilMet("Dispatcher to appear on late window attachment") {
            appeared && owner.animator == nil
        }
        let hosting = try XCTUnwrap(owner.hosting)
        XCTAssertTrue(hosting.parent === root)
        XCTAssertTrue(hosting.view.window === window)
        XCTAssertFalse(hosting.view.isHidden)
        XCTAssertTrue(hosting.view.isUserInteractionEnabled)
        await owner.stop().value
        XCTAssertNil(hosting.parent)
    }

    func testLateParentAfterWindowAttachmentMountsDispatcherOnLayout() async throws {
        // Keep the real window attached while delaying the controller in the responder chain.
        final class Container: UIView {
            var parentReady = false
            override var next: UIResponder? { parentReady ? super.next : nil }
        }
        let (window, root, close) = try CompanionMediaRouteHarness.host(controller: UIViewController())
        defer { close() }
        let container = Container(frame: root.view.bounds)
        root.view.addSubview(container)
        let owner = try await dispatcherAfterPolling(in: container, content: AnyView(Text("Dispatcher")))
        XCTAssertTrue(owner.anchor.window === window)
        container.parentReady = true
        owner.anchor.setNeedsLayout()
        owner.anchor.layoutIfNeeded()
        try await waitUntilMet("Dispatcher to mount after parent attachment") { owner.hosting?.parent === root }
        await owner.stop().value
    }

    func testSuspensionDisarmsLateWindowAttachment() async throws {
        let parent = UIViewController()
        let content = AnyView(Text("Dispatcher"))
        let owner = try await dispatcherAfterPolling(in: parent.view, content: content)
        owner.update(content: content, presented: true, reduceMotion: true, active: false)
        let (window, root, close) = try CompanionMediaRouteHarness.host(controller: UIViewController())
        defer { close() }
        root.addChild(parent)
        root.view.addSubview(parent.view)
        parent.didMove(toParent: root)
        window.layoutIfNeeded()
        XCTAssertTrue(owner.anchor.window === window)
        XCTAssertNil(owner.scheduled)
        XCTAssertNil(owner.hosting)
        await owner.stop().value
    }

    func testDispatcherRootOwnedPreviewSurvivesRootBodyEvaluationsAndRotation() async throws {
        let outcome = try await runLifecycle()
        CompanionMediaRouteHarness.attach("rootOwned: \(outcome)", name: "#1058 root-owned lifecycle", to: self)
        XCTAssertEqual(outcome.readsBefore, 1)
        XCTAssertEqual(outcome.readsAfter, 1, "Root-owned Dispatcher preview must not re-fetch across 20 root evaluations")
        XCTAssertEqual(outcome.playableBefore, 1)
        XCTAssertEqual(outcome.playableAfter, 1, "Root-owned Dispatcher preview must not reload its player across 20 root evaluations")
        XCTAssertFalse(outcome.playerIdentityChanged, "AVPlayer identity must stay stable")
        XCTAssertFalse(outcome.controllerIdentityChanged, "AVPlayerViewController identity must stay stable")
        XCTAssertEqual(outcome.missingPlayerSamples, 0, "The player must stay mounted throughout")
    }

    func testDispatcherRootOwnedPreviewDismissesWhenRichContentTurnsOff() async throws {
        let clip = try await steadyClip()
        let (service, store, preferences, initialHosts) = try await makeDispatcherStore(clip: clip)
        let (_, controller, presenter) = try await mountDispatcher(
            store: store, preferences: preferences, churn: RootChurn(), mediaProbe: CompanionMediaLoadProbe())
        presenter.open(.image("video"))

        let presented = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(15)) {
            !CompanionMediaRouteHarness.playerViewControllers(from: controller).isEmpty && service.contentReads == 1
        }
        XCTAssertTrue(presented, "Preview sheet must present at root")

        var hosts = initialHosts
        hosts[0].richContentAvailable = false
        store.apply(.hosts(hosts))

        let dismissed = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(10)) {
            CompanionMediaRouteHarness.playerViewControllers(from: controller).isEmpty
        }
        XCTAssertTrue(dismissed, "Disabling rich content must still dismiss the root-owned preview sheet")
    }
}
