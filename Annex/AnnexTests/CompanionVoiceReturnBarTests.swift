import XCTest
import SwiftUI
@testable import ClubhouseGo

@MainActor final class CompanionVoiceReturnBarTests: XCTestCase {
    private func descendants<T: UIView>(_ view: UIView, _ type: T.Type) -> [T] {
        (view as? T).map { [$0] } ?? view.subviews.flatMap { descendants($0, type) }
    }
    func testOriginalRootTopInsetCollidesWithDispatcherNavigation() async throws {
        let store = CompanionStore(service: CompanionPreviewService())
        store.start()
        let reported = await CompanionMediaRouteHarness.waitUntil { !store.hosts.isEmpty }
        XCTAssertTrue(reported)
        let hosts = CompanionPreviewService.hosts(now: .now, dispatcher: true)
        store.apply(.hosts(hosts)); store.selection = CompanionPreviewService.dispatcherTarget
        await store.load(CompanionPreviewService.dispatcherTarget)
        let voice = CompanionVoiceController(broker: CompanionMockVoiceBroker(), makePeer: { CompanionMockVoicePeer() }, audio: CompanionMockVoiceAudio(), pathMonitor: CompanionMockVoicePath(), disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion))
        await voice.start(hostID: "fixture", hostName: "Studio", targetName: "Navi")
        let suite = "return-bar-negative-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let preferences = CompanionPreferences(defaults: defaults)
        var pill = CGRect.zero
        let root = CompanionRootView(store: store, preferences: preferences, onPair: {}, onSettings: {})
            // Exact original placement, using the real bar and the actual Dispatcher overlay.
            .safeAreaInset(edge: .top, spacing: 0) {
                CompanionVoiceReturnBar(voice: voice, name: "Navi", show: {})
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { pill = $0 }
            }
        let (window, _, close) = try CompanionMediaRouteHarness.host(root)
        defer { close(); voice.shutdown(); store.shutdown(); defaults.removePersistentDomain(forName: suite) }
        let ready = await CompanionMediaRouteHarness.waitUntil {
            !pill.isEmpty && !descendants(window, UINavigationBar.self).filter { $0.window != nil && !$0.isHidden && $0.alpha > 0.9 }.isEmpty
        }
        XCTAssertTrue(ready)
        let bars = descendants(window, UINavigationBar.self).filter { $0.window != nil && !$0.isHidden && $0.alpha > 0.9 }
        let frames = bars.map { $0.convert($0.bounds, to: window) }
        CompanionMediaRouteHarness.attach("original top pill=\(pill) native navigation bars=\(frames)", name: "P0 original placement negative control", to: self)
        XCTExpectFailure("Original root top inset overlaps the Dispatcher navigation because the overlay ignores safe areas") {
            XCTAssertFalse(frames.contains { pill.intersects($0) }, "Pill must not cover native navigation chrome")
        }
    }
    @Observable final class Flags {
        nonisolated deinit {}
        var minimized = true
        var target: CompanionTarget?
    }
    private struct RootFixture: View {
        let voice: CompanionVoiceController
        let store: CompanionStore
        let preferences: CompanionPreferences
        @Bindable var flags: Flags
        @State private var availability = CompanionVoiceMockScenario.makeAvailability()
        var body: some View {
            CompanionRootView(store: store, preferences: preferences, onPair: {}, onSettings: {})
                .modifier(CompanionVoiceHost(voice: voice, store: store, enabled: true,
                                           target: $flags.target, minimized: $flags.minimized,
                                           availability: availability))
        }
    }
    func testMountedNavigationAndReturnRetainCallAndTabBar() async throws {
        let broker = CompanionMockVoiceBroker(), peer = CompanionMockVoicePeer(), flags = Flags()
        let voice = CompanionVoiceController(broker: broker, makePeer: { peer }, audio: CompanionMockVoiceAudio(), pathMonitor: CompanionMockVoicePath(), disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion))
        await voice.start(hostID: "fixture", hostName: "Studio", targetName: "Navi")
        let session = try XCTUnwrap(voice.sessionID)
        var finalized: [CompanionVoiceCallRecord] = []
        voice.onFinalized = { finalized.append($0) }
        let store = CompanionStore(service: CompanionPreviewService())
        let suite = "return-call-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let preferences = CompanionPreferences(defaults: defaults)
        var navigation: Binding<CompanionNavigation>?
        let previousProbe = CompanionHomeBuildProbe.navigation
        CompanionHomeBuildProbe.navigation = { navigation = $0 }
        let (window, controller, close) = try CompanionMediaRouteHarness.host(RootFixture(voice: voice, store: store, preferences: preferences, flags: flags))
        defer { CompanionHomeBuildProbe.navigation = previousProbe; close(); voice.shutdown(); store.shutdown(); defaults.removePersistentDomain(forName: suite) }
        let mounted = await CompanionMediaRouteHarness.waitUntil { navigation != nil && !descendants(window, UITabBar.self).isEmpty }
        XCTAssertTrue(mounted)
        let tab = try XCTUnwrap(descendants(window, UITabBar.self).first)
        let originalTabFrame = tab.convert(tab.bounds, to: window)
        for which in [CompanionTab.needsYou, .search, .home] {
            var state = try XCTUnwrap(navigation).wrappedValue
            _ = state.selectFromTabBar(which)
            navigation?.wrappedValue = state
            let selected = await CompanionMediaRouteHarness.waitUntil { tab.selectedItem?.title == (which == .needsYou ? "Needs you" : which == .search ? "Search" : "Home") }
            XCTAssertTrue(selected)
            XCTAssertEqual(tab.convert(tab.bounds, to: window), originalTabFrame, "Return capsule must not move the native tab bar")
        }
        flags.minimized = false
        let returned = await CompanionMediaRouteHarness.waitUntil { controller.presentedViewController != nil }
        XCTAssertTrue(returned)
        flags.minimized = true
        let minimized = await CompanionMediaRouteHarness.waitUntil { controller.presentedViewController == nil }
        XCTAssertTrue(minimized)
        XCTAssertEqual(voice.sessionID, session)
        XCTAssertEqual(voice.phase, .live)
        XCTAssertFalse(voice.isMuted)
        XCTAssertTrue(peer.microphoneEnabled)
        XCTAssertFalse(peer.closed)
        XCTAssertEqual(broker.starts.count, 1, "No new POST/start while navigating or returning")
        XCTAssertEqual(broker.hangUps.count, 0, "No End/finalize while minimized")
        CompanionMediaRouteHarness.attach("session=\(session) starts=\(broker.starts.count) hangUps=\(broker.hangUps.count) muted=\(voice.isMuted) microphone=\(peer.microphoneEnabled) tabFrame=\(originalTabFrame)", name: "P0 same-call mounted proof", to: self)
        voice.end()
        XCTAssertEqual(voice.phase, .ended(.hangup), "First End preserves the readable outcome")
        voice.end() // On the ended screen this is Close; it must not finalize or DELETE twice.
        let ended = await CompanionMediaRouteHarness.waitUntil { broker.hangUps == [session] && finalized.count == 1 }
        XCTAssertTrue(ended)
        XCTAssertEqual(voice.phase, .idle, "Close after the outcome returns to idle")
        XCTAssertTrue(peer.closed)
        voice.dismiss()
        voice.shutdown()
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        XCTAssertEqual(broker.hangUps, [session])
        XCTAssertEqual(finalized.count, 1)
        CompanionMediaRouteHarness.attach("end receipts=\(broker.hangUps) finalizations=\(finalized.count)", name: "P0 End finalizes once", to: self)
    }

}
