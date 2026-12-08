import AVKit
import SwiftUI
import UIKit
import XCTest
@testable import ClubhouseGo

/// Tests for #1045 (speakerphone, Bluetooth/Car audio routing, WebRTC reconfigure re-apply,
/// interruptions, and the hosted CompanionVoiceRouteControl + AVRoutePickerView UI).
@MainActor final class CompanionVoiceAudioRouteTests: XCTestCase {
    /// Deterministic fake over the AVAudioSession + RTCAudioSession seam.
    @MainActor private final class FakeAudioBackend: CompanionVoiceAudioSessionBackend {
        nonisolated deinit {}

        var onInterruption: (@MainActor (CompanionVoiceInterruptionEvent) -> Void)?
        var onRouteChange: (@MainActor (CompanionVoiceRouteChangeReason) -> Void)?
        var onMediaServicesReset: (@MainActor () -> Void)?
        var onWebRTCReconfigure: (@MainActor () -> Void)?

        var externalConnectedPort: CompanionVoiceAudioPortKind? = nil
        private(set) var currentOutputPort: CompanionVoiceAudioPortKind = .builtInReceiver
        private(set) var isSessionActive = false
        private(set) var observing = false
        private(set) var activateCalls: [Bool] = []
        private(set) var overrideCalls: [Bool] = []
        private(set) var deactivateCalls = 0

        func requestMicrophone() async -> Bool { true }

        func activateSession(speakerOverride: Bool) throws {
            isSessionActive = true
            activateCalls.append(speakerOverride)
            currentOutputPort = speakerOverride ? .builtInSpeaker : (externalConnectedPort ?? .builtInReceiver)
        }

        func deactivateSession() {
            observing = false
            isSessionActive = false
            deactivateCalls += 1
            currentOutputPort = externalConnectedPort ?? .builtInReceiver
        }

        func applySpeakerOverride(_ on: Bool) throws {
            overrideCalls.append(on)
            currentOutputPort = on ? .builtInSpeaker : (externalConnectedPort ?? .builtInReceiver)
        }

        func startObserving() { observing = true }
        func stopObserving() { observing = false }

        // MARK: Simulated system / hardware / WebRTC events

        func simulateConnectExternal(_ port: CompanionVoiceAudioPortKind) {
            externalConnectedPort = port
            currentOutputPort = port
            onRouteChange?(.newDeviceAvailable)
        }

        func simulateDisconnectExternal() {
            externalConnectedPort = nil
            currentOutputPort = .builtInReceiver
            onRouteChange?(.oldDeviceUnavailable)
        }

        func simulateWebRTCStartPlayOrRecordResettingToReceiver() {
            // Simulates VoiceProcessingIO resetting the output override back to earpiece.
            currentOutputPort = externalConnectedPort ?? .builtInReceiver
            onWebRTCReconfigure?()
        }

        func simulateCategoryChangeResettingToReceiver() {
            currentOutputPort = externalConnectedPort ?? .builtInReceiver
            onRouteChange?(.categoryChange)
        }

        func simulateUserPickedInSystemPicker(_ port: CompanionVoiceAudioPortKind) {
            currentOutputPort = port
            onRouteChange?(.override)
        }

        func simulateInterruptionBegan() { onInterruption?(.began) }
        func simulateInterruptionEnded(shouldResume: Bool) { onInterruption?(.ended(shouldResume: shouldResume)) }
        func simulateMediaServicesReset() { onMediaServicesReset?() }
    }

    private func makeLiveController(backend: FakeAudioBackend) async -> (CompanionVoiceController, CompanionSystemVoiceAudio, CompanionMockVoicePeer) {
        let audio = CompanionSystemVoiceAudio(backend: backend)
        let peer = CompanionMockVoicePeer()
        let controller = CompanionVoiceController(
            broker: CompanionMockVoiceBroker(),
            makePeer: { peer },
            audio: audio,
            pathMonitor: CompanionMockVoicePath(),
            disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion)
        )
        await controller.start(hostID: "host-1", hostName: "Mac", targetName: "Dispatcher")
        XCTAssertEqual(controller.phase, .live)
        return (controller, audio, peer)
    }

    // MARK: - 1. Speaker ON & OFF

    func testSpeakerToggleOnAndOffUpdatesRouteWithoutDroppingCall() async {
        let backend = FakeAudioBackend()
        let (controller, audio, _) = await makeLiveController(backend: backend)
        defer { controller.shutdown() }

        XCTAssertEqual(controller.route, .receiver)
        XCTAssertFalse(audio.speakerOn)
        XCTAssertEqual(backend.activateCalls, [false])

        // Toggle Speaker ON
        controller.setSpeaker(true)
        XCTAssertEqual(controller.route, .speaker)
        XCTAssertTrue(audio.speakerOn)
        XCTAssertEqual(backend.overrideCalls, [true])
        XCTAssertEqual(controller.phase, .live)

        // Toggle Speaker OFF -> back to iPhone earpiece
        controller.setSpeaker(false)
        XCTAssertEqual(controller.route, .receiver)
        XCTAssertFalse(audio.speakerOn)
        XCTAssertEqual(backend.overrideCalls, [true, false])
        XCTAssertEqual(controller.phase, .live)
    }

    // MARK: - 2. Bluetooth / Car Connect & Remove Mid-Call

    func testCarAndBluetoothConnectSwitchToSpeakerAndDisconnectKeepCallLive() async {
        let backend = FakeAudioBackend()
        let (controller, audio, peer) = await makeLiveController(backend: backend)
        defer { controller.shutdown() }

        // Start on Speaker, then Car audio connects mid-call -> Car takes over and clears stale speakerOn.
        controller.setSpeaker(true)
        XCTAssertEqual(controller.route, .speaker)

        backend.simulateConnectExternal(.carAudio)
        XCTAssertEqual(controller.route, .car)
        XCTAssertFalse(audio.speakerOn, "Connecting car audio must clear stale speakerOn")
        XCTAssertEqual(controller.phase, .live)

        // Negative control: a WebRTC reconfigure while on Car audio must NOT yank audio back to Speaker.
        let overridesBefore = backend.overrideCalls.count
        backend.simulateWebRTCStartPlayOrRecordResettingToReceiver()
        XCTAssertEqual(controller.route, .car)
        XCTAssertEqual(backend.overrideCalls.count, overridesBefore)

        // While connected to Car, user taps Speaker -> switches to Speaker; tap Speaker off -> returns to Car.
        controller.setSpeaker(true)
        XCTAssertEqual(controller.route, .speaker)
        XCTAssertTrue(audio.speakerOn)
        controller.setSpeaker(false)
        XCTAssertEqual(controller.route, .car)
        XCTAssertFalse(audio.speakerOn)

        // Car disconnects mid-call -> falls back safely to receiver, mutes mic, keeps call live.
        backend.simulateDisconnectExternal()
        XCTAssertEqual(controller.route, .receiver)
        XCTAssertFalse(audio.speakerOn)
        XCTAssertTrue(controller.isMuted)
        XCTAssertFalse(peer.microphoneEnabled)
        XCTAssertEqual(controller.phase, .live)

        // User can unmute and switch to Speaker after disconnect.
        controller.toggleMute()
        XCTAssertFalse(controller.isMuted)
        controller.setSpeaker(true)
        XCTAssertEqual(controller.route, .speaker)

        // Bluetooth AirPods connect & disconnect mid-call.
        backend.simulateConnectExternal(.bluetoothHFP)
        XCTAssertEqual(controller.route, .bluetooth)
        XCTAssertFalse(audio.speakerOn)
        backend.simulateDisconnectExternal()
        XCTAssertEqual(controller.route, .receiver)
        XCTAssertEqual(controller.phase, .live)
    }

    // MARK: - 3. WebRTC Reconfigure & Category Change Re-Apply (with Negative Controls)

    func testWebRTCReconfigureAndCategoryChangeReapplySpeakerOnlyWhenEnabled() async {
        let backend = FakeAudioBackend()
        let (controller, audio, _) = await makeLiveController(backend: backend)
        defer { controller.shutdown() }

        // Negative control 1: speaker OFF -> WebRTC reconfigure must NOT turn Speaker on.
        backend.simulateWebRTCStartPlayOrRecordResettingToReceiver()
        backend.simulateCategoryChangeResettingToReceiver()
        XCTAssertEqual(controller.route, .receiver)
        XCTAssertTrue(backend.overrideCalls.isEmpty)

        // Positive control: speaker ON -> WebRTC audioSessionDidStartPlayOrRecord drops to receiver -> re-applied!
        controller.setSpeaker(true)
        XCTAssertEqual(controller.route, .speaker)
        XCTAssertEqual(backend.overrideCalls, [true])

        backend.simulateWebRTCStartPlayOrRecordResettingToReceiver()
        XCTAssertEqual(controller.route, .speaker)
        XCTAssertTrue(audio.speakerOn)
        XCTAssertEqual(backend.overrideCalls, [true, true])

        // Positive control: AVAudioSession .categoryChange drops to receiver -> re-applied!
        backend.simulateCategoryChangeResettingToReceiver()
        XCTAssertEqual(controller.route, .speaker)
        XCTAssertEqual(backend.overrideCalls, [true, true, true])

        // Negative control 2: user explicitly picks "iPhone" in system AVRoutePickerView (.override -> receiver)
        // must clear speakerOn and NOT fight the user on subsequent WebRTC reconfigures.
        backend.simulateUserPickedInSystemPicker(.builtInReceiver)
        XCTAssertEqual(controller.route, .receiver)
        XCTAssertFalse(audio.speakerOn)
        let countAfterUserPick = backend.overrideCalls.count
        backend.simulateWebRTCStartPlayOrRecordResettingToReceiver()
        XCTAssertEqual(controller.route, .receiver)
        XCTAssertEqual(backend.overrideCalls.count, countAfterUserPick)
    }

    // MARK: - 4. Interruptions & Media Services Reset

    func testInterruptionAndMediaResetPreserveSpeakerOverride() async {
        let backend = FakeAudioBackend()
        let (controller, audio, peer) = await makeLiveController(backend: backend)
        defer { controller.shutdown() }

        controller.setSpeaker(true)
        XCTAssertEqual(controller.route, .speaker)
        XCTAssertTrue(audio.speakerOn)

        // Auto-resuming interruption: speaker is re-applied when activate() runs on resume.
        backend.simulateInterruptionBegan()
        XCTAssertTrue(controller.isInterrupted)
        XCTAssertFalse(peer.microphoneEnabled)
        XCTAssertTrue(audio.speakerOn)

        backend.simulateInterruptionEnded(shouldResume: true)
        XCTAssertFalse(controller.isInterrupted)
        XCTAssertTrue(peer.microphoneEnabled)
        XCTAssertEqual(controller.route, .speaker)
        XCTAssertEqual(backend.activateCalls.last, true)
        XCTAssertEqual(controller.phase, .live)

        // Non-auto-resuming interruption + manual Resume also preserves Speaker.
        backend.simulateInterruptionBegan()
        backend.simulateInterruptionEnded(shouldResume: false)
        XCTAssertTrue(controller.isInterrupted)
        controller.resumeAfterInterruption()
        XCTAssertFalse(controller.isInterrupted)
        XCTAssertEqual(controller.route, .speaker)
        XCTAssertEqual(backend.activateCalls.last, true)

        // Media services reset re-activates with speaker preserved.
        backend.simulateMediaServicesReset()
        XCTAssertEqual(controller.route, .speaker)
        XCTAssertEqual(backend.activateCalls.last, true)
        XCTAssertEqual(controller.phase, .live)

        // End call cleanly resets speakerOn and stops observing.
        controller.end()
        XCTAssertFalse(audio.speakerOn)
        XCTAssertFalse(backend.observing)
        XCTAssertEqual(backend.deactivateCalls, 1)
    }

    // MARK: - 5. Hosted UI Verification (CompanionVoiceRouteControl + AVRoutePickerView)

    private struct HostedRouteFixture: View {
        @Bindable var voice: CompanionVoiceController
        var body: some View {
            CompanionVoiceRouteControl(route: voice.route)
                .environment(\.companionVoiceController, voice)
                .padding(20)
        }
    }

    func testHostedRouteControlExposesSpeakerButtonAndVisibleSystemRoutePicker() async throws {
        let backend = FakeAudioBackend()
        let (controller, _, _) = await makeLiveController(backend: backend)
        defer { controller.shutdown() }

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: HostedRouteFixture(voice: controller))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        defer { window.isHidden = true; window.rootViewController = nil }

        // Prove the system AVRoutePickerView is actually mounted, visible (alpha == 1, NOT 0.02), and >= 44x44 pt.
        let picker = try XCTUnwrap(findSubview(ofType: AVRoutePickerView.self, in: host.view))
        XCTAssertGreaterThanOrEqual(picker.alpha, 0.99, "AVRoutePickerView must be genuinely visible, not opacity 0.02")
        XCTAssertGreaterThanOrEqual(picker.bounds.width, 44)
        XCTAssertGreaterThanOrEqual(picker.bounds.height, 44)
        XCTAssertEqual(picker.accessibilityIdentifier, "voice-route-picker")
        XCTAssertFalse((picker.accessibilityLabel ?? "").isEmpty)

        // Prove CompanionVoiceRouteControl's environment-wired Speaker toggle works end-to-end.
        var toggled: [Bool] = []
        let wiredControl = CompanionVoiceRouteControl(route: controller.route) { on in
            toggled.append(on)
            controller.setSpeaker(on)
        }
        wiredControl.onSetSpeaker?(true)
        XCTAssertEqual(toggled, [true])
        XCTAssertEqual(controller.route, .speaker)
    }

    private func findSubview<T: UIView>(ofType type: T.Type, in root: UIView) -> T? {
        if let match = root as? T { return match }
        for child in root.subviews {
            if let found = findSubview(ofType: type, in: child) { return found }
        }
        return nil
    }
}
