import XCTest
import SwiftUI
import AVKit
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
        let usesLocalPresentation: Bool
        let presenterProbe: @MainActor (CompanionTarget, CompanionContentPresenter) -> Void
        let mediaProbe: CompanionMediaLoadProbe

        var body: some View {
            // Reading `churn.tick` mirrors real host/catalog/reply updates that re-evaluate CompanionRootView.
            let tick = churn.tick
            CompanionRootView(store: store, preferences: preferences, onPair: {}, onSettings: {},
                              pairedHostIDs: Set(store.hosts.map(\.id)), externalLaunchReady: true)
                .background(Color.clear.opacity(Double(tick % 2) * 0.001))
                .environment(\.scenePhase, .active)
                .environment(\.companionContentPreviewUsesLocalPresentation, usesLocalPresentation)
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

    private func runLifecycle(usesLocalPresentation: Bool) async throws -> LifecycleOutcome {
        let clip = try await steadyClip()
        let (service, store, preferences, initialHosts) = try await makeDispatcherStore(clip: clip)
        let dispatcherTarget = CompanionPreviewService.dispatcherTarget
        let churn = RootChurn()
        var capturedPresenter: CompanionContentPresenter?
        var playableCount = 0
        let mediaProbe = CompanionMediaLoadProbe(finished: { outcome in
            if case .playable = outcome { playableCount += 1 }
        })
        let host = HostedRoot(churn: churn, store: store, preferences: preferences,
                              usesLocalPresentation: usesLocalPresentation,
                              presenterProbe: { target, presenter in
                                  if target == dispatcherTarget { capturedPresenter = presenter }
                              },
                              mediaProbe: mediaProbe)
        let (mount, close) = try await CompanionMediaRouteHarness.hostAwaitingAppearance(host, size: churn.size)
        teardown.append(close)
        let window = try XCTUnwrap(mount.window), controller = try XCTUnwrap(mount.controller)

        let mounted = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(10)) { capturedPresenter != nil }
        XCTAssertTrue(mounted, "Dispatcher chat must mount and publish its content presenter (\(mount.diagnostics))")
        let presenter = try XCTUnwrap(capturedPresenter)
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

    func testDispatcherRootOwnedPreviewSurvivesRootBodyEvaluationsAndRotation() async throws {
        let outcome = try await runLifecycle(usesLocalPresentation: false)
        CompanionMediaRouteHarness.attach("rootOwned: \(outcome)", name: "#1058 root-owned lifecycle", to: self)
        XCTAssertEqual(outcome.readsBefore, 1)
        XCTAssertEqual(outcome.readsAfter, 1, "Root-owned Dispatcher preview must not re-fetch across 20 root evaluations")
        XCTAssertEqual(outcome.playableBefore, 1)
        XCTAssertEqual(outcome.playableAfter, 1, "Root-owned Dispatcher preview must not reload its player across 20 root evaluations")
        XCTAssertFalse(outcome.playerIdentityChanged, "AVPlayer identity must stay stable")
        XCTAssertFalse(outcome.controllerIdentityChanged, "AVPlayerViewController identity must stay stable")
        XCTAssertEqual(outcome.missingPlayerSamples, 0, "The player must stay mounted throughout")
    }

    func testNegativeControlLocalDispatcherPreviewRebuildsUnderRootBodyChurn() async throws {
        let outcome = try await runLifecycle(usesLocalPresentation: true)
        CompanionMediaRouteHarness.attach("localControl: \(outcome)", name: "#1058 local negative control", to: self)
        let disrupted = outcome.readsAfter > outcome.readsBefore
            || outcome.playableAfter > outcome.playableBefore
            || outcome.playerIdentityChanged
            || outcome.controllerIdentityChanged
            || outcome.missingPlayerSamples > 0
        XCTAssertTrue(disrupted, "Negative control must reproduce preview reload/rebuild when sheet lives inside CompanionDispatcherPresentation: \(outcome)")
    }

    func testDispatcherRootOwnedPreviewDismissesWhenRichContentTurnsOff() async throws {
        let clip = try await steadyClip()
        let (service, store, preferences, initialHosts) = try await makeDispatcherStore(clip: clip)
        let dispatcherTarget = CompanionPreviewService.dispatcherTarget
        let churn = RootChurn()
        var capturedPresenter: CompanionContentPresenter?
        let host = HostedRoot(churn: churn, store: store, preferences: preferences,
                              usesLocalPresentation: false,
                              presenterProbe: { target, presenter in
                                  if target == dispatcherTarget { capturedPresenter = presenter }
                              },
                              mediaProbe: CompanionMediaLoadProbe())
        let (mount, close) = try await CompanionMediaRouteHarness.hostAwaitingAppearance(host, size: churn.size)
        teardown.append(close)
        let controller = try XCTUnwrap(mount.controller)

        let mounted = await CompanionMediaRouteHarness.waitUntil(timeout: .seconds(10)) { capturedPresenter != nil }
        XCTAssertTrue(mounted, "Dispatcher chat must mount and publish its content presenter (\(mount.diagnostics))")
        try XCTUnwrap(capturedPresenter).open(.image("video"))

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
