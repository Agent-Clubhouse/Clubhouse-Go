import AVFoundation
import Network
import UserNotifications
import WebRTC

// App-only voice adapters (#1024): libwebrtc (stasel/WebRTC, pinned), AVAudioSession and NWPathMonitor.
// None of them log SDP, candidates, addresses or transcript text.

/// One unified-plan peer connection with a single mic track. Offers are non-trickle: the broker exchange is one
/// request, so the offer waits (bounded) for ICE gathering and carries its candidates.
@MainActor final class CompanionWebRTCVoicePeer: CompanionVoicePeer {
    // ARC-only teardown; close() is called by the controller before release. See docs/isolated-deinit.md.
    nonisolated deinit {}
    var onStateChange: (@MainActor (CompanionVoicePeerState) -> Void)?

    private static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        // The phone's capture and playout go through our AVAudioSession configuration, not WebRTC's.
        RTCAudioSession.sharedInstance().useManualAudio = true
        return RTCPeerConnectionFactory(encoderFactory: nil, decoderFactory: nil)
    }()

    private let connection: RTCPeerConnection
    private let track: RTCAudioTrack
    private let delegate: Delegate
    private var gatheringWaiters: [CheckedContinuation<Void, Never>] = []
    private var gatheringComplete = false
    private var disconnectGrace: Task<Void, Never>?

    init() {
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.continualGatheringPolicy = .gatherOnce
        // The voice service supplies its own ICE candidates in the answer; no STUN/TURN servers of ours.
        config.iceServers = []
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let delegate = Delegate()
        self.delegate = delegate
        guard let connection = Self.factory.peerConnection(with: config, constraints: constraints, delegate: delegate) else {
            fatalError("RTCPeerConnectionFactory returned no peer connection")
        }
        self.connection = connection
        let source = Self.factory.audioSource(with: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
        track = Self.factory.audioTrack(with: source, trackId: "voice-mic")
        track.isEnabled = false
        connection.add(track, streamIds: ["voice"])
        delegate.owner = self
    }

    func makeOffer(iceRestart: Bool) async throws -> String {
        if iceRestart { connection.restartIce() }
        gatheringComplete = false
        let constraints = RTCMediaConstraints(mandatoryConstraints: ["OfferToReceiveAudio": "true", "OfferToReceiveVideo": "false"],
                                              optionalConstraints: nil)
        let offer = try await connection.offer(for: constraints)
        try await connection.setLocalDescription(offer)
        await waitForGathering(timeout: .seconds(3))
        guard let sdp = connection.localDescription?.sdp, !sdp.isEmpty else { throw CompanionVoiceFailure.network }
        return sdp
    }

    func accept(answerSDP: String) async throws {
        try await connection.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: answerSDP))
    }

    func setMicrophoneEnabled(_ enabled: Bool) { track.isEnabled = enabled }

    /// Group calls (#5189): a disabled remote audio track plays silence. Only the floor-holder's leg is enabled.
    func setRemoteAudioEnabled(_ enabled: Bool) {
        for transceiver in connection.transceivers where transceiver.mediaType == .audio {
            transceiver.receiver.track?.isEnabled = enabled
        }
    }

    /// The inbound audio level from WebRTC's own stats (RFC 8834 audioLevel, 0…1). Read only, never stored.
    func remoteAudioLevel() async -> Double {
        let report = await connection.statistics()
        for stat in report.statistics.values where stat.type == "inbound-rtp" && (stat.values["kind"] as? String) == "audio" {
            if let level = stat.values["audioLevel"] as? NSNumber { return level.doubleValue }
        }
        return 0
    }

    /// One stats read, as `remoteAudioLevel`; the hang-up drain monitor's own entry point.
    func remoteOutputLevel() async -> Double { await remoteAudioLevel() }

    func close() {
        disconnectGrace?.cancel(); disconnectGrace = nil
        track.isEnabled = false
        delegate.owner = nil
        connection.close()
        finishGathering()
    }

    private func waitForGathering(timeout: Duration) async {
        guard !gatheringComplete else { return }
        let deadline = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            self?.finishGathering()
        }
        await withCheckedContinuation { gatheringWaiters.append($0) }
        deadline.cancel()
    }

    private func finishGathering() {
        gatheringComplete = true
        let waiters = gatheringWaiters; gatheringWaiters = []
        waiters.forEach { $0.resume() }
    }

    fileprivate func gathering(_ state: RTCIceGatheringState) {
        if state == .complete { finishGathering() }
    }

    fileprivate func ice(_ state: RTCIceConnectionState) {
        switch state {
        case .connected, .completed:
            disconnectGrace?.cancel(); disconnectGrace = nil
            onStateChange?(.connected)
        case .disconnected:
            // ICE often recovers by itself within a couple of seconds; don't restart a healthy call for a blip.
            disconnectGrace?.cancel()
            disconnectGrace = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                self?.onStateChange?(.disconnected)
            }
        case .failed: onStateChange?(.failed)
        case .closed: onStateChange?(.closed)
        case .new, .checking, .count: onStateChange?(.connecting)
        @unknown default: break
        }
    }

    /// WebRTC calls its delegate on its own signaling thread; hop to the main actor with plain values only.
    nonisolated private final class Delegate: NSObject, RTCPeerConnectionDelegate, @unchecked Sendable {
        @MainActor weak var owner: CompanionWebRTCVoicePeer?
        func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
            Task { @MainActor [weak self] in self?.owner?.ice(newState) }
        }
        func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {
            Task { @MainActor [weak self] in self?.owner?.gathering(newState) }
        }
        func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
        func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
        func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
        func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
        func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
        func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
        func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
    }
}

/// `.playAndRecord` + `.voiceChat` (echo cancellation), Bluetooth HFP for AirPods and cars, CarPlay,
/// and reliable built-in Speaker override that survives WebRTC audio-unit reconfigures and interruptions.
@MainActor final class CompanionSystemVoiceAudio: CompanionVoiceAudio {
    private struct PendingSelfOverride {
        let id: UInt64
        let speaker: Bool
        let expiresAt: ContinuousClock.Instant
    }

    nonisolated deinit {}
    var onEvent: (@MainActor (CompanionVoiceAudioEvent) -> Void)?
    private let backend: any CompanionVoiceAudioSessionBackend
    private let now: @Sendable () -> ContinuousClock.Instant
    private let selfOverrideExpiry: Duration
    private(set) var speakerOn = false
    private var isActive = false
    /// The system call UI (CallKit) owns session activation for this call (#1040).
    private(set) var systemManaged = false
    /// This app activated the session itself (in-app-only path) and must deactivate it. Never set for a
    /// system-managed call, so a release after the system's End can't be mistaken for an app-owned session (#1073).
    private var appOwnsSession = false
    private var nextSelfOverrideID: UInt64 = 0
    private var pendingSelfOverrides: [PendingSelfOverride] = []
    private var lastReportedRoute: CompanionVoiceRoute?

    init(
        backend: (any CompanionVoiceAudioSessionBackend)? = nil,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        selfOverrideExpiry: Duration = .seconds(1)
    ) {
        // Default is constructed inside MainActor init, not as a default argument (which evaluates nonisolated).
        let resolved = backend ?? CompanionLiveVoiceAudioBackend()
        self.backend = resolved
        self.now = now
        self.selfOverrideExpiry = selfOverrideExpiry
        resolved.onInterruption = { [weak self] event in self?.handleInterruption(event) }
        resolved.onRouteChange = { [weak self] reason in self?.handleRouteChange(reason) }
        resolved.onMediaServicesReset = { [weak self] in self?.handleMediaReset() }
        resolved.onWebRTCReconfigure = { [weak self] in self?.handleWebRTCReconfigure() }
    }

    var route: CompanionVoiceRoute {
        backend.currentOutputPort.voiceRoute
    }

    func requestMicrophone() async -> Bool {
        await backend.requestMicrophone()
    }

    func activate() throws {
        // Defensive (#1040): while the system call UI owns the session, never setActive; reconfigure only.
        if systemManaged { try backend.configureSystemSession(); return }
        var activationOverrideID: UInt64?
        if isActive, speakerOn || backend.currentOutputPort == .builtInSpeaker {
            // Already observing (e.g. interruption resume or media-services reset): activateSession
            // calls overrideOutputAudioPort, which may post an asynchronous .override echo.
            activationOverrideID = recordPendingSelfOverride(speaker: speakerOn)
        }
        do {
            try backend.activateSession(speakerOverride: speakerOn)
        } catch {
            if let id = activationOverrideID {
                pendingSelfOverrides.removeAll { $0.id == id }
            }
            throw error
        }
        isActive = true
        appOwnsSession = true
        backend.startObserving()
        publishRoute(deviceRemoved: false)
    }

    /// Releases whatever this call holds, exactly once. A second release (for example `shutdown` after the call
    /// already finished) does nothing: it never deactivates a session the system owns, and never balances
    /// WebRTC's activation twice (#1073).
    func deactivate() {
        let wasActive = isActive
        isActive = false
        speakerOn = false
        pendingSelfOverrides.removeAll()
        lastReportedRoute = nil
        if systemManaged {
            // The system deactivates the session itself once its End completes; only WebRTC audio is released here.
            systemManaged = false
            backend.releaseSystemSession(audioWasActive: wasActive)
        } else if appOwnsSession {
            appOwnsSession = false
            backend.deactivateSession()
        }
    }

    // MARK: System call UI (#1040)

    func prepareForSystemCall() throws {
        try backend.configureSystemSession()
        systemManaged = true
        appOwnsSession = false
    }

    func systemAudioActivated() throws {
        guard systemManaged else { return }
        // Activation re-applies the speaker override; record it so its asynchronous echo never clears `speakerOn`
        // (a hold/resume must restore the speaker the person chose, #1045).
        var activationOverrideID: UInt64?
        if speakerOn || backend.currentOutputPort == .builtInSpeaker {
            activationOverrideID = recordPendingSelfOverride(speaker: speakerOn)
        }
        do {
            try backend.systemSessionDidActivate(speakerOverride: speakerOn)
        } catch {
            if let id = activationOverrideID { pendingSelfOverrides.removeAll { $0.id == id } }
            throw error
        }
        isActive = true
        backend.startObserving()
        publishRoute(deviceRemoved: false)
    }

    func systemAudioDeactivated() {
        guard systemManaged, isActive else { return }
        // Hold or another call: keep `speakerOn` so the next activation restores it.
        isActive = false
        pendingSelfOverrides.removeAll()
        lastReportedRoute = nil
        backend.systemSessionDidDeactivate()
    }

    func setSpeaker(_ on: Bool) {
        speakerOn = on
        guard isActive else { return }
        applyOverrideSafely(on)
        publishRoute(deviceRemoved: false)
    }

    private func publishRoute(deviceRemoved: Bool) {
        let current = route
        guard deviceRemoved || current != lastReportedRoute else { return }
        lastReportedRoute = current
        onEvent?(.routeChanged(current, deviceRemoved: deviceRemoved))
    }

    private func pruneExpiredSelfOverrides() {
        let current = now()
        pendingSelfOverrides.removeAll { $0.expiresAt <= current }
    }

    @discardableResult
    private func recordPendingSelfOverride(speaker: Bool) -> UInt64 {
        pruneExpiredSelfOverrides()
        nextSelfOverrideID &+= 1
        let id = nextSelfOverrideID
        pendingSelfOverrides.append(PendingSelfOverride(
            id: id,
            speaker: speaker,
            expiresAt: now().advanced(by: selfOverrideExpiry)
        ))
        return id
    }

    private func consumePendingSelfOverride(for port: CompanionVoiceAudioPortKind) -> Bool {
        pruneExpiredSelfOverrides()
        guard !pendingSelfOverrides.isEmpty else { return false }
        // A pending `speaker: true` override can echo while the route is `.builtInSpeaker` (normal)
        // or `.builtInReceiver` (if VoiceProcessingIO reset the port before the queued notification ran),
        // never an external port (which indicates a genuine user pick in the system route picker).
        // A pending `speaker: false` override can echo on non-speaker ports, or on `.builtInSpeaker`
        // only when `speakerOn` was rapidly toggled back on before the earlier OFF echo arrived.
        let matchIndex = pendingSelfOverrides.firstIndex { pending in
            if pending.speaker {
                return !port.isExternal
            } else {
                return port != .builtInSpeaker || speakerOn
            }
        }
        guard let index = matchIndex else { return false }
        pendingSelfOverrides.remove(at: index)
        return true
    }

    private func applyOverrideSafely(_ on: Bool) {
        let id = recordPendingSelfOverride(speaker: on)
        do {
            try backend.applySpeakerOverride(on)
        } catch {
            pendingSelfOverrides.removeAll { $0.id == id }
        }
    }

    private func handleInterruption(_ event: CompanionVoiceInterruptionEvent) {
        guard isActive else { return }
        switch event {
        case .began:
            onEvent?(.interruptionBegan)
        case .ended(let shouldResume):
            onEvent?(.interruptionEnded(shouldResume: shouldResume))
        }
    }

    private func handleRouteChange(_ reason: CompanionVoiceRouteChangeReason) {
        guard isActive else { return }
        let port = backend.currentOutputPort
        switch reason {
        case .oldDeviceUnavailable:
            // External route disconnected: never blast audio onto loudspeaker; reset to receiver and notify.
            speakerOn = false
            pendingSelfOverrides.removeAll { $0.speaker }
            publishRoute(deviceRemoved: true)

        case .newDeviceAvailable:
            // Newly connected AirPods / Bluetooth / car / wired headset takes over; drop any stale speaker desire.
            speakerOn = false
            pendingSelfOverrides.removeAll { $0.speaker }
            publishRoute(deviceRemoved: false)

        case .categoryChange, .routeConfigurationChange:
            // WebRTC / iOS category reconfigures can wipe overrideOutputAudioPort(.speaker) back to receiver.
            if speakerOn, port == .builtInReceiver {
                applyOverrideSafely(true)
            } else if port.isExternal {
                speakerOn = false
                pendingSelfOverrides.removeAll { $0.speaker }
            }
            publishRoute(deviceRemoved: false)

        case .override:
            // Explicit override (asynchronous echo of our own overrideOutputAudioPort, or user choosing
            // iPhone / an external device in AVRoutePickerView). Our own echo must never clear speakerOn
            // (even if VoiceProcessingIO already reset output to receiver) or flip it back on.
            if !consumePendingSelfOverride(for: port) {
                speakerOn = (port == .builtInSpeaker)
                if !speakerOn {
                    pendingSelfOverrides.removeAll { $0.speaker }
                }
            }
            publishRoute(deviceRemoved: false)

        case .other:
            if port.isExternal {
                speakerOn = false
                pendingSelfOverrides.removeAll { $0.speaker }
            }
            publishRoute(deviceRemoved: false)
        }
    }

    private func handleWebRTCReconfigure() {
        guard isActive else { return }
        let port = backend.currentOutputPort
        if speakerOn, port == .builtInReceiver {
            applyOverrideSafely(true)
        } else if port.isExternal {
            speakerOn = false
            pendingSelfOverrides.removeAll { $0.speaker }
        }
        publishRoute(deviceRemoved: false)
    }

    private func handleMediaReset() {
        guard isActive else { return }
        onEvent?(.reset)
    }
}

/// Reports a change of usable interface (Wi-Fi ↔ cellular, a new Wi-Fi network), never the first path.
@MainActor final class CompanionSystemVoicePath: CompanionVoicePathMonitoring {
    nonisolated deinit {}
    var onChange: (@MainActor () -> Void)?
    private var monitor: NWPathMonitor?
    private var signature: String?

    func start() {
        guard monitor == nil else { return }
        signature = nil
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            // Interface names and status only; never addresses.
            let next = "\(path.status == .satisfied)|" + path.availableInterfaces.map { "\($0.type)-\($0.name)" }.joined(separator: ",")
            let usable = path.status == .satisfied
            Task { @MainActor in self?.update(next, usable: usable) }
        }
        monitor.start(queue: DispatchQueue(label: "companion.voice.path"))
        self.monitor = monitor
    }

    func stop() { monitor?.cancel(); monitor = nil; signature = nil }

    private func update(_ next: String, usable: Bool) {
        guard monitor != nil else { return }
        defer { signature = next }
        guard let previous = signature, previous != next, usable else { return }
        onChange?()
    }
}

/// Local notification for `voice.attention` while the app isn't in front. It only invites a tap into the app.
@MainActor enum CompanionVoiceNotifications {
    static let category = "companion.voice.attention"
    /// Tapping the notification opens the call screen at its approval card.
    static var onOpen: (@MainActor () -> Void)?
    private static let router = Router()
    /// On the mic tap: routes a tapped notification. Shows nothing.
    static func prepare() {
        UNUserNotificationCenter.current().delegate = router
    }
    /// Once a call is live. iOS asks only the first time.
    static func requestPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }
    nonisolated private final class Router: NSObject, UNUserNotificationCenterDelegate, Sendable {
        func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
            guard response.notification.request.content.categoryIdentifier == CompanionVoiceNotifications.category else { return }
            await MainActor.run { CompanionVoiceNotifications.onOpen?() }
        }
        /// In the foreground the call screen already shows the card.
        func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions { [] }
    }
    static func approvalNeeded(agentName: String, hostName: String, hostID: String, agentID: String) {
        let content = UNMutableNotificationContent()
        content.title = "Approval needed"
        content.body = "\(agentName) on \(hostName) needs your approval. Open Clubhouse Go to review it."
        content.sound = .default
        content.categoryIdentifier = category
        content.userInfo = ["hostID": hostID, "agentID": agentID]
        let request = UNNotificationRequest(identifier: "voice-attention-\(hostID)-\(agentID)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}
