import AVFoundation
import CallKit
import WebRTC
import XCTest
@testable import ClubhouseGo

/// #1040: the system call UI (CallKit) for outgoing voice calls, driven through a fake provider/controller seam.
/// Real lock-screen, car and incoming-call behaviour is device-only (see the issue's device checklist).
@MainActor final class CompanionVoiceCallKitTests: XCTestCase {
    /// Stands in for both CXProvider and CXCallController. Requested transactions are recorded and, like the system,
    /// performed on the adapter; the system's own actions (lock screen, car, another call) use `systemPerforms`.
    @MainActor private final class FakeSystem: CompanionCallKitProviding, CompanionCallKitRequesting {
        nonisolated deinit {}
        weak var callKit: CompanionCallKitVoiceCall?
        /// Action kinds whose transaction the system refuses: "start", "end", "mute", "held".
        var refused: Set<String> = []
        var performsRequests = true
        var activatesAudioOnStart = true
        private(set) var requested: [CXCallAction] = []
        private(set) var performed: [(kind: String, fulfilled: Bool)] = []
        private(set) var prepares = 0
        private(set) var updates: [CXCallUpdate] = []
        private(set) var connecting: [UUID] = []
        private(set) var connected: [UUID] = []
        private(set) var ended: [(id: UUID, reason: CXCallEndedReason)] = []

        func setDelegate(_ delegate: any CXProviderDelegate) {}
        func prepare() { prepares += 1 }
        func reportOutgoingCall(_ id: UUID, startedConnectingAt date: Date?) { connecting.append(id) }
        func reportOutgoingCall(_ id: UUID, connectedAt date: Date?) { connected.append(id) }
        func reportCall(_ id: UUID, updated update: CXCallUpdate) { updates.append(update) }
        func reportCall(_ id: UUID, endedAt date: Date?, reason: CXCallEndedReason) { ended.append((id, reason)) }

        func request(_ transaction: CXTransaction) async throws {
            let actions = transaction.actions.compactMap { $0 as? CXCallAction }
            requested.append(contentsOf: actions)
            if actions.contains(where: { refused.contains(Self.kind($0)) }) {
                throw NSError(domain: "CompanionVoiceCallKitTests.refused", code: 1)
            }
            guard performsRequests else { return }
            for action in actions { _ = systemPerforms(action) }
        }

        @discardableResult func systemPerforms(_ action: CXCallAction) -> Bool {
            guard let callKit else { return false }
            let fulfilled = callKit.handle(action)
            performed.append((Self.kind(action), fulfilled))
            guard fulfilled else { return false }
            // What the system does with the audio session after each fulfilled action.
            switch action {
            case is CXStartCallAction where activatesAudioOnStart: callKit.audioSessionActivated()
            case is CXEndCallAction: callKit.audioSessionDeactivated()
            case let hold as CXSetHeldCallAction: hold.isOnHold ? callKit.audioSessionDeactivated() : callKit.audioSessionActivated()
            default: break
            }
            return true
        }

        func requests(_ kind: String) -> [CXCallAction] { requested.filter { Self.kind($0) == kind } }

        static func kind(_ action: CXCallAction) -> String {
            switch action {
            case is CXStartCallAction: "start"
            case is CXEndCallAction: "end"
            case is CXSetMutedCallAction: "mute"
            case is CXSetHeldCallAction: "held"
            default: "other"
            }
        }
    }

    /// Records the live backend's AVAudioSession/RTCAudioSession calls (ordering invariants from #1045).
    @MainActor private final class RecordingDriver: CompanionVoiceRTCAudioDriver {
        enum Call: Equatable {
            case manualAudio(Bool), lock, unlock, category, sessionActive(Bool), didActivate, didDeactivate
            case audioEnabled(Bool), override(AVAudioSession.PortOverride), addDelegate, removeDelegate
        }
        nonisolated deinit {}
        var currentOutputPort: CompanionVoiceAudioPortKind = .builtInReceiver
        private(set) var calls: [Call] = []
        func requestMicrophone() async -> Bool { true }
        func setUseManualAudio(_ enabled: Bool) { calls.append(.manualAudio(enabled)) }
        func lockForConfiguration() { calls.append(.lock) }
        func unlockForConfiguration() { calls.append(.unlock) }
        func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions) throws {
            XCTAssertEqual(category, .playAndRecord); XCTAssertEqual(mode, .voiceChat); XCTAssertEqual(options, [.allowBluetoothHFP])
            calls.append(.category)
        }
        func setSessionActive(_ active: Bool, notifyOthers: Bool) throws { calls.append(.sessionActive(active)) }
        func audioSessionDidActivate() { calls.append(.didActivate) }
        func audioSessionDidDeactivate() { calls.append(.didDeactivate) }
        func setAudioEnabled(_ enabled: Bool) { calls.append(.audioEnabled(enabled)) }
        func overrideOutputAudioPort(_ override: AVAudioSession.PortOverride) throws {
            calls.append(.override(override))
            currentOutputPort = override == .speaker ? .builtInSpeaker : .builtInReceiver
        }
        func addRTCDelegate(_ delegate: RTCAudioSessionDelegate) { calls.append(.addDelegate) }
        func removeRTCDelegate(_ delegate: RTCAudioSessionDelegate) { calls.append(.removeDelegate) }
        func reset() { calls = [] }
    }

    private struct Harness {
        let controller: CompanionVoiceController
        let callKit: CompanionCallKitVoiceCall
        let system: FakeSystem
        let broker: CompanionMockVoiceBroker
        let peer: CompanionMockVoicePeer
    }

    private let callID = UUID(uuidString: "00000000-0000-0000-0000-000000001040")!

    private func makeHarness(audio: (any CompanionVoiceAudio)? = nil, system: FakeSystem? = nil,
                             startTimeout: Duration = .seconds(5)) -> Harness {
        let audio = audio ?? CompanionMockVoiceAudio(), system = system ?? FakeSystem()
        let id = callID
        let callKit = CompanionCallKitVoiceCall(provider: system, requester: system, makeUUID: { id }, startTimeout: startTimeout)
        system.callKit = callKit
        let broker = CompanionMockVoiceBroker(), peer = CompanionMockVoicePeer()
        let controller = CompanionVoiceController(
            broker: broker, makePeer: { peer }, audio: audio, pathMonitor: CompanionMockVoicePath(),
            disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion),
            systemCall: callKit)
        return Harness(controller: controller, callKit: callKit, system: system, broker: broker, peer: peer)
    }

    private func startLive(_ h: Harness) async {
        await h.controller.start(hostID: "host-secret-id", hostName: "Mason's MacBook Pro", targetName: "Navi")
        XCTAssertEqual(h.controller.phase, .live)
    }

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    // MARK: Configuration and privacy

    func testConfigurationKeepsCallsOutOfRecentsAndShowsOnlyAGenericName() async {
        let configuration = CompanionCallKitVoiceCall.makeConfiguration()
        XCTAssertFalse(configuration.includesCallsInRecents)
        XCTAssertFalse(configuration.supportsVideo)
        XCTAssertEqual(configuration.supportedHandleTypes, [.generic])
        XCTAssertEqual(configuration.maximumCallGroups, 1)
        XCTAssertEqual(configuration.maximumCallsPerCallGroup, 1)

        let handle = CompanionCallKitVoiceCall.makeHandle()
        XCTAssertEqual(handle.type, .generic)
        XCTAssertEqual(handle.value, "Clubhouse voice call")
        let update = CompanionCallKitVoiceCall.makeCallUpdate()
        XCTAssertEqual(update.localizedCallerName, "Clubhouse voice call")
        XCTAssertEqual(update.remoteHandle?.type, .generic)
        XCTAssertEqual(update.remoteHandle?.value, handle.value)
        XCTAssertTrue(update.supportsHolding)
        XCTAssertFalse(update.hasVideo)

        // What a real call sends: no computer, agent, person or id anywhere in the handle or name.
        let h = makeHarness()
        await startLive(h)
        defer { h.controller.shutdown() }
        let start = try! XCTUnwrap(h.system.requests("start").first as? CXStartCallAction)
        XCTAssertEqual(start.handle.type, .generic)
        XCTAssertEqual(start.handle.value, handle.value)
        XCTAssertNil(start.contactIdentifier)
        XCTAssertFalse(start.isVideo)
        let shown = [start.handle.value] + h.system.updates.flatMap { [$0.localizedCallerName ?? "", $0.remoteHandle?.value ?? ""] }
        for detail in ["Mason", "MacBook", "Navi", "host-secret-id", "Dispatcher"] {
            XCTAssertFalse(shown.contains { $0.contains(detail) }, "\(detail) reached CallKit")
        }
    }

    // MARK: Start → fulfil → didActivate

    func testStartFulfilsThenDidActivateEnablesWebRTCAudioInOrder() async {
        let driver = RecordingDriver()
        let audio = CompanionSystemVoiceAudio(backend: CompanionLiveVoiceAudioBackend(driver: driver))
        let system = FakeSystem()
        system.activatesAudioOnStart = false
        let h = makeHarness(audio: audio, system: system)
        await startLive(h)
        defer { h.controller.shutdown() }

        XCTAssertTrue(h.controller.usesSystemCall)
        XCTAssertEqual(h.system.prepares, 1)
        XCTAssertEqual(h.system.performed.first?.kind, "start")
        XCTAssertEqual(h.system.performed.first?.fulfilled, true)
        XCTAssertEqual(h.system.connecting, [callID])
        XCTAssertEqual(h.system.connected, [callID], "the call reports connected once WebRTC connects")
        // Inside the start action: manual audio, then the category. The system activates the session, not the app.
        XCTAssertEqual(driver.calls, [.manualAudio(true), .lock, .category, .unlock])
        XCTAssertFalse(driver.calls.contains(.audioEnabled(true)), "WebRTC audio waits for didActivate")

        driver.reset()
        h.callKit.audioSessionActivated()
        XCTAssertEqual(driver.calls, [.manualAudio(true), .lock, .didActivate, .audioEnabled(true), .override(.none), .unlock, .addDelegate])
        XCTAssertFalse(driver.calls.contains(.sessionActive(true)))

        // App End: WebRTC audio released, the session itself is left to the system (no setActive(false)).
        driver.reset()
        h.controller.end()
        XCTAssertFalse(driver.calls.contains(.sessionActive(false)))
        XCTAssertTrue(driver.calls.contains(.audioEnabled(false)))
        XCTAssertEqual(driver.calls.filter { $0 == .didDeactivate }.count, 1)
        await settle()
        // The system's didDeactivate after the End is harmless and never deactivates WebRTC twice.
        XCTAssertEqual(driver.calls.filter { $0 == .didDeactivate }.count, 1)
    }

    // MARK: Mute

    func testSystemMuteAndAppMuteStayInSync() async {
        let h = makeHarness()
        await startLive(h)
        defer { h.controller.shutdown() }
        XCTAssertTrue(h.peer.microphoneEnabled)

        // Lock screen Mute → the app's mute.
        XCTAssertTrue(h.system.systemPerforms(CXSetMutedCallAction(call: callID, muted: true)))
        XCTAssertTrue(h.controller.isMuted)
        XCTAssertFalse(h.peer.microphoneEnabled)
        await settle()
        XCTAssertTrue(h.system.requests("mute").isEmpty, "the system's own mute is not echoed back")

        // In-app Unmute → a CallKit mute transaction, performed once with no loop.
        h.controller.toggleMute()
        XCTAssertFalse(h.controller.isMuted)
        XCTAssertTrue(h.peer.microphoneEnabled)
        await settle()
        let unmute = h.system.requests("mute").compactMap { $0 as? CXSetMutedCallAction }
        XCTAssertEqual(unmute.map(\.isMuted), [false])
        XCTAssertEqual(unmute.first?.callUUID, callID)

        h.controller.toggleMute()
        await settle()
        XCTAssertEqual(h.system.requests("mute").compactMap { ($0 as? CXSetMutedCallAction)?.isMuted }, [false, true])
        XCTAssertTrue(h.controller.isMuted)
        XCTAssertEqual(h.controller.phase, .live)
    }

    // MARK: Hold

    func testSystemHoldPausesAndResumeContinuesWithoutEnding() async {
        let audio = CompanionMockVoiceAudio()
        let h = makeHarness(audio: audio)
        await startLive(h)
        defer { h.controller.shutdown() }
        XCTAssertEqual(audio.systemActivations, 1)

        XCTAssertTrue(h.system.systemPerforms(CXSetHeldCallAction(call: callID, onHold: true)))
        XCTAssertTrue(h.controller.isOnHold)
        XCTAssertTrue(h.controller.isInterrupted)
        XCTAssertFalse(h.peer.microphoneEnabled)
        XCTAssertEqual(audio.systemDeactivations, 1)
        XCTAssertEqual(h.controller.phase, .live)
        await settle()
        XCTAssertTrue(h.broker.hangUps.isEmpty, "hold never ends the call")
        XCTAssertTrue(h.system.requests("mute").isEmpty, "hold shows as hold, not mute")

        // In-app Resume asks the system; its resume (setHeld false + didActivate) brings the mic back.
        h.controller.resumeAfterInterruption()
        await settle()
        XCTAssertEqual(h.system.requests("held").compactMap { ($0 as? CXSetHeldCallAction)?.isOnHold }, [false])
        XCTAssertFalse(h.controller.isOnHold)
        XCTAssertFalse(h.controller.isInterrupted)
        XCTAssertTrue(h.peer.microphoneEnabled)
        XCTAssertEqual(audio.systemActivations, 2)
        XCTAssertEqual(audio.activations, 0, "the app never activates the session itself on the CallKit path")
        XCTAssertEqual(h.controller.phase, .live)
    }

    func testSystemRefusingResumeKeepsTheCallHeld() async {
        let h = makeHarness()
        h.system.refused = ["held"]
        await startLive(h)
        defer { h.controller.shutdown() }
        h.system.systemPerforms(CXSetHeldCallAction(call: callID, onHold: true))
        h.controller.resumeAfterInterruption()
        await settle()
        XCTAssertTrue(h.controller.isOnHold)
        XCTAssertFalse(h.peer.microphoneEnabled)
        XCTAssertEqual(h.controller.phase, .live)
    }

    func testHoldAndResumeRestoreTheSpeaker() async {
        let driver = RecordingDriver()
        let audio = CompanionSystemVoiceAudio(backend: CompanionLiveVoiceAudioBackend(driver: driver))
        let h = makeHarness(audio: audio)
        await startLive(h)
        defer { h.controller.shutdown() }
        h.controller.setSpeaker(true)
        XCTAssertEqual(h.controller.route, .speaker)

        h.system.systemPerforms(CXSetHeldCallAction(call: callID, onHold: true))
        XCTAssertTrue(audio.speakerOn, "hold keeps the person's speaker choice")
        driver.reset()
        h.system.systemPerforms(CXSetHeldCallAction(call: callID, onHold: false))
        // Re-applied only after WebRTC audio is enabled (#1045).
        let enabled = driver.calls.firstIndex(of: .audioEnabled(true))
        let speaker = driver.calls.firstIndex(of: .override(.speaker))
        XCTAssertNotNil(enabled); XCTAssertNotNil(speaker)
        if let enabled, let speaker { XCTAssertLessThan(enabled, speaker) }
        XCTAssertEqual(h.controller.route, .speaker)
        XCTAssertTrue(audio.speakerOn)
    }

    // MARK: End

    func testSystemEndUsesTheSameHangUpPathAsTheInAppEnd() async {
        var finalized: [CompanionVoiceCallRecord] = []
        let h = makeHarness()
        h.controller.onFinalized = { finalized.append($0) }
        await startLive(h)
        defer { h.controller.shutdown() }
        let session = try! XCTUnwrap(h.controller.sessionID)

        XCTAssertTrue(h.system.systemPerforms(CXEndCallAction(call: callID)))
        await settle()
        XCTAssertEqual(h.controller.phase, .ended(.hangup))
        XCTAssertEqual(h.broker.hangUps, [session])
        XCTAssertEqual(finalized.count, 1)
        XCTAssertTrue(h.system.requests("end").isEmpty, "the system already ended its call")
        XCTAssertTrue(h.system.ended.isEmpty)
        XCTAssertFalse(h.controller.usesSystemCall)
        XCTAssertNil(h.callKit.callID)
    }

    func testAppEndReportsToCallKit() async {
        let h = makeHarness()
        await startLive(h)
        defer { h.controller.shutdown() }
        let session = try! XCTUnwrap(h.controller.sessionID)

        h.controller.end()
        await settle()
        XCTAssertEqual(h.controller.phase, .ended(.hangup))
        XCTAssertEqual(h.broker.hangUps, [session])
        XCTAssertEqual(h.system.requests("end").map(\.callUUID), [callID])
        // The system performs the End it was asked for; the call screen stays (no dismiss, no second hang-up).
        XCTAssertEqual(h.system.performed.last?.kind, "end")
        XCTAssertEqual(h.system.performed.last?.fulfilled, true)
        XCTAssertEqual(h.controller.phase, .ended(.hangup))
        XCTAssertEqual(h.broker.hangUps, [session])
    }

    func testRemoteEndAndFailureAreReportedNotRequested() async {
        let h = makeHarness()
        await startLive(h)
        h.controller.handle(.ended(.lifetimeCap, sessionID: nil), hostID: "host-secret-id")
        await settle()
        XCTAssertTrue(h.system.requests("end").isEmpty)
        XCTAssertEqual(h.system.ended.map(\.id), [callID])
        XCTAssertEqual(h.system.ended.first?.reason, .remoteEnded)
        XCTAssertEqual(CompanionCallKitVoiceCall.endedReason(.failed(.network)), .failed)
        XCTAssertEqual(CompanionCallKitVoiceCall.endedReason(.ended(.lostConnection)), .failed)
        h.controller.shutdown()
    }

    func testRefusedEndTransactionStillEndsTheSystemCall() async {
        let h = makeHarness()
        h.system.refused = ["end"]
        await startLive(h)
        h.controller.end()
        await settle()
        XCTAssertEqual(h.controller.phase, .ended(.hangup))
        XCTAssertEqual(h.system.ended.map(\.id), [callID])
        h.controller.shutdown()
    }

    // MARK: Fallback

    func testRefusedStartFallsBackToTheInAppPath() async {
        let audio = CompanionMockVoiceAudio()
        let system = FakeSystem()
        system.refused = ["start"]
        let h = makeHarness(audio: audio, system: system)
        await startLive(h)
        defer { h.controller.shutdown() }
        XCTAssertFalse(h.controller.usesSystemCall)
        XCTAssertEqual(audio.activations, 1, "the app activates its own session, as before CallKit")
        XCTAssertFalse(audio.systemPrepared)
        XCTAssertTrue(h.peer.microphoneEnabled)

        // Nothing else goes to CallKit for this call.
        h.controller.toggleMute()
        h.controller.end()
        await settle()
        XCTAssertEqual(h.system.requested.count, 1)
        XCTAssertTrue(h.system.ended.isEmpty)
        XCTAssertEqual(h.broker.hangUps.count, 1)
    }

    func testStartThatNeverPerformsTimesOutToTheInAppPath() async {
        let audio = CompanionMockVoiceAudio()
        let system = FakeSystem()
        system.performsRequests = false
        let h = makeHarness(audio: audio, system: system, startTimeout: .milliseconds(50))
        await startLive(h)
        defer { h.controller.shutdown() }
        XCTAssertFalse(h.controller.usesSystemCall)
        XCTAssertEqual(audio.activations, 1)
        // A late start action from the system is refused, so no second call appears.
        XCTAssertFalse(h.callKit.handle(CXStartCallAction(call: callID, handle: CompanionCallKitVoiceCall.makeHandle())))
    }

    func testFailedAudioPrepareFailsTheStartAndFallsBack() async {
        let audio = CompanionMockVoiceAudio()
        audio.activationFails = true
        let h = makeHarness(audio: audio)
        await h.controller.start(hostID: "h", hostName: "Mac", targetName: "Dispatcher")
        defer { h.controller.shutdown() }
        XCTAssertEqual(h.system.performed.first?.kind, "start")
        XCTAssertEqual(h.system.performed.first?.fulfilled, false)
        XCTAssertFalse(h.controller.usesSystemCall)
        // The fallback's own activation fails the same way: the existing readable failure.
        XCTAssertEqual(h.controller.phase, .failed(.audioUnavailable))
    }

    func testNoSystemCallKeepsTheInAppPath() async {
        let audio = CompanionMockVoiceAudio()
        let controller = CompanionVoiceController(
            broker: CompanionMockVoiceBroker(), makePeer: { CompanionMockVoicePeer() }, audio: audio,
            pathMonitor: CompanionMockVoicePath(),
            disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion))
        await controller.start(hostID: "h", hostName: "Mac", targetName: "Dispatcher")
        XCTAssertEqual(controller.phase, .live)
        XCTAssertFalse(controller.usesSystemCall)
        XCTAssertEqual(audio.activations, 1)
        controller.shutdown()
    }

    // MARK: Interruptions and routes

    func testIncomingPhoneCallHoldsThenEndAndAcceptHangsUp() async {
        let audio = CompanionMockVoiceAudio()
        let h = makeHarness(audio: audio)
        await startLive(h)
        defer { h.controller.shutdown() }
        let session = try! XCTUnwrap(h.controller.sessionID)

        // A phone call rings: the audio session is interrupted and the system holds this call ("Hold & Accept").
        audio.send(.interruptionBegan)
        XCTAssertTrue(h.controller.isInterrupted)
        XCTAssertTrue(h.system.systemPerforms(CXSetHeldCallAction(call: callID, onHold: true)))
        XCTAssertFalse(h.peer.microphoneEnabled)
        XCTAssertEqual(h.controller.phase, .live)
        await settle()
        XCTAssertTrue(h.broker.hangUps.isEmpty)

        // The person then picks End on the held call (or "End & Accept"): the same hang-up path.
        XCTAssertTrue(h.system.systemPerforms(CXEndCallAction(call: callID)))
        await settle()
        XCTAssertEqual(h.controller.phase, .ended(.hangup))
        XCTAssertEqual(h.broker.hangUps, [session])
    }

    func testInterruptionThatResumesByItselfReactivatesWithoutCallKitHold() async {
        let audio = CompanionMockVoiceAudio()
        let h = makeHarness(audio: audio)
        await startLive(h)
        defer { h.controller.shutdown() }
        audio.send(.interruptionBegan)
        XCTAssertFalse(h.peer.microphoneEnabled)
        audio.send(.interruptionEnded(shouldResume: true))
        XCTAssertFalse(h.controller.isInterrupted)
        XCTAssertTrue(h.peer.microphoneEnabled)
        await settle()
        XCTAssertTrue(h.system.requests("held").isEmpty)
        XCTAssertTrue(h.system.requests("mute").isEmpty)
    }

    func testRouteLossSafetyMuteShowsInTheSystemCallUI() async {
        let audio = CompanionMockVoiceAudio()
        let h = makeHarness(audio: audio)
        await startLive(h)
        defer { h.controller.shutdown() }
        audio.send(.routeChanged(.bluetooth, deviceRemoved: false))
        audio.send(.routeChanged(.receiver, deviceRemoved: true))
        XCTAssertTrue(h.controller.isMuted)
        XCTAssertEqual(h.controller.route, .receiver)
        await settle()
        XCTAssertEqual(h.system.requests("mute").compactMap { ($0 as? CXSetMutedCallAction)?.isMuted }, [true])
        // Unmuting from the lock screen is the person's choice and clears the safety mute, like the in-app button.
        h.system.systemPerforms(CXSetMutedCallAction(call: callID, muted: false))
        XCTAssertFalse(h.controller.isMuted)
        XCTAssertTrue(h.peer.microphoneEnabled)
    }

    func testProviderResetEndsTheCallLikeASystemEnd() async {
        let h = makeHarness()
        await startLive(h)
        defer { h.controller.shutdown() }
        h.callKit.providerDidReset()
        await settle()
        XCTAssertEqual(h.controller.phase, .ended(.hangup))
        XCTAssertEqual(h.broker.hangUps.count, 1)
    }
}
