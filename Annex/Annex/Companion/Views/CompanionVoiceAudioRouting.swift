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
    /// System call UI (#1040): manual audio and the voice-chat category, without activating the session.
    func configureSystemSession() throws
    /// The system activated the session: tell WebRTC, enable its audio, then apply the speaker override.
    func systemSessionDidActivate(speakerOverride: Bool) throws
    /// The system deactivated the session (hold or another call): disable WebRTC audio.
    func systemSessionDidDeactivate()
    /// The call ended while the system owns the session: release WebRTC audio, never deactivate the session itself.
    func releaseSystemSession(audioWasActive: Bool)
}

/// Low-level AVAudioSession + RTCAudioSession driver seam so `CompanionLiveVoiceAudioBackend`
/// ordering (manual audio before activation/enable, override after enable, HFP without A2DP)
/// is unit-testable without real hardware.
@MainActor protocol CompanionVoiceRTCAudioDriver {
    var currentOutputPort: CompanionVoiceAudioPortKind { get }
    func requestMicrophone() async -> Bool
    func setUseManualAudio(_ enabled: Bool)
    func lockForConfiguration()
    func unlockForConfiguration()
    func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions) throws
    func setSessionActive(_ active: Bool, notifyOthers: Bool) throws
    func audioSessionDidActivate()
    func audioSessionDidDeactivate()
    func setAudioEnabled(_ enabled: Bool)
    func overrideOutputAudioPort(_ override: AVAudioSession.PortOverride) throws
    func addRTCDelegate(_ delegate: RTCAudioSessionDelegate)
    func removeRTCDelegate(_ delegate: RTCAudioSessionDelegate)
}

@MainActor private struct CompanionLiveRTCAudioDriver: CompanionVoiceRTCAudioDriver {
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

    func setUseManualAudio(_ enabled: Bool) {
        RTCAudioSession.sharedInstance().useManualAudio = enabled
    }

    func lockForConfiguration() {
        RTCAudioSession.sharedInstance().lockForConfiguration()
    }

    func unlockForConfiguration() {
        RTCAudioSession.sharedInstance().unlockForConfiguration()
    }

    func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions) throws {
        try RTCAudioSession.sharedInstance().setCategory(category, mode: mode, options: options)
    }

    func setSessionActive(_ active: Bool, notifyOthers: Bool) throws {
        if notifyOthers {
            try AVAudioSession.sharedInstance().setActive(active, options: .notifyOthersOnDeactivation)
        } else {
            try AVAudioSession.sharedInstance().setActive(active)
        }
    }

    func audioSessionDidActivate() {
        RTCAudioSession.sharedInstance().audioSessionDidActivate(AVAudioSession.sharedInstance())
    }

    func audioSessionDidDeactivate() {
        RTCAudioSession.sharedInstance().audioSessionDidDeactivate(AVAudioSession.sharedInstance())
    }

    func setAudioEnabled(_ enabled: Bool) {
        RTCAudioSession.sharedInstance().isAudioEnabled = enabled
    }

    func overrideOutputAudioPort(_ override: AVAudioSession.PortOverride) throws {
        try RTCAudioSession.sharedInstance().overrideOutputAudioPort(override)
    }

    func addRTCDelegate(_ delegate: RTCAudioSessionDelegate) {
        RTCAudioSession.sharedInstance().add(delegate)
    }

    func removeRTCDelegate(_ delegate: RTCAudioSessionDelegate) {
        RTCAudioSession.sharedInstance().remove(delegate)
    }
}

/// Live iOS implementation backed by `AVAudioSession` and `RTCAudioSession`.
/// Sets `rtc.useManualAudio = true` before activation so `rtc.isAudioEnabled` takes effect even on
/// the first call after launch (before `CompanionWebRTCVoicePeer.factory` initializes), runs every
/// category/active/override call inside `RTCAudioSession.lockForConfiguration()`, uses
/// `.playAndRecord` + `.voiceChat` + `[.allowBluetoothHFP]` (omitting `.allowBluetoothA2DP` which
/// conflicts with bidirectional voice-chat HFP/car audio), and applies the speaker override AFTER
/// `rtc.isAudioEnabled = true` so WebRTC's audio unit does not wipe it.
@MainActor final class CompanionLiveVoiceAudioBackend: CompanionVoiceAudioSessionBackend {
    // ARC-only teardown; stopObserving()/deactivateSession() are called by CompanionSystemVoiceAudio.deactivate().
    nonisolated deinit {}

    var onInterruption: (@MainActor (CompanionVoiceInterruptionEvent) -> Void)?
    var onRouteChange: (@MainActor (CompanionVoiceRouteChangeReason) -> Void)?
    var onMediaServicesReset: (@MainActor () -> Void)?
    var onWebRTCReconfigure: (@MainActor () -> Void)?

    private let driver: any CompanionVoiceRTCAudioDriver
    private var observers: [NSObjectProtocol] = []
    private var rtcDelegate: RTCDelegate?

    init(driver: (any CompanionVoiceRTCAudioDriver)? = nil) {
        self.driver = driver ?? CompanionLiveRTCAudioDriver()
    }

    var currentOutputPort: CompanionVoiceAudioPortKind {
        driver.currentOutputPort
    }

    func requestMicrophone() async -> Bool {
        await driver.requestMicrophone()
    }

    func activateSession(speakerOverride: Bool) throws {
        // Per RTCAudioSession.h, `isAudioEnabled` is only effective when `useManualAudio == true`.
        // Audio activation runs before `CompanionWebRTCVoicePeer.factory` initializes on the first call.
        driver.setUseManualAudio(true)
        driver.lockForConfiguration()
        defer { driver.unlockForConfiguration() }
        // Bidirectional voice chat with Bluetooth HFP (AirPods and car hands-free) and CarPlay.
        // Do not mix output-only .allowBluetoothA2DP into .voiceChat, which can break car HFP and speaker overrides.
        try driver.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP])
        try driver.setSessionActive(true, notifyOthers: false)
        driver.audioSessionDidActivate()
        driver.setAudioEnabled(true)
        // Apply port override AFTER enabling WebRTC audio so VoiceProcessingIO startup does not reset it.
        do {
            try driver.overrideOutputAudioPort(speakerOverride ? .speaker : .none)
        } catch {
            // The caller records no activation when this throws, so undo it here (#1073): WebRTC's
            // activation stays balanced and the session this call activated is released.
            driver.setAudioEnabled(false)
            driver.audioSessionDidDeactivate()
            try? driver.setSessionActive(false, notifyOthers: true)
            throw error
        }
    }

    func deactivateSession() {
        stopObserving()
        driver.lockForConfiguration()
        defer { driver.unlockForConfiguration() }
        try? driver.overrideOutputAudioPort(.none)
        driver.setAudioEnabled(false)
        driver.audioSessionDidDeactivate()
        try? driver.setSessionActive(false, notifyOthers: true)
    }

    func applySpeakerOverride(_ on: Bool) throws {
        driver.lockForConfiguration()
        defer { driver.unlockForConfiguration() }
        try driver.overrideOutputAudioPort(on ? .speaker : .none)
    }

    // MARK: System call UI (#1040). CallKit activates and deactivates AVAudioSession; WebRTC is told via
    // audioSessionDidActivate/Deactivate. Same invariants as activateSession: useManualAudio before isAudioEnabled,
    // HFP without A2DP, and the speaker override only after WebRTC audio is enabled.

    func configureSystemSession() throws {
        driver.setUseManualAudio(true)
        driver.lockForConfiguration()
        defer { driver.unlockForConfiguration() }
        try driver.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP])
    }

    func systemSessionDidActivate(speakerOverride: Bool) throws {
        driver.setUseManualAudio(true)
        driver.lockForConfiguration()
        defer { driver.unlockForConfiguration() }
        driver.audioSessionDidActivate()
        driver.setAudioEnabled(true)
        do {
            try driver.overrideOutputAudioPort(speakerOverride ? .speaker : .none)
        } catch {
            // Undo WebRTC's side only (#1073); the system owns the session and deactivates it itself.
            driver.setAudioEnabled(false)
            driver.audioSessionDidDeactivate()
            throw error
        }
    }

    func systemSessionDidDeactivate() {
        stopObserving()
        driver.lockForConfiguration()
        defer { driver.unlockForConfiguration() }
        driver.setAudioEnabled(false)
        driver.audioSessionDidDeactivate()
    }

    func releaseSystemSession(audioWasActive: Bool) {
        stopObserving()
        driver.lockForConfiguration()
        defer { driver.unlockForConfiguration() }
        driver.setAudioEnabled(false)
        // Balanced with systemSessionDidActivate; a held call was already deactivated.
        if audioWasActive {
            try? driver.overrideOutputAudioPort(.none)
            driver.audioSessionDidDeactivate()
        }
    }

    func startObserving() {
        if rtcDelegate == nil {
            let delegate = RTCDelegate()
            delegate.owner = self
            driver.addRTCDelegate(delegate)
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
            driver.removeRTCDelegate(delegate)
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
