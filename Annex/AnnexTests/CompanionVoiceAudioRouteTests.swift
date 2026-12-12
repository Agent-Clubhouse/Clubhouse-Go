import AVFoundation
import AVKit
import SwiftUI
import UIKit
import WebRTC
import XCTest
@testable import ClubhouseGo

/// Tests for #1045 (speakerphone, Bluetooth/Car audio routing, WebRTC reconfigure re-apply,
/// interruptions, and the hosted CompanionVoiceRouteControl + AVRoutePickerView UI).
@MainActor final class CompanionVoiceAudioRouteTests: XCTestCase {
    /// Deterministic fake over the AVAudioSession + RTCAudioSession seam.
    @MainActor private final class FakeAudioBackend: CompanionVoiceAudioSessionBackend {
        enum OverrideEchoMode {
            /// Posts `.override` synchronously when `observing == true` (default for deterministic unit tests).
            case immediate
            /// Holds `.override` echoes in `queuedOverrideEchoes` until the test delivers them explicitly.
            case queued
            /// Schedules `.override` echoes asynchronously on the MainActor (like `NotificationCenter` on `queue: .main`).
            case asyncMain
            /// Suppresses `.override` echoes (models iOS no-op overrides to exercise bounded expiry).
            case none
        }

        nonisolated deinit {}

        var onInterruption: (@MainActor (CompanionVoiceInterruptionEvent) -> Void)?
        var onRouteChange: (@MainActor (CompanionVoiceRouteChangeReason) -> Void)?
        var onMediaServicesReset: (@MainActor () -> Void)?
        var onWebRTCReconfigure: (@MainActor () -> Void)?

        var externalConnectedPort: CompanionVoiceAudioPortKind? = nil
        var overrideEchoMode: OverrideEchoMode = .immediate
        private(set) var currentOutputPort: CompanionVoiceAudioPortKind = .builtInReceiver
        private(set) var isSessionActive = false
        private(set) var observing = false
        private(set) var activateCalls: [Bool] = []
        private(set) var overrideCalls: [Bool] = []
        private(set) var deactivateCalls = 0
        private var queuedOverrideEchoes: [@MainActor () -> Void] = []

        var pendingOverrideEchoCount: Int { queuedOverrideEchoes.count }

        func requestMicrophone() async -> Bool { true }

        func activateSession(speakerOverride: Bool) throws {
            let wasObserving = observing
            let previousPort = currentOutputPort
            isSessionActive = true
            activateCalls.append(speakerOverride)
            currentOutputPort = speakerOverride ? .builtInSpeaker : (externalConnectedPort ?? .builtInReceiver)
            if wasObserving, speakerOverride || previousPort == .builtInSpeaker {
                scheduleOverrideEcho()
            }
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
            if observing {
                scheduleOverrideEcho()
            }
        }

        func startObserving() { observing = true }
        func stopObserving() { observing = false }

        // System call UI (#1040): not exercised here; CompanionVoiceCallKitTests has its own fake.
        func configureSystemSession() throws {}
        func systemSessionDidActivate(speakerOverride: Bool) throws { try activateSession(speakerOverride: speakerOverride) }
        func systemSessionDidDeactivate() { observing = false; isSessionActive = false }
        func releaseSystemSession(audioWasActive: Bool) { deactivateSession() }

        private func scheduleOverrideEcho() {
            switch overrideEchoMode {
            case .immediate:
                onRouteChange?(.override)
            case .queued:
                queuedOverrideEchoes.append { [weak self] in
                    self?.onRouteChange?(.override)
                }
            case .asyncMain:
                Task { @MainActor [weak self] in
                    self?.onRouteChange?(.override)
                }
            case .none:
                break
            }
        }

        func deliverNextQueuedOverrideEcho() {
            guard !queuedOverrideEchoes.isEmpty else { return }
            let echo = queuedOverrideEchoes.removeFirst()
            echo()
        }

        func deliverAllQueuedOverrideEchoes() {
            while !queuedOverrideEchoes.isEmpty {
                deliverNextQueuedOverrideEcho()
            }
        }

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

        func simulateWebRTCOutputResetWithoutReconfigureCallback() {
            // Simulates VoiceProcessingIO resetting output back to earpiece before our queued
            // `.override` echo and before `audioSessionDidStartPlayOrRecord` run on MainActor.
            currentOutputPort = externalConnectedPort ?? .builtInReceiver
        }

        func simulateWebRTCStartPlayOrRecordResettingToReceiver() {
            // Simulates VoiceProcessingIO resetting the output override back to earpiece.
            currentOutputPort = externalConnectedPort ?? .builtInReceiver
            onWebRTCReconfigure?()
        }

        func simulateWebRTCReconfigureCallbackOnly() {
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

        func simulateLateOverrideAfterDeactivate(port: CompanionVoiceAudioPortKind) {
            currentOutputPort = port
            onRouteChange?(.override)
        }

        func simulateInterruptionBegan() { onInterruption?(.began) }
        func simulateInterruptionEnded(shouldResume: Bool) { onInterruption?(.ended(shouldResume: shouldResume)) }
        func simulateMediaServicesReset() { onMediaServicesReset?() }
    }

    /// Recording fake over `CompanionVoiceRTCAudioDriver` to verify `CompanionLiveVoiceAudioBackend`
    /// call ordering (P2-1: `useManualAudio = true` before `audioSessionDidActivate` and `isAudioEnabled = true`).
    @MainActor private final class RecordingRTCAudioDriver: CompanionVoiceRTCAudioDriver {
        enum Call: Equatable {
            case setUseManualAudio(Bool)
            case lock
            case unlock
            case setCategory(AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions)
            case setSessionActive(Bool, notifyOthers: Bool)
            case audioSessionDidActivate
            case audioSessionDidDeactivate
            case setAudioEnabled(Bool)
            case overrideOutputAudioPort(AVAudioSession.PortOverride)
            case addRTCDelegate
            case removeRTCDelegate
        }

        nonisolated deinit {}

        var currentOutputPort: CompanionVoiceAudioPortKind = .builtInReceiver
        private(set) var calls: [Call] = []

        func requestMicrophone() async -> Bool { true }
        func setUseManualAudio(_ enabled: Bool) { calls.append(.setUseManualAudio(enabled)) }
        func lockForConfiguration() { calls.append(.lock) }
        func unlockForConfiguration() { calls.append(.unlock) }
        func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions) throws {
            calls.append(.setCategory(category, mode: mode, options: options))
        }
        func setSessionActive(_ active: Bool, notifyOthers: Bool) throws {
            calls.append(.setSessionActive(active, notifyOthers: notifyOthers))
        }
        func audioSessionDidActivate() { calls.append(.audioSessionDidActivate) }
        func audioSessionDidDeactivate() { calls.append(.audioSessionDidDeactivate) }
        func setAudioEnabled(_ enabled: Bool) { calls.append(.setAudioEnabled(enabled)) }
        func overrideOutputAudioPort(_ override: AVAudioSession.PortOverride) throws {
            calls.append(.overrideOutputAudioPort(override))
        }
        func addRTCDelegate(_ delegate: RTCAudioSessionDelegate) { calls.append(.addRTCDelegate) }
        func removeRTCDelegate(_ delegate: RTCAudioSessionDelegate) { calls.append(.removeRTCDelegate) }
    }

    /// Controllable monotonic clock for testing bounded pending self-override expiry.
    private final class MutableMonotonicClock: @unchecked Sendable {
        var current: ContinuousClock.Instant = ContinuousClock.now
        func advance(by duration: Duration) {
            current = current.advanced(by: duration)
        }
    }

    private func makeLiveController(
        backend: FakeAudioBackend,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        selfOverrideExpiry: Duration = .seconds(1)
    ) async -> (CompanionVoiceController, CompanionSystemVoiceAudio, CompanionMockVoicePeer) {
        let audio = CompanionSystemVoiceAudio(backend: backend, now: now, selfOverrideExpiry: selfOverrideExpiry)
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
        let onToggleProbe: @MainActor (@escaping @MainActor () -> Void) -> Void
        var body: some View {
            // Deliberately omits .environment(\.companionVoiceController, ...) to prove the explicit closure path works.
            CompanionVoiceRouteControl(route: voice.route) { voice.setSpeaker($0) }
                .environment(\.companionVoiceRouteToggleProbe, onToggleProbe)
                .padding(20)
        }
    }

    private func waitUntil(
        timeoutIterations: Int = 100,
        _ condition: () -> Bool
    ) async throws {
        for _ in 0..<timeoutIterations {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for hosted view condition")
    }

    func testHostedRouteControlExposesSpeakerButtonAndVisibleSystemRoutePicker() async throws {
        let backend = FakeAudioBackend()
        let (controller, _, _) = await makeLiveController(backend: backend)
        defer { controller.shutdown() }

        var mountedToggle: (@MainActor () -> Void)?
        var probeUpdates = 0

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        let host = UIHostingController(rootView: HostedRouteFixture(voice: controller) { action in
            mountedToggle = action
            probeUpdates += 1
        })
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        defer { window.isHidden = true; window.rootViewController = nil }

        try await waitUntil { mountedToggle != nil }

        // Prove the system AVRoutePickerView is actually mounted, visible (alpha == 1, NOT 0.02), and >= 44x44 pt.
        let picker = try XCTUnwrap(findSubview(ofType: AVRoutePickerView.self, in: host.view))
        XCTAssertGreaterThanOrEqual(picker.alpha, 0.99, "AVRoutePickerView must be genuinely visible, not opacity 0.02")
        XCTAssertGreaterThanOrEqual(picker.bounds.width, 44)
        XCTAssertGreaterThanOrEqual(picker.bounds.height, 44)
        XCTAssertEqual(picker.accessibilityIdentifier, "voice-route-picker")
        XCTAssertNil(picker.accessibilityLabel, "Must not overwrite AVRoutePickerView's system accessibility label")

        // P3-4: accessibilityIdentifier "voice-route-picker" must be set in one place only (no duplicate wrapper ID).
        let pickerIdentifierMatches = findAccessibilityElements(identifier: "voice-route-picker", in: host.view)
        XCTAssertEqual(pickerIdentifierMatches.count, 1, "voice-route-picker identifier must appear once, not on both wrapper and UIView")

        // P3-3: Exercise the ACTUAL mounted Speaker button action (no @Environment(\.companionVoiceController)).
        let updatesBeforeOn = probeUpdates
        try XCTUnwrap(mountedToggle)()
        XCTAssertEqual(controller.route, .speaker)
        XCTAssertEqual(backend.overrideCalls, [true])

        // Wait for SwiftUI to re-render with route == .speaker, then toggle Speaker back OFF via the mounted control.
        try await waitUntil { probeUpdates > updatesBeforeOn }
        try XCTUnwrap(mountedToggle)()
        XCTAssertEqual(controller.route, .receiver)
        XCTAssertEqual(backend.overrideCalls, [true, false])
    }

    func testHostedCallViewRouteControlWorksWithoutEnvironmentController() async throws {
        let backend = FakeAudioBackend()
        let (controller, _, _) = await makeLiveController(backend: backend)
        let store = CompanionStore(service: CompanionPreviewService())
        defer {
            controller.shutdown()
            store.shutdown()
        }

        var mountedToggle: (@MainActor () -> Void)?
        var probeUpdates = 0

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.screen.bounds
        // Mount CompanionVoiceCallView directly WITHOUT .environment(\.companionVoiceController, ...).
        let host = UIHostingController(rootView: CompanionVoiceCallView(
            voice: controller,
            store: store,
            target: nil,
            openChat: { _ in },
            minimize: {}
        ).environment(\.companionVoiceRouteToggleProbe) { action in
            mountedToggle = action
            probeUpdates += 1
        })
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        defer { window.isHidden = true; window.rootViewController = nil }

        try await waitUntil { mountedToggle != nil }

        // Prove CompanionVoiceCallView.swift's explicit closure path toggles Speaker ON and OFF end-to-end.
        let updatesBeforeOn = probeUpdates
        try XCTUnwrap(mountedToggle)()
        XCTAssertEqual(controller.route, .speaker)
        XCTAssertEqual(backend.overrideCalls, [true])

        try await waitUntil { probeUpdates > updatesBeforeOn }
        try XCTUnwrap(mountedToggle)()
        XCTAssertEqual(controller.route, .receiver)
        XCTAssertEqual(backend.overrideCalls, [true, false])

        // Also confirm only a single voice-route-picker identifier exists in the full call screen.
        let pickerMatches = findAccessibilityElements(identifier: "voice-route-picker", in: host.view)
        XCTAssertEqual(pickerMatches.count, 1)
    }

    // MARK: - 6. P2-1: Live Backend Manual Audio Ordering

    func testLiveBackendSetsUseManualAudioBeforeActivationAndAudioEnabled() throws {
        let driver = RecordingRTCAudioDriver()
        let backend = CompanionLiveVoiceAudioBackend(driver: driver)

        try backend.activateSession(speakerOverride: true)

        XCTAssertEqual(driver.calls, [
            .setUseManualAudio(true),
            .lock,
            .setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP]),
            .setSessionActive(true, notifyOthers: false),
            .audioSessionDidActivate,
            .setAudioEnabled(true),
            .overrideOutputAudioPort(.speaker),
            .unlock,
        ])

        let manualIdx = try XCTUnwrap(driver.calls.firstIndex(of: .setUseManualAudio(true)))
        let didActivateIdx = try XCTUnwrap(driver.calls.firstIndex(of: .audioSessionDidActivate))
        let audioEnabledIdx = try XCTUnwrap(driver.calls.firstIndex(of: .setAudioEnabled(true)))
        let overrideIdx = try XCTUnwrap(driver.calls.firstIndex(of: .overrideOutputAudioPort(.speaker)))
        XCTAssertLessThan(manualIdx, didActivateIdx, "useManualAudio must be set before audioSessionDidActivate")
        XCTAssertLessThan(manualIdx, audioEnabledIdx, "useManualAudio must be set before isAudioEnabled")
        XCTAssertLessThan(audioEnabledIdx, overrideIdx, "overrideOutputAudioPort must run after isAudioEnabled")
    }

    // MARK: - 7. P2-2a: Late Notifications After Deactivate Are Ignored

    func testLateRouteChangeAfterDeactivateDoesNotLeakSpeakerIntoNextCall() async {
        let backend = FakeAudioBackend()
        let (controller, audio, _) = await makeLiveController(backend: backend)
        defer { controller.shutdown() }

        var eventsAfterEnd: [CompanionVoiceAudioEvent] = []
        controller.setSpeaker(true)
        XCTAssertEqual(controller.route, .speaker)
        XCTAssertTrue(audio.speakerOn)

        controller.end()
        XCTAssertFalse(audio.speakerOn)
        XCTAssertEqual(backend.deactivateCalls, 1)

        // Wrap onEvent to verify late callbacks also emit no audio events while inactive.
        let originalOnEvent = audio.onEvent
        audio.onEvent = { event in
            eventsAfterEnd.append(event)
            originalOnEvent?(event)
        }

        // Simulate notifications that were already queued on queue: .main before deactivate()/stopObserving().
        backend.simulateLateOverrideAfterDeactivate(port: .builtInSpeaker)
        backend.simulateInterruptionBegan()
        backend.simulateInterruptionEnded(shouldResume: true)
        backend.simulateMediaServicesReset()

        XCTAssertFalse(audio.speakerOn, "Late .override after deactivate must not set speakerOn")
        XCTAssertTrue(eventsAfterEnd.isEmpty, "Late notifications after deactivate must be ignored")

        // Restore controller's event handler and start the next call: Speaker must start OFF.
        audio.onEvent = originalOnEvent
        await controller.start(hostID: "host-1", hostName: "Mac", targetName: "Dispatcher")
        XCTAssertEqual(controller.phase, .live)
        XCTAssertEqual(backend.activateCalls.last, false, "Next call must activate with speakerOverride == false")
        XCTAssertFalse(audio.speakerOn)
        XCTAssertEqual(controller.route, .receiver)
    }

    // MARK: - 8. P2-2b: Async Self-Override Echo Races (Both Directions + Expiry)

    func testAsyncSelfOverrideEchoAfterWebRTCResetPreservesSpeakerAndReapplies() async {
        let backend = FakeAudioBackend()
        backend.overrideEchoMode = .queued
        let (controller, audio, _) = await makeLiveController(backend: backend)
        defer { controller.shutdown() }

        // Direction 1: User enables Speaker -> VoiceProcessingIO resets output to receiver BEFORE our
        // queued .override echo runs -> echo arrives seeing .builtInReceiver -> must NOT clear speakerOn
        // -> later WebRTC reconfigure restores Speaker!
        controller.setSpeaker(true)
        XCTAssertTrue(audio.speakerOn)
        XCTAssertEqual(backend.overrideCalls, [true])
        XCTAssertEqual(backend.pendingOverrideEchoCount, 1)

        backend.simulateWebRTCOutputResetWithoutReconfigureCallback()
        XCTAssertEqual(backend.currentOutputPort, .builtInReceiver)

        // Queued echo of our own setSpeaker(true) runs while port is already .builtInReceiver.
        backend.deliverNextQueuedOverrideEcho()
        XCTAssertTrue(audio.speakerOn, "Own async .override echo must never clear speakerOn")

        // Later handleWebRTCReconfigure runs and restores Speaker because speakerOn is still true.
        backend.simulateWebRTCReconfigureCallbackOnly()
        XCTAssertEqual(controller.route, .speaker)
        XCTAssertTrue(audio.speakerOn)
        XCTAssertEqual(backend.overrideCalls, [true, true])

        // Consume the echo from the re-applied override.
        backend.deliverAllQueuedOverrideEchoes()
        XCTAssertTrue(audio.speakerOn)

        // Genuine user pick in system picker (no pending self-override) MUST still clear speakerOn.
        backend.simulateUserPickedInSystemPicker(.builtInReceiver)
        XCTAssertFalse(audio.speakerOn, "Genuine user pick of iPhone must clear speakerOn")
        XCTAssertEqual(controller.route, .receiver)
        let overridesAfterPick = backend.overrideCalls.count
        backend.simulateWebRTCStartPlayOrRecordResettingToReceiver()
        XCTAssertEqual(backend.overrideCalls.count, overridesAfterPick)
    }

    func testAsyncSelfOverrideEchoRaceOppositeDirectionAndExternalPickAndExpiry() async {
        let clock = MutableMonotonicClock()
        let backend = FakeAudioBackend()
        backend.overrideEchoMode = .queued
        let (controller, audio, _) = await makeLiveController(
            backend: backend,
            now: { clock.current },
            selfOverrideExpiry: .seconds(1)
        )
        defer { controller.shutdown() }

        // Direction 2a: WebRTC reconfigure fires BEFORE our initial setSpeaker(true) echo runs,
        // queuing a second override echo; both echoes are consumed without clearing speakerOn,
        // and a subsequent genuine user pick still clears speakerOn.
        controller.setSpeaker(true)
        XCTAssertEqual(backend.pendingOverrideEchoCount, 1)
        backend.simulateWebRTCStartPlayOrRecordResettingToReceiver()
        XCTAssertEqual(backend.overrideCalls, [true, true])
        XCTAssertEqual(backend.pendingOverrideEchoCount, 2)
        backend.deliverAllQueuedOverrideEchoes()
        XCTAssertTrue(audio.speakerOn)
        XCTAssertEqual(controller.route, .speaker)

        // Direction 2b: Rapid Speaker ON -> OFF before the first echo arrives.
        // Even if a stale echo sees .builtInSpeaker, it must NOT flip speakerOn back to true.
        controller.setSpeaker(false)
        XCTAssertFalse(audio.speakerOn)
        backend.deliverAllQueuedOverrideEchoes()
        XCTAssertFalse(audio.speakerOn)

        controller.setSpeaker(true)
        controller.setSpeaker(false)
        XCTAssertFalse(audio.speakerOn)
        XCTAssertEqual(backend.pendingOverrideEchoCount, 2)
        backend.deliverAllQueuedOverrideEchoes()
        XCTAssertFalse(audio.speakerOn, "Stale ON echo after rapid OFF must not re-enable speakerOn")

        // Direction 2c: Rapid Speaker OFF -> ON before the OFF echo arrives must NOT clear speakerOn.
        controller.setSpeaker(true)
        backend.deliverAllQueuedOverrideEchoes()
        controller.setSpeaker(false)
        controller.setSpeaker(true)
        XCTAssertTrue(audio.speakerOn)
        XCTAssertEqual(backend.pendingOverrideEchoCount, 2)
        backend.deliverAllQueuedOverrideEchoes()
        XCTAssertTrue(audio.speakerOn, "Stale OFF echo after rapid ON must not clear speakerOn")

        // Genuine user pick of an external device (AirPods) in the system picker while a speaker
        // self-override is still pending MUST clear speakerOn (different, external port).
        controller.setSpeaker(false)
        backend.deliverAllQueuedOverrideEchoes()
        controller.setSpeaker(true)
        XCTAssertEqual(backend.pendingOverrideEchoCount, 1)
        backend.simulateUserPickedInSystemPicker(.bluetoothHFP)
        XCTAssertFalse(audio.speakerOn, "Genuine external pick in system picker must clear speakerOn even while a speaker echo is pending")
        XCTAssertEqual(controller.route, .bluetooth)
        backend.deliverAllQueuedOverrideEchoes()
        XCTAssertFalse(audio.speakerOn)

        // Bounded expiry: if an override echo never arrives, pending self-override expires so a later
        // genuine user pick of iPhone clears speakerOn.
        backend.overrideEchoMode = .none
        controller.setSpeaker(true)
        XCTAssertTrue(audio.speakerOn)
        clock.advance(by: .milliseconds(1200))
        backend.simulateUserPickedInSystemPicker(.builtInReceiver)
        XCTAssertFalse(audio.speakerOn, "Expired self-override must not swallow a later genuine user pick")
        XCTAssertEqual(controller.route, .receiver)
    }

    func testAsyncMainQueueOverrideEchoDoesNotClearSpeakerAfterWebRTCReset() async {
        let backend = FakeAudioBackend()
        backend.overrideEchoMode = .asyncMain
        let (controller, audio, _) = await makeLiveController(backend: backend)
        defer { controller.shutdown() }

        controller.setSpeaker(true)
        // Reset output synchronously before the Task { @MainActor } echo runs.
        backend.simulateWebRTCOutputResetWithoutReconfigureCallback()

        // Let the scheduled MainActor echo run.
        await Task.yield()
        await Task.yield()

        XCTAssertTrue(audio.speakerOn, "Async MainActor self-override echo must preserve speakerOn")
        backend.simulateWebRTCReconfigureCallbackOnly()
        await Task.yield()
        await Task.yield()

        XCTAssertEqual(controller.route, .speaker)
        XCTAssertTrue(audio.speakerOn)

        // Subsequent genuine user pick clears speakerOn.
        backend.simulateUserPickedInSystemPicker(.builtInReceiver)
        XCTAssertFalse(audio.speakerOn)
        XCTAssertEqual(controller.route, .receiver)
    }

    private func findSubview<T: UIView>(ofType type: T.Type, in root: UIView) -> T? {
        if let match = root as? T { return match }
        for child in root.subviews {
            if let found = findSubview(ofType: type, in: child) { return found }
        }
        return nil
    }

    private func accessibilityIdentifier(of element: NSObject) -> String? {
        if let view = element as? UIView {
            return view.accessibilityIdentifier
        }
        if let accElement = element as? UIAccessibilityElement {
            return accElement.accessibilityIdentifier
        }
        let sel = NSSelectorFromString("accessibilityIdentifier")
        if element.responds(to: sel), let value = element.perform(sel)?.takeUnretainedValue() as? String {
            return value
        }
        return nil
    }

    private func findAccessibilityElements(identifier: String, in root: UIView) -> [NSObject] {
        var matches: [NSObject] = []
        var visited: Set<ObjectIdentifier> = []

        func visit(_ element: NSObject) {
            let oid = ObjectIdentifier(element)
            guard visited.insert(oid).inserted else { return }
            if accessibilityIdentifier(of: element) == identifier {
                matches.append(element)
            }
            if let view = element as? UIView {
                for child in view.subviews {
                    visit(child)
                }
            }
            if let children = element.accessibilityElements as? [NSObject] {
                for child in children {
                    visit(child)
                }
            } else {
                let count = element.accessibilityElementCount()
                if count != NSNotFound && count > 0 {
                    for index in 0..<count {
                        if let child = element.accessibilityElement(at: index) as? NSObject {
                            visit(child)
                        }
                    }
                }
            }
        }

        visit(root)
        return matches
    }
}
