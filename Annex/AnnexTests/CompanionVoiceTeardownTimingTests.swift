import XCTest
import SwiftUI
@testable import ClubhouseGo

/// Evidence for an animation stall around End (#1070, #1043): how long the main thread is blocked while the
/// mounted call screen (with its animating Cosmic hero) hangs up and dismisses, and how long the real WebRTC peer's
/// synchronous close takes on the main thread. Measures and attaches; the only hard bound is a gross stall.
@MainActor final class CompanionVoiceTeardownTimingTests: XCTestCase {
    /// Records the largest gap between display-link callbacks (a dropped-frame proxy for main-thread stalls).
    @MainActor final class FrameGapMeter: NSObject {
        nonisolated deinit {}
        private var link: CADisplayLink?
        private var last: CFTimeInterval = 0
        private(set) var worst: CFTimeInterval = 0
        private(set) var frames = 0
        func start() {
            let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            link.add(to: .main, forMode: .common)
            self.link = link
        }
        func reset() { worst = 0; frames = 0; last = 0 }
        func stop() { link?.invalidate(); link = nil }
        @objc private func tick(_ link: CADisplayLink) {
            if last > 0 { worst = max(worst, link.timestamp - last) }
            last = link.timestamp
            frames += 1
        }
    }

    private struct Root: View {
        let voice: CompanionVoiceController
        let store: CompanionStore
        let renderState: CompanionCosmicV2RenderState
        @State private var target: CompanionTarget?
        @State private var minimized = false
        @State private var availability = CompanionVoiceMockScenario.makeAvailability()
        var body: some View {
            Color.clear
                .modifier(CompanionVoiceHost(voice: voice, store: store, enabled: true, target: $target,
                                             minimized: $minimized, availability: availability))
                .environment(\.companionVoiceStageRenderState, renderState)
                // A hosted test window is never scene-active on its own; the renderer runs only when it is.
                .environment(\.scenePhase, .active)
        }
    }

    func testMountedEndDismissesWithoutAStall() async throws {
        let voice = CompanionVoiceController(broker: CompanionMockVoiceBroker(), makePeer: { CompanionMockVoicePeer() },
                                             audio: CompanionMockVoiceAudio(), pathMonitor: CompanionMockVoicePath(),
                                             disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion))
        await voice.start(hostID: "fixture", hostName: "Studio", targetName: "Navi")
        let store = CompanionStore(service: CompanionPreviewService())
        let render = CompanionCosmicV2RenderState(input: CompanionVoiceIndicatorInput(
            state: .idle, muted: false, level: 0, reducedMotion: false, initials: "N", fallbackColor: "#5E5CE6"))
        let (_, controller, close) = try CompanionMediaRouteHarness.host(Root(voice: voice, store: store, renderState: render))
        defer { close(); voice.shutdown(); store.shutdown() }
        let shown = await CompanionMediaRouteHarness.waitUntil { controller.presentedViewController != nil && render.running }
        XCTAssertTrue(shown, "The call screen is up and its hero animates")
        let meter = FrameGapMeter(); meter.start(); defer { meter.stop() }
        try? await Task.sleep(for: .milliseconds(800))
        let steadyWorst = meter.worst, steadyFrames = meter.frames
        meter.reset()
        let began = CACurrentMediaTime()
        voice.end()
        let endCall = CACurrentMediaTime() - began
        let gone = await CompanionMediaRouteHarness.waitUntil { controller.presentedViewController == nil }
        let dismissed = CACurrentMediaTime() - began
        try? await Task.sleep(for: .milliseconds(300))
        CompanionMediaRouteHarness.attach(String(format: "steady: worst frame gap %.1f ms over %d frames; end(): %.1f ms on main; dismissed after %.1f ms; worst gap across End→dismiss %.1f ms over %d frames; renderer running after dismiss=%@",
                                                 steadyWorst * 1000, steadyFrames, endCall * 1000, dismissed * 1000, meter.worst * 1000, meter.frames, String(render.running)),
                                          name: "End teardown timing (mock media)", to: self)
        XCTAssertTrue(gone, "One End dismisses the call screen")
        XCTAssertFalse(render.running, "The hero stops animating once it is gone")
        XCTAssertLessThan(meter.worst, 0.5, "No gross main-thread stall across End and dismissal")
    }

    /// The real WebRTC peer: `close()` runs synchronously on the main actor inside `finish()`. Measures it with a
    /// stats read in flight, as the hero's level polling does during a live call.
    func testRealPeerCloseOnTheMainThread() async throws {
        let peer = CompanionWebRTCVoicePeer()
        _ = try await peer.makeOffer(iceRestart: false)
        let stats = Task { @MainActor in for _ in 0..<20 { _ = await peer.remoteAudioLevel() } }
        await Task.yield()
        let began = CACurrentMediaTime()
        peer.close()
        let closed = CACurrentMediaTime() - began
        _ = await stats.result
        CompanionMediaRouteHarness.attach(String(format: "RTCPeerConnection close on main: %.1f ms", closed * 1000),
                                          name: "Real peer close timing", to: self)
        XCTAssertLessThan(closed, 1.0, "close() must not block the main thread for a second")
    }
}
