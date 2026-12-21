import Foundation
import Observation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

// Voice calls (#1024). The phone owns mic, speaker and one WebRTC peer connection straight to the voice
// service. The paired computer keeps the provider key and brokers each session: only SDP crosses the paired
// Annex connection. Voice never answers approvals; it can only raise the normal tap-only approval UI.

/// Why a call ended. Desktop reasons come from `voice.ended`; the rest are local.
nonisolated enum CompanionVoiceEndReason: Equatable, Sendable {
    case hangup, lifetimeCap, revoked, providerError, replaced
    /// Network change and resume both failed.
    case lostConnection
    /// Turned off on this phone, the computer was unpaired, or the app left the foreground before the call was live.
    case stoppedOnPhone
    /// Group calls (#5189): the primary's Dispatcher was stopped or turned off (`turned_off`).
    case dispatcherStopped
    /// Group calls (#5189, delta 3): nobody spoke for 5 minutes (`idle`).
    case quietPeriod
    case other(String)

    var message: String {
        switch self {
        case .hangup: "Call ended."
        case .lifetimeCap: "The call reached its time limit."
        case .revoked: "Voice was turned off on your computer."
        case .providerError: "The voice service had a problem. Try again in a moment."
        case .replaced: "This call moved to a newer session."
        case .lostConnection: "Lost the connection to the voice service."
        case .stoppedOnPhone: "Call ended on this device."
        case .dispatcherStopped: "The Dispatcher was stopped or turned off on your computer, so the call ended."
        case .quietPeriod: "The call ended after a quiet period."
        case .other: "Call ended."
        }
    }
}

/// A call that could not start or continue. Every reason has fixed local text; unknown codes get a generic one.
nonisolated enum CompanionVoiceFailure: Error, Equatable, Sendable {
    case voiceOff, keyMissing, disclosureRequired, busy
    case rateLimited(retryAfterSeconds: Int)
    case notPaired, sessionGone, renegotiateUnsupported
    /// `resume_refused`: a desktop resume guard failed (window, chain, once-only). One fresh session may still work.
    case resumeRefused
    /// The computer's Clubhouse has no voice broker route (404 without a voice error code).
    case updateDesktop
    /// `dispatcher_off`: the computer's Dispatcher is off or its chat isn't running.
    case dispatcherOff
    /// `not_allowed` / `peer_role_not_allowed`: paired, but this device may not use voice on that computer.
    case notAllowed
    /// `bad_request` / `too_large`: the computer refused the request's shape. Starting again sends the same shape.
    case requestRejected
    /// `failed` / `replayed`: the computer or its voice service couldn't start this one. A new call may work.
    case startFailed
    case microphoneDenied
    case audioUnavailable
    case network
    case unknown(code: String?)
    case hostRefusal(code: String?, message: String)

    var message: String {
        switch self {
        case .voiceOff: "Voice is off on your computer. Turn it on in Clubhouse on your computer."
        case .keyMissing: "Your computer has no voice service key set up yet."
        case .disclosureRequired: "Review how voice works before starting a call."
        case .busy: "Voice is already in use for this device. End the other call first."
        case .rateLimited(let seconds): "Too many calls just now. Try again in \(Self.duration(seconds))."
        case .notPaired: "This device isn't paired with that computer any more. Pair it again in Settings."
        case .sessionGone: "The call ended on your computer."
        case .renegotiateUnsupported: "Couldn't move the call to the new network."
        case .resumeRefused: "Couldn't continue the call."
        case .updateDesktop: "Update Clubhouse on your computer to use voice."
        case .dispatcherOff: "The Dispatcher is off on your computer. Turn it on in Clubhouse on your computer."
        case .notAllowed: "This device isn't allowed to use voice on that computer."
        case .requestRejected: "Your computer couldn't accept this call request. Update Clubhouse Go and Clubhouse on your computer."
        case .startFailed: "Voice couldn't start. Try again in a moment."
        case .microphoneDenied: "Clubhouse Go can't use the microphone. Allow it in Settings > Clubhouse Go."
        case .audioUnavailable: "The microphone is in use by another app or call."
        case .network: "Couldn't reach your computer. Check the connection and try again."
        // Missing or malformed refusal text uses the generic fallback.
        case .hostRefusal(_, let message): message
        case .unknown: "Voice couldn't start."
        }
    }

    /// A refusal after which nothing starts automatically: no resume, no fresh start. The call ends with this
    /// reason; any Retry is the person's tap and a brand-new attempt. Used by every automatic recovery path.
    var stopsAutomaticRecovery: Bool {
        // Exhaustive on purpose: a new reason must be classified here before it can reach a recovery path.
        switch self {
        case .notPaired, .voiceOff, .keyMissing, .updateDesktop, .disclosureRequired, .busy, .microphoneDenied,
             .dispatcherOff, .notAllowed, .requestRejected, .startFailed: true
        // A reason this app can't classify (an unknown code, an uncoded server error, a malformed answer that may
        // already have started a session) fails closed: only the person's Retry starts again.
        case .unknown, .hostRefusal: true
        case .rateLimited, .sessionGone, .renegotiateUnsupported, .resumeRefused, .audioUnavailable, .network: false
        }
    }

    /// Whether the finished screen offers Retry. Busy may be an orphan awaiting expiry on an older desktop.
    /// A refusal that would refuse the same way again (pairing,
    /// authorisation, shape, settings on the computer) doesn't; a rate limit does only once Retry-After has passed.
    /// Retry is always a tap and a brand-new attempt, never automatic.
    static func offersRetry(_ failure: CompanionVoiceFailure?, canStart: Bool) -> Bool {
        switch failure {
        case .busy?, .network?, .unknown?, .startFailed?, .sessionGone?, .resumeRefused?, .renegotiateUnsupported?, .audioUnavailable?: true
        case .hostRefusal(let code, _)?: code != "provider_unsupported_for_paired_calls"
        case .rateLimited?: canStart
        default: false
        }
    }

    static func duration(_ seconds: Int) -> String {
        seconds < 60 ? "\(max(1, seconds)) s" : "\(Int((Double(seconds) / 60).rounded(.up))) min"
    }
}

/// One call that really ended, handed to after-call work exactly once. Not sent anywhere by the phone: the
/// computer's broker owns the summary and transcript, and nothing here is stored.
nonisolated struct CompanionVoiceCallRecord: Equatable, Sendable {
    let hostID: String
    /// Every session this call used, oldest first: the first start, then each resume or fresh start.
    let sessionIDs: [String]
    /// `.ended` or `.failed`.
    let outcome: CompanionVoicePhase
    var lastSessionID: String? { sessionIDs.last }
}

nonisolated enum CompanionVoicePhase: Equatable, Sendable {
    case idle
    /// The one-time disclosure is showing; nothing has been sent and the mic is off.
    case disclosure
    case connecting
    case live
    case reconnecting
    case ended(CompanionVoiceEndReason)
    case failed(CompanionVoiceFailure)

    /// The mic may be capturing only in these phases, and the in-call UI is always presented in them.
    var holdsMicrophone: Bool { self == .connecting || self == .live || self == .reconnecting }
    var isFinished: Bool {
        switch self { case .ended, .failed: true; default: false }
    }
}

nonisolated enum CompanionVoiceSpeaker: String, Equatable, Sendable { case person, voice }

nonisolated struct CompanionVoiceLine: Identifiable, Equatable, Sendable {
    let id: Int
    let speaker: CompanionVoiceSpeaker
    var itemID: String?
    var text: String
    var isFinal: Bool
    /// Group calls (#5189): who said it, when that isn't the call's own Dispatcher (an added participant's words
    /// drawn in the 1:1 layout). Nil for the person and for the call's Dispatcher.
    var speakerName: String? = nil

    /// The name shown and read for this line: "You", another participant's name, or the call's Dispatcher.
    func speakerLabel(dispatcherName: String) -> String {
        speaker == .person ? "You" : (speakerName ?? dispatcherName)
    }
}

/// `voice.attention`: something on the computer needs a tap. Voice never answers it.
nonisolated struct CompanionVoiceAttention: Identifiable, Equatable, Sendable {
    var id: String { hostID + "/" + agentID }
    let hostID: String
    let agentID: String

    static let fallbackAgentName = "An agent"
}

extension CompanionVoiceAttention {
    /// How the phone presents a voice attention event without exposing raw internal identifiers (#1195).
    @MainActor struct Resolution: Equatable, Sendable {
        let target: CompanionTarget?
        let helperPermission: CompanionDispatcherHelperPermission?
        let agentName: String
    }

    @MainActor func resolve(on host: CompanionHost?) -> Resolution {
        guard let host, host.id == hostID else {
            return .init(target: nil, helperPermission: nil, agentName: Self.fallbackAgentName)
        }
        if let agent = host.allAgents.first(where: { $0.id.agentID == agentID }) {
            let name = agent.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            return .init(target: agent.id, helperPermission: nil, agentName: name.isEmpty ? Self.fallbackAgentName : name)
        }
        if let permission = host.dispatcherHelperPermissions.first(where: { $0.agentID == agentID }) {
            let label = permission.label.trimmingCharacters(in: .whitespacesAndNewlines)
            return .init(target: nil, helperPermission: permission, agentName: label.isEmpty ? "Dispatcher helper" : label)
        }
        if let request = host.helperRequests.first(where: { $0.helperID == agentID }) {
            let helperName = request.helperName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !helperName.isEmpty {
                return .init(target: nil, helperPermission: nil, agentName: helperName)
            }
        }
        return .init(target: nil, helperPermission: nil, agentName: Self.fallbackAgentName)
    }
}

nonisolated enum CompanionVoiceEvent: Equatable, Sendable {
    case transcript(speaker: CompanionVoiceSpeaker, text: String, itemID: String?, isFinal: Bool, sessionID: String?)
    case mode(standby: Bool, sessionID: String?)
    case ending(sessionID: String)
    case ended(CompanionVoiceEndReason, sessionID: String?)
    case attention(agentID: String, sessionID: String?)
    /// `voice.attention` kind `cleared`: nothing at all waits on the person any more.
    case attentionCleared(sessionID: String?)

    var sessionID: String? {
        switch self {
        case .transcript(_, _, _, _, let id), .mode(_, let id), .ended(_, let id), .attention(_, let id), .attentionCleared(let id): id
        case .ending(let id): id
        }
    }
}

nonisolated struct CompanionVoiceStartRequest: Equatable, Sendable {
    let offerSDP: String
    /// A fresh UUID for every attempt, including each resume.
    let clientSessionID: String
    let disclosureVersion: Int
    let resumeOf: String?
    /// The voice chosen for this call in settings. TODO(contract): never encoded on the wire until POST /session's
    /// voiceId is agreed (see CompanionVoiceWire.startBody); only the DEBUG mock reads it.
    var voiceID: String? = nil
}

nonisolated struct CompanionVoiceSession: Equatable, Sendable {
    let sessionID: String
    let answerSDP: String
    let expiresAt: Date?
}

nonisolated enum CompanionVoiceRoute: String, Equatable, Sendable {
    case receiver, speaker, headphones, bluetooth, car, other
    func label(for device: CompanionDeviceKind) -> String {
        switch self {
        case .receiver: device.displayName
        case .speaker: "Speaker"
        case .headphones: "Headphones"
        case .bluetooth: "Bluetooth"
        case .car: "Car"
        case .other: "Audio"
        }
    }
}

nonisolated enum CompanionVoiceAudioEvent: Equatable, Sendable {
    case interruptionBegan
    case interruptionEnded(shouldResume: Bool)
    /// `deviceRemoved` is iOS's oldDeviceUnavailable: AirPods taken out, a headset unplugged, the car disconnected.
    case routeChanged(CompanionVoiceRoute, deviceRemoved: Bool)
    /// Media services reset; the session must be configured again.
    case reset
}

nonisolated enum CompanionVoicePeerState: Equatable, Sendable { case connecting, connected, disconnected, failed, closed }

/// The computer's broker. Implementations map transport and wire errors to `CompanionVoiceFailure`.
protocol CompanionVoiceBroker: AnyObject {
    @MainActor func start(hostID: String, _ request: CompanionVoiceStartRequest) async throws -> CompanionVoiceSession
    /// End invalidates any start still suspended in pre-start cleanup.
    @MainActor func invalidatePendingStarts(hostID: String)
    @MainActor func reoffer(hostID: String, sessionID: String, offerSDP: String) async throws -> String
    @MainActor func hangUp(hostID: String, sessionID: String) async
    /// One `voice.heartbeat` (seq ≥ 1) for a session this phone holds. Best effort; the host never answers.
    @MainActor func heartbeat(hostID: String, sessionID: String, seq: Int, playbackDrained: Bool) async
}

extension CompanionVoiceBroker {
    @MainActor func invalidatePendingStarts(hostID: String) {}

    @MainActor func heartbeat(hostID: String, sessionID: String, seq: Int) async {
        await heartbeat(hostID: hostID, sessionID: sessionID, seq: seq, playbackDrained: false)
    }
}

/// One WebRTC peer connection (mic track out, remote audio in, data channel unused on the phone).
protocol CompanionVoicePeer: AnyObject {
    @MainActor var onStateChange: (@MainActor (CompanionVoicePeerState) -> Void)? { get set }
    @MainActor func makeOffer(iceRestart: Bool) async throws -> String
    @MainActor func accept(answerSDP: String) async throws
    @MainActor func setMicrophoneEnabled(_ enabled: Bool)
    /// The Dispatcher's current speaking level, 0…1, for the call screen's activity ring. Never recorded.
    @MainActor func remoteAudioLevel() async -> Double
    /// The same level, read by the hang-up drain monitor (#1062/#1116) while the call is live, on screen or not.
    /// Kept apart from `remoteAudioLevel` so the activity ring's own polling can stop off screen. Never recorded.
    @MainActor func remoteOutputLevel() async -> Double
    @MainActor func close()
    /// Group calls (#5189): whether this peer's remote voice is played. Only the floor-holder is heard.
    @MainActor func setRemoteAudioEnabled(_ enabled: Bool)
}

protocol CompanionVoiceAudio: AnyObject {
    @MainActor var onEvent: (@MainActor (CompanionVoiceAudioEvent) -> Void)? { get set }
    @MainActor var route: CompanionVoiceRoute { get }
    /// Asks only when undetermined; a denial returns false without a prompt.
    @MainActor func requestMicrophone() async -> Bool
    @MainActor func activate() throws
    @MainActor func deactivate()
    @MainActor func setSpeaker(_ on: Bool)
    /// System call UI path (#1040): the system owns session activation. Configure the category only; WebRTC audio
    /// stays off until `systemAudioActivated`.
    @MainActor func prepareForSystemCall() throws
    /// The system activated the session: enable WebRTC audio and re-apply the speaker choice.
    @MainActor func systemAudioActivated() throws
    /// The system deactivated the session (hold, or another call took it): disable WebRTC audio and keep the
    /// speaker choice for the next activation. `deactivate()` still ends the call's audio.
    @MainActor func systemAudioDeactivated()
}

/// One media release waiting its turn; running it again does nothing.
@MainActor final class CompanionVoicePendingRelease {
    private var work: (@MainActor () -> Void)?
    init(_ work: @escaping @MainActor () -> Void) { self.work = work }
    nonisolated deinit {}
    func run() {
        let run = work
        work = nil
        run?()
    }
}

/// What the system call UI (CallKit on iOS) asks of the call, or reports about its audio session (#1040).
nonisolated enum CompanionVoiceSystemCallAction: Equatable, Sendable {
    /// Inside the system's start action: configure the audio session. The system activates it afterwards.
    case prepareAudio
    case audioActivated
    case audioDeactivated
    case setMuted(Bool)
    case setHeld(Bool)
    /// The system's End (lock screen, call UI, car, or End & Accept for another call).
    case end
}

/// Who the system call UI names (lock screen, in-call UI, Dynamic Island): the agent being called, by the same
/// display name the chat header shows, and on a group call the others present. Never a computer, person, device or id.
nonisolated enum CompanionVoiceCallIdentity {
    /// Shown when the agent's name is blank.
    static let fallbackName = "Dispatcher"

    /// "Navi" on a 1:1 call; "Navi + Atlas" with one other; "Navi + 2 others" with more.
    static func callerName(primary: String, others: [String]) -> String {
        let primary = clean(primary) ?? fallbackName
        let others = others.compactMap(clean)
        switch others.count {
        case 0: return primary
        case 1: return "\(primary) + \(others[0])"
        default: return "\(primary) + \(others.count) others"
        }
    }

    /// One line, trimmed; nil when blank.
    private static func clean(_ name: String) -> String? {
        let line = name.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return line.isEmpty ? nil : line
    }
}

/// The system call UI for outgoing calls (#1040). Optional: without one, or when it refuses a start, the call runs
/// on the in-app-only path exactly as before. It names the agent being called (`CompanionVoiceCallIdentity`); never
/// the computer.
protocol CompanionVoiceSystemCall: AnyObject {
    /// Each action returns whether the call handled it; the adapter fulfils or fails the system's action with it.
    @MainActor var onAction: (@MainActor (CompanionVoiceSystemCallAction) -> Bool)? { get set }
    /// The name the system call UI shows. Set before `startCall`, and again whenever it changes during the call.
    @MainActor func updateCallerName(_ name: String)
    /// Starts one outgoing system call; `prepareAudio` arrives before it returns true. False when unavailable or
    /// refused: the caller falls back to the in-app path.
    @MainActor func startCall() async -> Bool
    @MainActor func reportConnected()
    /// The microphone the person (or route-loss safety) turned off, so the system's Mute shows the same.
    @MainActor func reportMuted(_ muted: Bool)
    /// The in-app Resume after the system held the call. The system answers with `setHeld(false)` when it agrees.
    @MainActor func requestResume()
    /// The call ended in the app (any reason). A local hang-up asks the system to end; other ends are reported.
    @MainActor func callEnded(_ outcome: CompanionVoicePhase)
    /// The call refused the system's start action (`prepareAudio`); the start receipt records why (#1073).
    @MainActor func startRefused(_ reason: CompanionSystemCallFallback, error: Error?)
}

extension CompanionVoiceSystemCall {
    @MainActor func updateCallerName(_ name: String) {}
    @MainActor func startRefused(_ reason: CompanionSystemCallFallback, error: Error?) {}
}

protocol CompanionVoicePathMonitoring: AnyObject {
    /// Called on the main actor when the usable network path changes (not for the initial path).
    @MainActor var onChange: (@MainActor () -> Void)? { get set }
    @MainActor func start()
    @MainActor func stop()
}

/// The one-time disclosure acceptance, by version. Raising the version shows it again.
protocol CompanionVoiceDisclosureStore: AnyObject {
    @MainActor var acceptedVersion: Int { get set }
}

nonisolated final class CompanionVoiceDefaultsDisclosure: CompanionVoiceDisclosureStore, @unchecked Sendable {
    static let key = "companion.voice.disclosureVersion"
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    var acceptedVersion: Int {
        get { defaults.integer(forKey: Self.key) }
        set { defaults.set(newValue, forKey: Self.key) }
    }
}

/// Drives one call at a time. All state changes happen on the main actor; every await is fenced by `attempt`
/// so a late reply from a superseded attempt can never revive or reconfigure a newer call.
@MainActor @Observable final class CompanionVoiceController {
    // Runtime retains this graph in its deferred MainActor cleanup and calls shutdown before releasing it.
    // Empty deinit avoids the isolated-deinit runtime bug; it does not perform media cleanup.
    nonisolated deinit {}

    /// 2 matches the desktop's remote-call notice. An acceptance stored for 1 does not count: the person sees and
    /// taps the v2 notice once (`acceptedVersion >= disclosureVersion`).
    static let disclosureVersion = 2
    /// Labels use the Dispatcher's own name; the voice speaks as that Dispatcher and hands work to it.
    /// The desktop's v2 remote-call notice, verbatim. `name` is the Dispatcher, `computer` the computer it runs on.
    static func disclosureTitle(name: String) -> String { "Before you call \(name)" }
    static func disclosureLines(name: String, computer: String) -> [String] {
        ["Your voice goes to OpenAI, which hears it and speaks \(name)'s replies. What you say also shows in \(name)'s chat on \(computer).",
         "The call uses \(computer)'s own OPENAI_API_KEY, so OpenAI bills that key's account. The key stays on \(computer).",
         "A call costs about $0.05 a minute while it is active, dropping to $0.02 a minute after a minute of quiet. A call ends after 5 quiet minutes.",
         "Voice never answers approvals or permission requests. Those wait for you in Clubhouse."]
    }
    static let maximumLines = 200
    /// The desktop resumes a session at most this long after it ended; later, a fresh session starts instead.
    static let resumeWindow: TimeInterval = 60
    /// The desktop allows about five resumes per chain; past this, start a fresh chain.
    static let maximumChainResumes = 5
    static let connectTimeout: Duration = .seconds(20)
    /// The host ends a call once both its last counted heartbeat and its last media event are over 60 s old, and
    /// asks for a heartbeat at least every 15 s. 10 s leaves room for one late beat.
    static let heartbeatInterval: Duration = .seconds(10)
    /// The host's largest `seq` (it accepts 1…2,147,483,647).
    static let heartbeatSeqLimit = 2_147_483_647

    private(set) var phase: CompanionVoicePhase = .idle {
        // Group calls (#5189): after a reconnect the group pulls the primary's full snapshot.
        didSet {
            if oldValue == .reconnecting, phase == .live { onGroupReconnected?() }
            // #1062: the goodbye monitor samples remote output only while live.
            if phase == .live { drainDetector?.startMonitoring() } else if oldValue == .live { drainDetector?.stopMonitoring() }
        }
    }
    private(set) var hostID: String?
    private(set) var hostName: String = ""
    private(set) var targetName: String = "Dispatcher"
    /// Group calls (#5189): the other participants present, as the group layout names them. Empty on a 1:1 call.
    private(set) var groupOtherNames: [String] = []
    /// What the system call UI names: the agent called, plus the others present on a group call.
    var systemCallerName: String { CompanionVoiceCallIdentity.callerName(primary: targetName, others: groupOtherNames) }
    private(set) var sessionID: String?
    /// Never-reused per-call identifier rotated on every `reset(...)` so a retained return affordance
    /// from an earlier call on the same controller can never reopen a later call.
    private(set) var callInstanceID = UUID()
    private(set) var expiresAt: Date?
    private(set) var isStandby = false
    /// #1062: the host said its goodbye has begun (`voice.ending` for this session); the call ends at `voice.ended`.
    private(set) var isHangingUp = false
    private(set) var isMuted = false
    /// Another call or Siri took the audio session, or the system call UI held the call; the mic is off until it
    /// ends or the person resumes.
    private(set) var isInterrupted = false
    /// The system call UI (CallKit) holds this call. The call stays up; only the system's resume releases it.
    private(set) var isOnHold = false
    /// This call runs through the system call UI. False on the in-app-only fallback.
    private(set) var usesSystemCall = false
    private(set) var route: CompanionVoiceRoute = .receiver
    /// In memory only; cleared on every end. Consecutive turns join and pure backchannel is left out.
    private var transcript = CompanionVoiceTranscript(maximumUtterances: CompanionVoiceController.maximumLines)
    /// Group calls (#5189): once `add` returned ok, the group snapshot's transcript is the call's ONLY transcript
    /// (it carries the earlier 1:1 turns), whatever layout draws it. Late 1:1 transcript events are ignored.
    private(set) var groupLines: [CompanionVoiceLine]?
    var lines: [CompanionVoiceLine] { groupLines ?? transcript.lines }
    private(set) var attention: [CompanionVoiceAttention] = []
    private(set) var rateLimitedUntil: Date?

    var isPresented: Bool { phase != .idle }
    var canStart: Bool { rateLimitedUntil.map { clock.now() >= $0 } ?? true }

    /// Raised for every `voice.attention`, so the app can open the tap-only approval UI or post a notification.
    var onAttention: (@MainActor (CompanionVoiceAttention) -> Void)?
    /// The call stopped holding the mic and audio session (ended, failed or dismissed).
    var onReleased: (@MainActor () -> Void)?
    /// How the slow part of releasing media (the peer's close, and the in-app audio session's deactivation) is put
    /// off, so End dismisses the call screen first (#1079). It runs once, in that order. Nil releases inline.
    var deferRelease: (@MainActor (@escaping @MainActor () -> Void) -> Void)?
    private var pendingRelease: CompanionVoicePendingRelease?
    /// Just after the call screen has gone. Still on the main actor, where the media graph lives.
    static let releaseAfterDismissal: @MainActor (@escaping @MainActor () -> Void) -> Void = { work in
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(100))
            work()
        }
    }
    /// After-call finalization. Called exactly once per call that really ended: hang-up, a desktop end, a failure,
    /// an interruption or route loss that ends it, unpair, the setting turned off, or orderly app termination.
    /// Minimize, navigation, mute, approvals, backgrounding a call and network switches never call it.
    /// A crash or force-quit runs no code here; the computer notices the call is gone on its side.
    var onFinalized: (@MainActor (CompanionVoiceCallRecord) -> Void)?

    /// The after-call card. Reads the computer's summary for a finalized call; unavailable in shipped builds.
    let afterCall: CompanionVoiceAfterCall
    /// Voice choices. Read once when a call starts, so a change never affects a call in progress.
    let settings: CompanionVoiceSettingsModel
    /// The voice this call uses, fixed at its start (resumes keep it).
    private(set) var callVoiceID: String?
    private let broker: any CompanionVoiceBroker
    private let makePeer: @MainActor () -> any CompanionVoicePeer
    private let audio: any CompanionVoiceAudio
    private let pathMonitor: any CompanionVoicePathMonitoring
    private let disclosure: any CompanionVoiceDisclosureStore
    private let clock: AnnexClock
    private let makeID: @MainActor () -> String
    private let systemCall: (any CompanionVoiceSystemCall)?
    private var systemAudioPrepared = false
    /// The system call UI has the session active for this call (between didActivate and didDeactivate).
    private var systemAudioActive = false
    private var peer: (any CompanionVoicePeer)?
    private var attempt = 0
    private var mutedByPerson = false
    private var mutedForRouteLoss = false
    private var connectDeadline: Task<Void, Never>?
    private var connectDeadlineGeneration: UInt64 = 0
    /// The heartbeat loop and shared sequence counter for the current session; replaced when a resume or fresh start changes the session.
    private var heartbeat: Task<Void, Never>?
    private var heartbeatGeneration: UInt64 = 0
    private var heartbeatSeq = 0
    /// Watches for goodbye audio playback to finish after `voice.ending`, sending one immediate extra heartbeat with `playbackDrained: true`.
    private var drainDetector: CompanionVoicePlaybackDrainDetector?
    /// Whether playback is currently suspended on this phone (non-live or interrupted/on hold).
    private var isPlaybackPaused: Bool { phase != .live || isInterrupted }
    #if DEBUG
    /// Negative-control seam forwarded to the drain detector. Never set in production.
    var bypassPlaybackDrainAudioHeardGateForTesting: Bool {
        get { drainDetector?.bypassAudioHeardGateForTesting ?? false }
        set { drainDetector?.bypassAudioHeardGateForTesting = newValue }
    }
    /// Active clock-sleeping tasks owned by this controller (heartbeat, connect deadline, live drain monitor,
    /// armed drain poll). Because each active task holds at most one `AnnexManualClock` sleeper,
    /// `clock.sleeperCount == expectedClockSleeperCountForTesting` holds iff every active loop has finished
    /// handling its current tick and parked in `clock.sleep` (or exited cleanly).
    var expectedClockSleeperCountForTesting: Int {
        let heartbeatCount = heartbeat != nil ? 1 : 0
        let deadlineCount = connectDeadline != nil ? 1 : 0
        let monitorCount = (drainDetector?.isMonitoringForTesting ?? false) ? 1 : 0
        let pollCount = (drainDetector?.isPollingForTesting ?? false) ? 1 : 0
        return heartbeatCount + deadlineCount + monitorCount + pollCount
    }
    var hasActiveHeartbeatForTesting: Bool { heartbeat != nil }
    #endif
    /// Resumes in the current chain, and every session id that chain has replaced (their `replaced` ends are silent).
    private var chainResumes = 0
    private var replacedSessions: Set<String> = []
    /// The broker refused an ICE-restart re-offer once; resume is the primary network-switch path, so skip it after that.
    private var reofferUnsupported = false
    /// Session ids this call has used, and whether its one finalization has run. A new call resets both.
    private var callSessionIDs: [String] = []
    /// The app is in the background: no new capture may start (see `sceneBackgrounded`).
    private(set) var inBackground = false
    private var finalized = true
    /// Group calls (#5189): the route the group's snapshot gives this call's own peer (the primary leg). Nil on an
    /// ordinary 1:1 call, which keeps today's behaviour exactly.
    private(set) var groupRoute: CompanionGroupLegRoute?
    /// The group layer follows the person's mute (it gates every other leg's mic) and the call's release (it tears
    /// its legs down with the call). Set only by `CompanionGroupCallController`.
    @ObservationIgnored var onGroupMicrophoneChanged: (@MainActor () -> Void)?
    @ObservationIgnored var onGroupReleased: (@MainActor () -> Void)?
    @ObservationIgnored var onGroupReconnected: (@MainActor () -> Void)?

    init(broker: any CompanionVoiceBroker, makePeer: @escaping @MainActor () -> any CompanionVoicePeer,
         audio: any CompanionVoiceAudio, pathMonitor: any CompanionVoicePathMonitoring,
         disclosure: any CompanionVoiceDisclosureStore, clock: AnnexClock = .live,
         makeID: @escaping @MainActor () -> String = { UUID().uuidString.lowercased() },
         summarySource: (any CompanionVoiceSummarySource)? = nil,
         settings: CompanionVoiceSettingsModel? = nil,
         systemCall: (any CompanionVoiceSystemCall)? = nil) {
        // Defaults are built here, not as default arguments: those are evaluated nonisolated in the app target.
        self.afterCall = CompanionVoiceAfterCall(source: summarySource ?? CompanionUnavailableVoiceSummarySource(), clock: clock)
        self.settings = settings ?? CompanionVoiceSettingsModel(source: CompanionUnavailableVoiceCatalogSource())
        self.broker = broker; self.makePeer = makePeer; self.audio = audio; self.pathMonitor = pathMonitor
        self.disclosure = disclosure; self.clock = clock; self.makeID = makeID
        self.systemCall = systemCall
        self.drainDetector = CompanionVoicePlaybackDrainDetector(
            clock: clock,
            readLevel: { [weak self] in
                guard let self, self.phase == .live, let peer = self.peer else { return 0 }
                return min(1, max(0, await peer.remoteOutputLevel()))
            },
            isPaused: { [weak self] in
                guard let self else { return true }
                return self.isPlaybackPaused
            },
            onDrain: { [weak self] drainedSessionID in
                guard let self, let hostID = self.hostID, !self.isPlaybackPaused else { return }
                await self.sendHeartbeat(hostID: hostID, sessionID: drainedSessionID, playbackDrained: true)
            }
        )
        audio.onEvent = { [weak self] event in self?.handle(audio: event) }
        systemCall?.onAction = { [weak self] action in self?.handle(system: action) ?? false }
        pathMonitor.onChange = { [weak self] in self?.networkChanged() }
    }

    // MARK: Person's actions

    /// The mic button. Shows the disclosure first if this version hasn't been accepted.
    func start(hostID: String, hostName: String, targetName: String) async {
        guard !phase.holdsMicrophone, phase != .disclosure else { return }
        if let until = rateLimitedUntil, clock.now() < until {
            reset(hostID: hostID, hostName: hostName, targetName: targetName)
            phase = .failed(.rateLimited(retryAfterSeconds: Int(until.timeIntervalSince(clock.now()).rounded(.up))))
            return
        }
        rateLimitedUntil = nil
        reset(hostID: hostID, hostName: hostName, targetName: targetName)
        guard disclosure.acceptedVersion >= Self.disclosureVersion else {
            phase = .disclosure
            return
        }
        await connect()
    }

    func acceptDisclosure() async {
        guard phase == .disclosure else { return }
        disclosure.acceptedVersion = Self.disclosureVersion
        await connect()
    }

    /// Cancel on the disclosure, Close after an end, or End during a call. The ONE hang-up path: the in-app End,
    /// the minimized capsule's End and the system call UI's End (lock screen, car, End & Accept) all come here.
    /// The person's own End tears the call down once and returns straight to idle, so the call screen goes away
    /// at once (#1070): no "Call ended" screen that needs a second tap. Ends the person didn't ask for (the
    /// computer, a failure, a lost connection) still show their outcome.
    func end() {
        switch phase {
        case .idle: return
        case .disclosure, .ended, .failed:
            dismiss()
        case .connecting, .live, .reconnecting:
            if let hostID, let sessionID { let broker = broker; Task { await broker.hangUp(hostID: hostID, sessionID: sessionID) } }
            finish(.ended(.hangup))
            dismiss()
        }
    }

    /// Returns to idle. The in-call UI goes away.
    func dismiss() {
        if phase.holdsMicrophone { end() }
        // Cancelling a re-shown disclosure ends a call that had already reached the computer.
        if phase == .disclosure, !callSessionIDs.isEmpty { finalize(.ended(.stoppedOnPhone)) }
        phase = .idle
        drainDetector?.reset()
        transcript.clear(); attention = []
        // Closing the after-call screen forgets what was read for it.
        afterCall.clear()
    }

    func toggleMute() {
        guard phase.holdsMicrophone else { return }
        if isInterrupted { resumeAfterInterruption(); return }
        mutedByPerson = !isMuted
        mutedForRouteLoss = false
        applyMicrophone()
    }

    func setSpeaker(_ on: Bool) {
        guard phase.holdsMicrophone else { return }
        audio.setSpeaker(on)
        route = audio.route
    }

    /// The person tapped Resume after an interruption that didn't resume by itself.
    func resumeAfterInterruption() {
        guard isInterrupted, phase.holdsMicrophone else { return }
        if isOnHold, usesSystemCall, let systemCall {
            // The system held the call: only its resume may take the audio back (it may still be on another call).
            systemCall.requestResume()
            return
        }
        if usesSystemCall {
            // CallKit owns session activation: never setActive here. If the session stayed active (Siri, an alarm,
            // a declined call), just bring the mic back; otherwise the system's didActivate does it.
            guard systemAudioActive else { return }
            isInterrupted = false
            applyMicrophone()
            return
        }
        do { try audio.activate() } catch { return }
        isInterrupted = false
        applyMicrophone()
    }

    func clearAttention(_ item: CompanionVoiceAttention) { attention.removeAll { $0 == item } }

    /// Group calls (#5189): route this call's own peer as the group's snapshot says. Nil returns to the 1:1 route.
    func setGroupTranscript(_ lines: [CompanionVoiceLine]?) {
        guard lines != groupLines else { return }
        groupLines = lines
    }

    /// The agent was renamed during the call: the call screen and the system call UI follow the chat header.
    /// A rename while the disclosure is up is kept too: the system call starts after it, with the name stored here.
    func updateTargetName(_ name: String) {
        guard phase.holdsMicrophone || phase == .disclosure,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name != targetName else { return }
        targetName = name
        reportCallerName()
    }

    /// Group calls (#5189): the others present changed (added, left, ended); the system call UI names them.
    func setGroupOtherNames(_ names: [String]) {
        guard names != groupOtherNames else { return }
        groupOtherNames = names
        reportCallerName()
    }

    private func reportCallerName() {
        guard usesSystemCall, phase.holdsMicrophone else { return }
        systemCall?.updateCallerName(systemCallerName)
    }

    func setGroupRoute(_ route: CompanionGroupLegRoute?) {
        guard route != groupRoute else { return }
        groupRoute = route
        peer?.setRemoteAudioEnabled(route?.play ?? true)
        applyMicrophone()
    }

    /// 0…1 while the Dispatcher speaks; 0 when there's no live call.
    func remoteAudioLevel() async -> Double {
        guard phase == .live, let peer else { return 0 }
        return min(1, max(0, await peer.remoteAudioLevel()))
    }

    // MARK: Lifecycle teardown (security: never leave a session running without its owner)

    /// The voice setting was turned off.
    func settingDisabled() { stopOnPhone() }
    /// A computer was forgotten or its session pairing ended.
    func hostRemoved(_ id: String) { if hostID == id { stopOnPhone() } }
    /// The computer was paired again (a new pairing incarnation) during this call. Ends it with the same local
    /// semantics as removal (transcript cleared, media released, finalized once) but sends no DELETE: the old
    /// session must never go out over the new pairing, and the old credential is already replaced, so the
    /// computer's session lease ends it. Never resumes or starts a fresh call; the person starts a new one.
    /// A route-only relocation of the same pairing never calls this.
    func pairingReplaced(_ id: String) {
        guard hostID == id else { return }
        switch phase {
        case .connecting, .live, .reconnecting: finish(.ended(.stoppedOnPhone))
        case .disclosure: dismiss()
        default: break
        }
    }
    /// The app went to the background.
    /// - Disclosure showing (not accepted): it is dismissed. Nothing has been requested, captured or sent; a
    ///   disclosure the computer re-asked for mid-call has already released the mic and peer (`fail`).
    /// - Connecting, still waiting for the iOS mic permission answer: capture hasn't started, and it won't start out
    ///   of sight. `connect` ends the call cleanly when the answer arrives in the background.
    /// - Connecting with capture already started in the foreground, live or reconnecting: the call continues under
    ///   background audio with the system mic indicator. The person already accepted the disclosure and started it.
    func sceneBackgrounded() {
        inBackground = true
        if phase == .disclosure { dismiss() }
    }
    func sceneForegrounded() { inBackground = false }
    /// The app is terminating: best-effort hang-up, then release everything.
    func terminate() {
        stopOnPhone()
        flushPendingRelease()
    }

    /// Explicit owner teardown; fences permission, broker and peer callbacks before releasing the graph.
    func shutdown() {
        stopOnPhone()
        attempt += 1
        releaseMedia()
        flushPendingRelease()
        audio.onEvent = nil
        pathMonitor.onChange = nil
    }

    /// While a call holds the mic, the paired connection stays up in the background for its events.
    var keepsConnectionInBackground: Bool { phase.holdsMicrophone }

    // MARK: Desktop events

    func handle(_ event: CompanionVoiceEvent, hostID eventHost: String) {
        guard eventHost == hostID, phase.holdsMicrophone else { return }
        // TODO(contract): current behavior ignores id-less replaced even while live (not only reconnecting).
        // The broker owner must settle event identity requirements; explicit current-session ends still apply.
        if case .ended(.replaced, let id) = event, id == nil || replacedSessions.contains(id!) || phase == .reconnecting { return }
        if let id = event.sessionID, let sessionID, id != sessionID { return }
        switch event {
        case let .transcript(speaker, text, itemID, isFinal, eventSessionID):
            appendTranscript(speaker: speaker, text: text, itemID: itemID, isFinal: isFinal)
            if speaker == .voice {
                drainDetector?.noteTranscriptDelta(sessionID: eventSessionID ?? sessionID)
            }
        case let .mode(standby, _):
            isStandby = standby
        case let .ending(id):
            guard let currentSessionID = sessionID, id == currentSessionID else { return }
            isHangingUp = true
            drainDetector?.arm(sessionID: currentSessionID)
        case let .ended(reason, _):
            finish(.ended(reason))
        case let .attention(agentID, _):
            let item = CompanionVoiceAttention(hostID: eventHost, agentID: agentID)
            if !attention.contains(item) { attention.append(item) }
            onAttention?(item)
        case .attentionCleared:
            // Every card goes, not just the named agent's: the host may name only the last one answered.
            attention = []
        }
    }

    // MARK: Connection

    private func reset(hostID: String, hostName: String, targetName: String) {
        callInstanceID = UUID()
        self.hostID = hostID; self.hostName = hostName; self.targetName = targetName
        groupOtherNames = []
        sessionID = nil; expiresAt = nil; isStandby = false; isMuted = false; isInterrupted = false; isHangingUp = false
        mutedByPerson = false; mutedForRouteLoss = false
        drainDetector?.reset()
        transcript.clear(); attention = []
        chainResumes = 0; replacedSessions = []; outage = nil; reofferUnsupported = false
        callSessionIDs = []; finalized = false
        callVoiceID = settings.nextCallVoiceID
        afterCall.clear()
    }

    private func connect() async {
        guard let hostID else { return }
        attempt += 1
        let current = attempt
        phase = .connecting
        // The last call's release, if still waiting, must not land on this one's audio.
        flushPendingRelease()
        guard await audio.requestMicrophone() else {
            guard current == attempt else { return }
            finish(.failed(.microphoneDenied)); return
        }
        guard current == attempt, phase == .connecting else { return }
        // Consent gate: capture and SDP transport start only after the disclosure was accepted (start/acceptDisclosure)
        // and only in the foreground. A permission answer that arrives in the background ends the call instead.
        guard disclosure.acceptedVersion >= Self.disclosureVersion, !inBackground else { finish(.ended(.stoppedOnPhone)); return }
        if let systemCall {
            // The system's start action configures the session (`prepareAudio`); activation arrives later.
            usesSystemCall = true
            systemCall.updateCallerName(systemCallerName)
            let started = await systemCall.startCall()
            guard current == attempt, phase == .connecting else { return }
            usesSystemCall = started
            if !started, systemAudioPrepared {
                // The system configured the session for a call it then refused: hand it back before the fallback.
                systemAudioPrepared = false
                audio.deactivate()
            }
        }
        if !usesSystemCall {
            // In-app-only path: no system call UI, or it refused or failed the start.
            do { try audio.activate() } catch { finish(.failed(.audioUnavailable)); return }
        }
        route = audio.route
        let peer = newPeer()
        do {
            let offer = try await peer.makeOffer(iceRestart: false)
            guard current == attempt else { return }
            let session = try await broker.start(hostID: hostID, .init(offerSDP: offer, clientSessionID: makeID(),
                                                                       disclosureVersion: Self.disclosureVersion, resumeOf: nil, voiceID: callVoiceID))
            guard current == attempt else {
                // Superseded while the broker answered: don't leave an orphan session on the computer.
                let broker = broker; Task { await broker.hangUp(hostID: hostID, sessionID: session.sessionID) }
                return
            }
            sessionID = session.sessionID; expiresAt = session.expiresAt
            callSessionIDs.append(session.sessionID)
            startHeartbeat(hostID: hostID, sessionID: session.sessionID)
            try await peer.accept(answerSDP: session.answerSDP)
            guard current == attempt else { return }
            pathMonitor.start()
            armConnectDeadline(current)
        } catch {
            guard current == attempt else { return }
            fail(error, hostID: hostID)
        }
    }

    private func fail(_ error: Error, hostID: String) {
        let failure = (error as? CompanionVoiceFailure) ?? .network
        if case .rateLimited(let seconds) = failure {
            rateLimitedUntil = clock.now().addingTimeInterval(TimeInterval(seconds))
        }
        if let sessionID { let broker = broker; Task { await broker.hangUp(hostID: hostID, sessionID: sessionID) } }
        if failure == .disclosureRequired {
            // The computer wants a newer disclosure than this phone accepted: show it again, then start fresh.
            releaseMedia()
            endSystemCall(.failed(failure))
            transcript.clear(); attention = []
            disclosure.acceptedVersion = 0
            sessionID = nil
            phase = .disclosure
            return
        }
        finish(.failed(failure))
    }

    private func newPeer() -> any CompanionVoicePeer {
        peer?.close()
        let peer = makePeer()
        let owner = attempt
        peer.onStateChange = { [weak self] state in self?.peerChanged(state, attempt: owner) }
        self.peer = peer
        peer.setRemoteAudioEnabled(groupRoute?.play ?? true)
        applyMicrophone()
        return peer
    }

    private func peerChanged(_ state: CompanionVoicePeerState, attempt owner: Int) {
        guard owner == attempt else { return }
        switch state {
        case .connected:
            connectDeadlineGeneration &+= 1
            connectDeadline?.cancel(); connectDeadline = nil
            if phase == .connecting || phase == .reconnecting { phase = .live; outage = nil }
            if usesSystemCall { systemCall?.reportConnected() }
        case .disconnected, .failed:
            if phase == .live { Task { await reconnect() } }
        case .connecting, .closed: break
        }
    }

    /// `voice.heartbeat` for one session: the first right after the start answers, then every `heartbeatInterval`
    /// while this phone still holds that session. `seq` starts at 1 for each session (a resume is a new session)
    /// and is shared with the single `playbackDrained: true` beat after `voice.ending`.
    /// Never retried: a beat that fails is dropped and the next one follows. Stops when the session changes or
    /// ends, media is released, or `seq` would leave the host's range.
    private func startHeartbeat(hostID: String, sessionID: String) {
        heartbeatGeneration &+= 1
        let current = heartbeatGeneration
        heartbeat?.cancel()
        heartbeatSeq = 0
        isHangingUp = false
        drainDetector?.reset()
        let clock = clock
        heartbeat = Task { [weak self] in
            defer {
                if let self, self.heartbeatGeneration == current { self.heartbeat = nil }
            }
            while !Task.isCancelled {
                let sent: Bool
                if let self {
                    sent = await self.sendHeartbeat(hostID: hostID, sessionID: sessionID)
                } else {
                    sent = false
                }
                guard sent, !Task.isCancelled else { return }
                do { try await clock.sleep(Self.heartbeatInterval) } catch { return }
            }
        }
    }

    @discardableResult
    private func sendHeartbeat(hostID: String, sessionID: String, playbackDrained: Bool = false) async -> Bool {
        guard self.hostID == hostID, self.sessionID == sessionID, phase.holdsMicrophone else { return false }
        guard heartbeatSeq < Self.heartbeatSeqLimit else { return false }
        heartbeatSeq += 1
        let seq = heartbeatSeq
        await broker.heartbeat(hostID: hostID, sessionID: sessionID, seq: seq, playbackDrained: playbackDrained)
        return true
    }

    private func stopHeartbeat() {
        heartbeatGeneration &+= 1
        heartbeat?.cancel(); heartbeat = nil
        heartbeatSeq = 0
    }

    private func armConnectDeadline(_ owner: Int) {
        connectDeadlineGeneration &+= 1
        let current = connectDeadlineGeneration
        connectDeadline?.cancel()
        let clock = clock
        connectDeadline = Task { [weak self] in
            defer {
                if let self, self.connectDeadlineGeneration == current { self.connectDeadline = nil }
            }
            do { try await clock.sleep(Self.connectTimeout) } catch { return }
            guard let self, owner == self.attempt else { return }
            switch self.phase {
            case .connecting where self.sessionID != nil:
                // The first connection never came up: treat it as an outage from the start.
                self.outage = .init(lostAt: self.clock.now())
                self.phase = .reconnecting
                await self.nextStep(after: nil)
            case .connecting: self.finish(.failed(.network))
            case .reconnecting: await self.nextStep(after: nil)
            default: break
            }
        }
    }

    private func networkChanged() {
        guard phase == .live else { return }
        Task { await reconnect() }
    }

    /// One outage: an optional ICE-restart re-offer, then a resume, then at most ONE fresh session.
    /// Never loops: when those are spent the call ends with a readable failure and a Retry button.
    private struct Outage {
        let lostAt: Date
        var resumeTried = false
        var freshUsed = false
        var rateLimitWaited = false
    }
    private var outage: Outage?

    /// Network change or a dropped peer while live. A second change during an outage doesn't restart it;
    /// the connect deadline moves the outage on if a step stalls.
    func reconnect() async {
        guard phase == .live, let hostID, let sessionID, let peer else { return }
        outage = .init(lostAt: clock.now())
        phase = .reconnecting
        connectDeadlineGeneration &+= 1
        connectDeadline?.cancel(); connectDeadline = nil
        // TODO(contract): currently PUT is once per outage, skipped for the rest of the call only after
        // renegotiate_unsupported; the adopted wording says once per call. Broker owner must reconcile.
        guard !reofferUnsupported else { await nextStep(after: nil); return }
        attempt += 1
        let current = attempt
        // Re-key the existing peer's callbacks to this attempt.
        peer.onStateChange = { [weak self] state in self?.peerChanged(state, attempt: current) }
        do {
            let offer = try await peer.makeOffer(iceRestart: true)
            guard current == attempt else { return }
            let answer = try await broker.reoffer(hostID: hostID, sessionID: sessionID, offerSDP: offer)
            guard current == attempt else { return }
            try await peer.accept(answerSDP: answer)
            guard current == attempt else { return }
            armConnectDeadline(current)
        } catch {
            guard current == attempt else { return }
            let failure = (error as? CompanionVoiceFailure) ?? .network
            if failure == .renegotiateUnsupported { reofferUnsupported = true }
            switch failure {
            case .rateLimited:
                await stepFailed(failure, fresh: false)
            case let failure where failure.stopsAutomaticRecovery:
                fail(failure, hostID: hostID)
            default: await nextStep(after: nil)
            }
        }
    }

    /// Resume while the desktop still can (live or ended ≤ 60 s ago, chain not exhausted); otherwise the one fresh start.
    private func nextStep(after last: CompanionVoiceFailure?) async {
        guard let outage, phase == .reconnecting, let hostID else { return }
        let withinWindow = clock.now().timeIntervalSince(outage.lostAt) <= Self.resumeWindow
        if !outage.resumeTried, withinWindow, chainResumes < Self.maximumChainResumes, sessionID != nil {
            await runStep(fresh: false)
        } else if !outage.freshUsed {
            await runStep(fresh: true)
        } else {
            if let sessionID { let broker = broker; Task { await broker.hangUp(hostID: hostID, sessionID: sessionID) } }
            switch last {
            case nil, .network?, .unknown?, .sessionGone?, .resumeRefused?, .renegotiateUnsupported?, .audioUnavailable?:
                finish(.ended(.lostConnection))
            case let failure?: finish(.failed(failure))
            }
        }
    }

    /// A resume names the old session; a fresh start doesn't. Each has a fresh client id and a fresh peer.
    private func runStep(fresh: Bool) async {
        guard let hostID, phase == .reconnecting else { return }
        attempt += 1
        let current = attempt
        let previous = fresh ? nil : sessionID
        if fresh { outage?.freshUsed = true } else { outage?.resumeTried = true }
        drainDetector?.reset()
        let peer = newPeer()
        do {
            let offer = try await peer.makeOffer(iceRestart: false)
            guard current == attempt else { return }
            let session = try await broker.start(hostID: hostID, .init(offerSDP: offer, clientSessionID: makeID(),
                                                                       disclosureVersion: Self.disclosureVersion, resumeOf: previous, voiceID: callVoiceID))
            guard current == attempt else {
                let broker = broker; Task { await broker.hangUp(hostID: hostID, sessionID: session.sessionID) }
                return
            }
            if let previous {
                // The desktop ends the old session with `replaced`; that end is silent here.
                chainResumes += 1; replacedSessions.insert(previous)
            } else {
                // A fresh chain: the old session wasn't resumed, so end it on the computer if it's still there.
                chainResumes = 0
                if let old = sessionID { replacedSessions.insert(old); let broker = broker; Task { await broker.hangUp(hostID: hostID, sessionID: old) } }
            }
            sessionID = session.sessionID; expiresAt = session.expiresAt
            callSessionIDs.append(session.sessionID)
            startHeartbeat(hostID: hostID, sessionID: session.sessionID)
            try await peer.accept(answerSDP: session.answerSDP)
            guard current == attempt else { return }
            armConnectDeadline(current)
        } catch {
            guard current == attempt else { return }
            await stepFailed((error as? CompanionVoiceFailure) ?? .network, fresh: fresh)
        }
    }

    private func stepFailed(_ failure: CompanionVoiceFailure, fresh: Bool) async {
        guard let hostID else { return }
        switch failure {
        case .rateLimited(let seconds):
            guard outage?.rateLimitWaited == false else { fail(failure, hostID: hostID); return }
            // One bounded wait per outage. Never shorten Retry-After or start a fresh call because it
            // exceeded the resume window. PUT falls through to resume, never a busy PUT retry.
            let remaining = Self.resumeWindow - clock.now().timeIntervalSince(outage?.lostAt ?? clock.now())
            guard seconds > 0, Double(seconds) < remaining else { fail(failure, hostID: hostID); return }
            // Honour Retry-After, then make one more attempt of the same kind.
            outage?.rateLimitWaited = true
            if fresh { outage?.freshUsed = false } else { outage?.resumeTried = false }
            let current = attempt
            do { try await clock.sleep(.seconds(seconds)) } catch { return }
            guard current == attempt, phase == .reconnecting else { return }
            guard let outage, clock.now().timeIntervalSince(outage.lostAt) < Self.resumeWindow else {
                fail(failure, hostID: hostID); return
            }
            await nextStep(after: failure)
        case let failure where failure.stopsAutomaticRecovery:
            fail(failure, hostID: hostID)
        default:
            // session_gone, resume_refused, network: the one fresh start, if it hasn't been used.
            await nextStep(after: failure)
        }
    }

    /// Retry after a failed or lost call: a brand-new call to the same computer.
    func retry() async {
        guard phase.isFinished, let hostID else { return }
        await start(hostID: hostID, hostName: hostName, targetName: targetName)
    }

    // MARK: Audio

    private func handle(audio event: CompanionVoiceAudioEvent) {
        guard phase.holdsMicrophone else { return }
        switch event {
        case .interruptionBegan:
            isInterrupted = true
            drainDetector?.notePaused()
            applyMicrophone()
        case .interruptionEnded(let shouldResume):
            if shouldResume { resumeAfterInterruption() }
        case let .routeChanged(newRoute, deviceRemoved):
            route = newRoute
            if deviceRemoved {
                // Don't suddenly put the conversation on the loudspeaker: back to the receiver, mic off until asked.
                audio.setSpeaker(false)
                route = audio.route
                mutedForRouteLoss = true
                applyMicrophone()
            }
        case .reset:
            if usesSystemCall {
                // CallKit owns activation: reconfigure the category only, never setActive.
                do { try audio.prepareForSystemCall() } catch { finish(.failed(.audioUnavailable)); return }
            } else {
                do { try audio.activate() } catch { finish(.failed(.audioUnavailable)); return }
            }
            route = audio.route
        }
    }

    private func applyMicrophone() {
        isMuted = mutedByPerson || mutedForRouteLoss || isInterrupted
        peer?.setMicrophoneEnabled(!isMuted && phase != .idle && groupRoute?.sendMicrophone != false)
        // Hold shows as hold, not mute; the person's mute and the route-loss safety mute show as mute.
        if usesSystemCall, phase.holdsMicrophone { systemCall?.reportMuted(mutedByPerson || mutedForRouteLoss) }
        onGroupMicrophoneChanged?()
    }

    // MARK: System call UI (#1040)

    private func handle(system action: CompanionVoiceSystemCallAction) -> Bool {
        switch action {
        case .prepareAudio:
            guard usesSystemCall, phase == .connecting else {
                systemCall?.startRefused(.prepareGuardRejected, error: nil)
                return false
            }
            do { try audio.prepareForSystemCall() } catch {
                systemCall?.startRefused(.prepareCategoryFailed, error: error)
                return false
            }
            systemAudioPrepared = true
            return true
        case .audioActivated:
            guard usesSystemCall, phase.holdsMicrophone else { return false }
            do { try audio.systemAudioActivated() } catch { finish(.failed(.audioUnavailable)); return false }
            systemAudioActive = true
            route = audio.route
            if !isOnHold, isInterrupted {
                // A non-hold deactivation (for example, a declined incoming call) is over: the mic comes back.
                isInterrupted = false
                applyMicrophone()
            }
            return true
        case .audioDeactivated:
            // After the call ended its audio is already released; nothing to do either way.
            guard usesSystemCall, phase.holdsMicrophone else { return true }
            systemAudioActive = false
            audio.systemAudioDeactivated()
            if !isOnHold {
                // The system took the audio without holding the call: paused (mic off) until it gives it back.
                isInterrupted = true
                drainDetector?.notePaused()
                applyMicrophone()
            }
            return true
        case .setMuted(let muted):
            guard usesSystemCall, phase.holdsMicrophone else { return false }
            // Already showing this (for example, the system confirming the app's own route-loss mute): no change.
            guard muted != (mutedByPerson || mutedForRouteLoss) else { return true }
            // Same semantics as the in-app Mute button: a deliberate choice also clears a route-loss mute.
            mutedByPerson = muted
            mutedForRouteLoss = false
            applyMicrophone()
            return true
        case .setHeld(let held):
            guard usesSystemCall, phase.holdsMicrophone else { return false }
            // Hold pauses the call (mic off; the system deactivates the audio); it never ends it.
            isOnHold = held
            isInterrupted = held
            if held { drainDetector?.notePaused() }
            applyMicrophone()
            return true
        case .end:
            guard phase.holdsMicrophone else { return true }
            end()
            return true
        }
    }

    /// Tells the system call UI this call is over. Every end goes through here exactly once per system call.
    private func endSystemCall(_ outcome: CompanionVoicePhase) {
        guard usesSystemCall else { return }
        usesSystemCall = false
        systemAudioPrepared = false
        systemAudioActive = false
        isOnHold = false
        systemCall?.callEnded(outcome)
    }

    // MARK: Transcript

    private func appendTranscript(speaker: CompanionVoiceSpeaker, text: String, itemID: String?, isFinal: Bool) {
        transcript.append(speaker: speaker, text: text, itemID: itemID, isFinal: isFinal)
    }

    // MARK: Ending

    private func stopOnPhone() {
        switch phase {
        case .connecting, .live, .reconnecting:
            if let hostID, let sessionID { let broker = broker; Task { await broker.hangUp(hostID: hostID, sessionID: sessionID) } }
            finish(.ended(.stoppedOnPhone))
        case .disclosure: dismiss()
        default: break
        }
    }

    private func finish(_ final: CompanionVoicePhase) {
        attempt += 1
        if let hostID { broker.invalidatePendingStarts(hostID: hostID) }
        releaseMedia()
        sessionID = nil
        // The computer keeps the summary and transcript; the phone keeps none of it after the call.
        transcript.clear(); attention = []
        phase = final
        endSystemCall(final)
        onReleased?()
        finalize(final)
    }

    private func finalize(_ outcome: CompanionVoicePhase) {
        guard !finalized, let hostID else { return }
        finalized = true
        let record = CompanionVoiceCallRecord(hostID: hostID, sessionIDs: callSessionIDs, outcome: outcome)
        afterCall.callFinalized(record)
        onFinalized?(record)
    }

    private func releaseMedia() {
        flushPendingRelease()
        connectDeadlineGeneration &+= 1
        connectDeadline?.cancel(); connectDeadline = nil
        drainDetector?.reset()
        stopHeartbeat()
        pathMonitor.stop()
        peer?.onStateChange = nil
        // Nothing is captured or played from here on, even while the close is still to come.
        peer?.setMicrophoneEnabled(false)
        peer?.setRemoteAudioEnabled(false)
        let closing = peer
        peer = nil
        // Under the system call UI this only releases WebRTC's audio, and that stays ahead of the system's End (#1073).
        let audio = audio
        let ownsSession = !usesSystemCall
        if !ownsSession { audio.deactivate() }
        release {
            closing?.close()
            if ownsSession { audio.deactivate() }
        }
        isInterrupted = false
        isOnHold = false
        isMuted = false
        groupRoute = nil
        groupLines = nil
        // A group's other legs end with the call that carries them (one call, one CallKit call).
        onGroupReleased?()
    }

    private func release(_ work: @escaping @MainActor () -> Void) {
        guard let deferRelease else { work(); return }
        let pending = CompanionVoicePendingRelease(work)
        pendingRelease = pending
        deferRelease { pending.run() }
    }

    /// Runs a release that is still waiting. Needed before the audio session is used again, and before the app goes.
    private func flushPendingRelease() {
        pendingRelease?.run()
        pendingRelease = nil
    }
}
