import XCTest
import SwiftUI
@testable import ClubhouseGo

@MainActor final class CompanionVoiceIndicatorVisibilityTests: XCTestCase {
    @Observable final class Controls {
        nonisolated deinit {}
        var bottom = false
        var phase: ScenePhase = .active
    }
    private struct Fixture: View {
        let voice: CompanionVoiceController
        let model: CompanionVoiceIndicatorModel
        let agent: CompanionAgent?
        @Bindable var controls: Controls
        var body: some View {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack {
                        CompanionVoiceIndicatorView(voice: voice, agent: agent, name: "Dispatcher", model: model, useV1: true)
                            .frame(width: 280, height: 280).id("indicator")
                        Color.clear.frame(height: 2400)
                        Text("Bottom").id("bottom")
                    }
                }
                .onChange(of: controls.bottom) { _, bottom in proxy.scrollTo(bottom ? "bottom" : "indicator", anchor: bottom ? .bottom : .top) }
            }
            .environment(\.scenePhase, controls.phase)
        }
    }
    private func ready(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Indicator did not reach the expected mounted/viewport state")
    }
    private func controller(peer: CompanionMockVoicePeer) -> CompanionVoiceController {
        CompanionVoiceController(broker: CompanionMockVoiceBroker(), makePeer: { peer }, audio: CompanionMockVoiceAudio(),
            pathMonitor: CompanionMockVoicePath(), disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion))
    }
    private func mount(_ fixture: Fixture) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: fixture)
        window.makeKeyAndVisible()
        window.rootViewController?.view.layoutIfNeeded()
        return window
    }
    func testMountedScrollViewportAndBackgroundPauseFramesAndPolling() async throws {
        let peer = CompanionMockVoicePeer(), controls = Controls()
        let voice = controller(peer: peer)
        await voice.start(hostID: "fixture", hostName: "Fixture", targetName: "Dispatcher")
        defer { voice.shutdown() }
        let model = CompanionVoiceIndicatorModel(input: .init(state: .listen, muted: false, level: 0, reducedMotion: false, fallbackColor: "#6366f1"))
        let window = try mount(Fixture(voice: voice, model: model, agent: nil, controls: controls))
        defer { window.isHidden = true; window.rootViewController = nil }
        try await ready { model.running && model.clock.realClock > 0 && peer.levelReads > 0 }
        controls.bottom = true
        try await ready { !model.running }
        XCTAssertTrue(model.mounted, "Nonlazy ScrollView content remains mounted while offscreen")
        let offscreenClock = model.clock.realClock, offscreenPolls = peer.levelReads
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(model.clock.realClock, offscreenClock)
        XCTAssertEqual(peer.levelReads, offscreenPolls)
        XCTAssertTrue(model.clock.wasSuspended)
        controls.bottom = false
        try await ready { model.running && !model.clock.wasSuspended }
        XCTAssertLessThan(model.clock.realClock - offscreenClock, 0.14, "Resume reanchors instead of consuming hidden time")
        try await ready { peer.levelReads > offscreenPolls }
        controls.phase = .background
        try await ready { !model.running }
        let backgroundClock = model.clock.realClock, backgroundPolls = peer.levelReads
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(model.clock.realClock, backgroundClock)
        XCTAssertEqual(peer.levelReads, backgroundPolls)
        controls.phase = .active
        try await ready { model.running && !model.clock.wasSuspended }
        XCTAssertLessThan(model.clock.realClock - backgroundClock, 0.14)
        try await ready { peer.levelReads > backgroundPolls }
    }

    private actor Requests {
        var count = 0
        func fetch() -> CompanionIconStore.Response { count += 1; return .init(status: 404, contentType: "", data: Data()) }
    }
    func testMountedBadgeCacheMissNeverCallsRemoteFetcher() async throws {
        let host = "voice-badge-fixture-\(UUID())", requests = Requests(), controls = Controls()
        await CompanionIconStore.shared.setFetcher(for: host) { _, _ in await requests.fetch() }
        let icon = CompanionIconReference(host: host, kind: .agent, id: "dispatcher", version: "v1")
        var agent = CompanionAgent(id: .init(hostID: host, projectID: "p", agentID: "dispatcher"), name: "Dispatcher", subtitle: "", status: .idle)
        agent.icon = icon
        let peer = CompanionMockVoicePeer(), voice = controller(peer: peer)
        let model = CompanionVoiceIndicatorModel(input: .init(state: .listen, muted: false, level: 0, reducedMotion: false, fallbackColor: "#6366f1"))
        let window = try mount(Fixture(voice: voice, model: model, agent: agent, controls: controls))
        defer { window.isHidden = true; window.rootViewController = nil; voice.shutdown() }
        try await ready { model.mounted && model.paletteKey != nil }
        try await Task.sleep(for: .milliseconds(350))
        let actualRequests = await requests.count
        XCTAssertEqual(actualRequests, 0, "Both palette and rendered badge must be cache-only")
        _ = await CompanionIconStore.shared.image(for: icon, points: 48)
        let positiveControl = await requests.count
        XCTAssertEqual(positiveControl, 1, "The fetcher must be live for the zero-request assertion to be meaningful")
        await CompanionIconStore.shared.remove(host: host)
    }
}
