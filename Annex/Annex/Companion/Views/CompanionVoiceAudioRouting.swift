import AVFoundation
import Foundation
import WebRTC

// Injectable audio-session and WebRTC audio-routing seam (#1045).
// Keeps AVAudioSession + RTCAudioSession locking, category options, and delegate forwarding
// testable without real hardware, while ensuring Speaker overrides survive WebRTC reconfigures.

/// Platform-free representation of an AVAudioSession output port.
nonisolated enum CompanionVoiceAudioPortKind: Equatable, Sendable {
    case builtInReceiver
    case builtInSpeaker
    case bluetoothHFP
    case bluetoothA2DP
    case bluetoothLE
    case carAudio
    case headphones
    case usbAudio
    case lineOut
    case other

    init(portType: AVAudioSession.Port) {
        switch portType {
        case .builtInReceiver: self = .builtInReceiver
        case .builtInSpeaker: self = .builtInSpeaker
        case .bluetoothHFP: self = .bluetoothHFP
        case .bluetoothA2DP: self = .bluetoothA2DP
        case .bluetoothLE: self = .bluetoothLE
        case .carAudio: self = .carAudio
        case .headphones: self = .headphones
        case .usbAudio: self = .usbAudio
        case .lineOut: self = .lineOut
        default: self = .other
        }
    }

    var voiceRoute: CompanionVoiceRoute {
        switch self {
        case .builtInReceiver: .receiver
        case .builtInSpeaker: .speaker
        case .bluetoothHFP, .bluetoothA2DP, .bluetoothLE: .bluetooth
        case .carAudio: .car
        case .headphones, .usbAudio, .lineOut: .headphones
        case .other: .other
        }
    }

    var isExternal: Bool {
        switch self {
        case .bluetoothHFP, .bluetoothA2DP, .bluetoothLE, .carAudio, .headphones, .usbAudio, .lineOut: true
        case .builtInReceiver, .builtInSpeaker, .other: false
        }
    }
}

nonisolated enum CompanionVoiceRouteChangeReason: Equatable, Sendable {
    case newDeviceAvailable
    case oldDeviceUnavailable
    case categoryChange
    case override
    case routeConfigurationChange
    case other

    init(avReason: AVAudioSession.RouteChangeReason?) {
        switch avReason {
        case .newDeviceAvailable: self = .newDeviceAvailable
        case .oldDeviceUnavailable: self = .oldDeviceUnavailable
        case .categoryChange: self = .categoryChange
        case .override: self = .override
        case .routeConfigurationChange: self = .routeConfigurationChange
        default: self = .other
        }
    }
}

nonisolated enum CompanionVoiceInterruptionEvent: Equatable, Sendable {
    case began
    case ended(shouldResume: Bool)
}

/// Narrow MainActor seam over AVAudioSession + RTCAudioSession so routing logic is unit-testable.
@MainActor protocol CompanionVoiceAudioSessionBackend: AnyObject {
    var currentOutputPort: CompanionVoiceAudioPortKind { get }
    var onInterruption: (@MainActor (CompanionVoiceInterruptionEvent) -> Void)? { get set }
    var onRouteChange: (@MainActor (CompanionVoiceRouteChangeReason) -> Void)? { get set }
    var onMediaServicesReset: (@MainActor () -> Void)? { get set }
    var onWebRTCReconfigure: (@MainActor () -> Void)? { get set }

    func requestMicrophone() async -> Bool
    func activateSession(speakerOverride: Bool) throws
    func deactivateSession()
    func applySpeakerOverride(_ on: Bool) throws
    func startObserving()
    func stopObserving()
}

/// Live iOS implementation backed by `AVAudioSession` and `RTCAudioSession`.
/// Every category/active/override call runs inside `RTCAudioSession.lockForConfiguration()`,
/// uses `.playAndRecord` + `.voiceChat` + `[.allowBluetoothHFP]` (omitting `.allowBluetoothA2DP`
/// which conflicts with bidirectional voice-chat HFP/car audio), and applies the speaker override
/// AFTER `rtc.isAudioEnabled = true` so WebRTC's audio unit does not wipe it.
@MainActor final class CompanionLiveVoiceAudioBackend: CompanionVoiceAudioSessionBackend {
    // ARC-only teardown; stopObserving()/deactivateSession() are called by CompanionSystemVoiceAudio.deactivate().
    nonisolated deinit {}

    var onInterruption: (@MainActor (CompanionVoiceInterruptionEvent) -> Void)?
    var onRouteChange: (@MainActor (CompanionVoiceRouteChangeReason) -> Void)?
    var onMediaServicesReset: (@MainActor () -> Void)?
    var onWebRTCReconfigure: (@MainActor () -> Void)?

    private var observers: [NSObjectProtocol] = []
    private var rtcDelegate: RTCDelegate?

    var currentOutputPort: CompanionVoiceAudioPortKind {
        guard let output = AVAudioSession.sharedInstance().currentRoute.outputs.first else {
            return .other
        }
        return CompanionVoiceAudioPortKind(portType: output.portType)
    }

    func requestMicrophone() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return true
        case .denied: return false
        default: return await AVAudioApplication.requestRecordPermission()
        }
    }

    func activateSession(speakerOverride: Bool) throws {
        let session = AVAudioSession.sharedInstance()
        let rtc = RTCAudioSession.sharedInstance()
        rtc.lockForConfiguration()
        defer { rtc.unlockForConfiguration() }
        // Bidirectional voice chat with Bluetooth HFP (AirPods and car hands-free) and CarPlay.
        // Do not mix output-only .allowBluetoothA2DP into .voiceChat, which can break car HFP and speaker overrides.
        try rtc.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP])
        try session.setActive(true)
        rtc.audioSessionDidActivate(session)
        rtc.isAudioEnabled = true
        // Apply port override AFTER enabling WebRTC audio so VoiceProcessingIO startup does not reset it.
        try rtc.overrideOutputAudioPort(speakerOverride ? .speaker : .none)
    }

    func deactivateSession() {
        stopObserving()
        let session = AVAudioSession.sharedInstance()
        let rtc = RTCAudioSession.sharedInstance()
        rtc.lockForConfiguration()
        defer { rtc.unlockForConfiguration() }
        try? rtc.overrideOutputAudioPort(.none)
        rtc.isAudioEnabled = false
        rtc.audioSessionDidDeactivate(session)
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
    }

    func applySpeakerOverride(_ on: Bool) throws {
        let rtc = RTCAudioSession.sharedInstance()
        rtc.lockForConfiguration()
        defer { rtc.unlockForConfiguration() }
        try rtc.overrideOutputAudioPort(on ? .speaker : .none)
    }

    func startObserving() {
        if rtcDelegate == nil {
            let delegate = RTCDelegate()
            delegate.owner = self
            RTCAudioSession.sharedInstance().add(delegate)
            rtcDelegate = delegate
        }
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
            let options = AVAudioSession.InterruptionOptions(rawValue: note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
            MainActor.assumeIsolated {
                switch type {
                case .began: self?.onInterruption?(.began)
                case .ended: self?.onInterruption?(.ended(shouldResume: options.contains(.shouldResume)))
                default: break
                }
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init)
            MainActor.assumeIsolated {
                self?.onRouteChange?(CompanionVoiceRouteChangeReason(avReason: reason))
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.onMediaServicesReset?() }
        })
    }

    func stopObserving() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        if let delegate = rtcDelegate {
            delegate.owner = nil
            RTCAudioSession.sharedInstance().remove(delegate)
            rtcDelegate = nil
        }
    }

    fileprivate func notifyWebRTCReconfigure() {
        onWebRTCReconfigure?()
    }

    /// Receives RTCAudioSession callbacks on WebRTC's audio thread and forwards plain signals to MainActor.
    nonisolated private final class RTCDelegate: NSObject, RTCAudioSessionDelegate, @unchecked Sendable {
        nonisolated deinit {}
        @MainActor weak var owner: CompanionLiveVoiceAudioBackend?

        func audioSessionDidStartPlayOrRecord(_ session: RTCAudioSession) {
            Task { @MainActor [weak self] in
                self?.owner?.notifyWebRTCReconfigure()
            }
        }
    }
}
