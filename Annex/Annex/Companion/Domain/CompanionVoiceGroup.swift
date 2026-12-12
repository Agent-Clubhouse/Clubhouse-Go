import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

// Group voice calls (Agent-Clubhouse/Clubhouse#5189), phone side. Experimental (unlike Voice itself), off by default, and only while voice
// itself is on. A group call is never started on its own: the person starts an ordinary 1:1 call and adds one more
// Dispatcher from inside it (the call screen's Add). The 1:1 call upgrades in place: same call id, same CallKit
// call, same transcript, and its host becomes the PRIMARY. The primary's coordinator owns the floor, the addressed
// participant, mute state, the cap and the ONE transcript.
//
// Media never goes through a host: every leg is this phone ↔ that leg's provider. Signalling for an added leg is
// relayed by the primary: the phone gives its offer to the primary (`group/add`), which starts the leg on host B
// and returns B's answer. The phone never talks to B, and keeps only its 1:1 heartbeat to the primary.
//
// Shapes mirror the desktop's src/shared/voice-group.ts, contract voice-group-v1 DRAFT 1 (docs/contracts/
// voice-group-v1.md on mbp-group-call-remote-leg/group-remote-legs @ b98de78d2). No audio, key or provider error
// text is part of a snapshot. TODO(contract): draft, not final; only the DEBUG mock implements the transport.

/// Where one participant stands. Mirrors `GroupParticipantStatus`.
nonisolated enum CompanionGroupParticipantStatus: String, Equatable, Sendable, CaseIterable {
    /// Its session is being made or attached.
    case connecting
    /// Connected and addressed (an indicator only; who hears the mic is each participant's `hearsMic`).
    case listening
    /// Connected, not addressed. It still hears the person's mic when the host says `hearsMic`.
    case waiting
    /// Its voice holds the floor and is the one heard.
    case speaking
    /// The person muted this participant: listen-only. It is never played, but still hears the mic when the
    /// host says `hearsMic`.
    case muted
    /// Connection lost, inside `leaveGrace`: audio and its floor turn stop.
    case paused
    /// The grace passed: gone from the call. Adding it back is a fresh join with fresh consent.
    case left
    /// Ended by the person, the cap or the backend.
    case ended
    /// A status this phone doesn't know (a newer host): still in the call, but it neither hears the mic nor is
    /// played, whatever `hearsMic` or `audibleId` say, until a known status comes back. Never sent by a host.
    case unknown = "__unknown__"

    /// Connected and addressable. Mic and playback come only from `hearsMic` and `audibleID`, never from status.
    var isReachable: Bool { self == .listening || self == .waiting || self == .speaking }
    /// Still part of the call (counts toward the participant cap).
    var isPresent: Bool { self != .left && self != .ended }

    var label: String {
        switch self {
        case .connecting: "Connecting"
        case .listening: "Listening"
        case .waiting: "Waiting"
        case .speaking: "Speaking"
        case .muted: "Muted"
        case .paused: "Reconnecting"
        case .left: "Left"
        case .ended: "Ended"
        case .unknown: "Unavailable"
        }
    }
}

/// Why a group call, or one of its legs, ended. Mirrors `GroupCallEndReason`.
/// Unknown reasons decode to `unknown` and end with the generic "Call ended." text.
nonisolated enum CompanionGroupCallEndReason: Equatable, Sendable {
    case stopped, cap, backend, turnedOff, failed
    /// Delta 3: 5 minutes with no speech from anyone, the same as a 1:1 call.
    case idle
    /// A reason this app doesn't know. Its text is never shown.
    case unknown

    init(wire: String) {
        self = switch wire {
        case "stopped": .stopped
        case "cap": .cap
        case "backend": .backend
        case "turned_off": .turnedOff
        case "failed": .failed
        case "idle": .idle
        default: .unknown
        }
    }
}

/// Why a host can't be added now. Mirrors `GroupCallUnavailableReason`; the text is fixed and local.
nonisolated enum CompanionGroupCallUnavailableReason: Equatable, Sendable {
    case hostOffline, notPaired, groupCallsOff, voiceCallsOff, voiceNotConfigured, providerNeedsDataChannel
    case hostOutdated, notAllowed, busy, alreadyInCall
    /// A reason this app doesn't know. Its text is never shown.
    case unknown

    init(wire: String) {
        self = switch wire {
        case "host_offline": .hostOffline
        case "not_paired": .notPaired
        case "group_calls_off": .groupCallsOff
        case "voice_calls_off": .voiceCallsOff
        case "voice_not_configured": .voiceNotConfigured
        case "provider_needs_data_channel": .providerNeedsDataChannel
        case "host_outdated": .hostOutdated
        case "not_allowed": .notAllowed
        case "busy": .busy
        case "already_in_call": .alreadyInCall
        default: .unknown
        }
    }

    var message: String {
        switch self {
        case .hostOffline: "Offline"
        case .notPaired: "Not paired with this computer"
        case .groupCallsOff: "Group calls are off on that computer"
        case .voiceCallsOff: "Calls from paired devices are off there"
        case .voiceNotConfigured: "Voice isn't set up there"
        case .providerNeedsDataChannel: CompanionGroupCallCandidate.cantJoinFromPhoneText
        case .hostOutdated: "Update Clubhouse on that computer"
        case .notAllowed: "Not allowed"
        case .busy: "Busy on another call"
        case .alreadyInCall: "Already in this call"
        case .unknown: "Not available now"
        }
    }
}

/// Why a group request was refused. Mirrors `GROUP_CALL_ERROR_CODES`; the text is always fixed and local.
nonisolated enum CompanionGroupCallError: Error, Equatable, Sendable {
    case off, busy, tooMany, unknownHost, noConsent, consentChanged, badMedia, notActive, notPaused, notOwner, failed
    case hostOffline, groupCallsOff, voiceCallsOff, voiceNotConfigured, providerNeedsDataChannel, hostOutdated
    case notUpgradable

    /// An unknown code fails closed as `failed`.
    init(code: String) {
        self = switch code {
        case "off": .off
        case "busy": .busy
        case "too_many": .tooMany
        case "unknown_host": .unknownHost
        case "no_consent": .noConsent
        case "consent_changed": .consentChanged
        case "bad_media": .badMedia
        case "not_active": .notActive
        case "not_paused": .notPaused
        case "not_owner": .notOwner
        case "host_offline": .hostOffline
        case "group_calls_off": .groupCallsOff
        case "voice_calls_off": .voiceCallsOff
        case "voice_not_configured": .voiceNotConfigured
        case "provider_needs_data_channel": .providerNeedsDataChannel
        case "host_outdated": .hostOutdated
        case "not_upgradable": .notUpgradable
        default: .failed
        }
    }

    var message: String {
        switch self {
        case .off: "Group calls are turned off on your computer."
        case .busy: "Voice is busy. Try again when the other call ends."
        case .tooMany: "A group call has at most \(CompanionGroupCall.maximumParticipants) Dispatchers."
        case .unknownHost: "That Dispatcher is not available for a group call."
        case .noConsent: "Confirm where your audio goes before anyone joins."
        case .consentChanged: "A Dispatcher's voice settings changed. Confirm again."
        case .badMedia: "The voice connection offer was not valid."
        case .notActive: "That Dispatcher is not in this call."
        case .notPaused: "That Dispatcher is not reconnecting."
        case .notOwner: "Another device owns this group call."
        case .failed: "Couldn't add to the call. Your call continues."
        case .hostOffline: "That computer is offline."
        case .groupCallsOff: "Group calls are off on that computer."
        case .voiceCallsOff: "Calls from paired devices are off on that computer."
        case .voiceNotConfigured: "Voice isn't set up on that computer."
        case .providerNeedsDataChannel: "That Dispatcher's voice service can't join from a phone yet."
        case .hostOutdated: "Update Clubhouse on that computer to add it to a call."
        case .notUpgradable: "This call can't add another Dispatcher."
        }
    }
}

nonisolated enum CompanionGroupCall {
    /// `GROUP_CALL_CONTRACT_VERSION`: the lowest `availability.group.version` this phone works with.
    static let contractVersion = 1
    /// `GROUP_CALL_MAX_PARTICIPANTS`: at most two Dispatchers in one call, the primary included.
    static let maximumParticipants = 2
    /// `GROUP_CALL_DEFAULT_CAP_S`.
    static let defaultCapSeconds = 20 * 60
    /// `GROUP_CALL_TRANSCRIPT_MAX`.
    static let transcriptMaximum = 200
    /// Most joined/left notices a snapshot carries.
    static let noticesMaximum = 10
    /// `GROUP_CALL_SNAPSHOT_KEEPALIVE_MS`: the primary resends its snapshot this often while active, same seq.
    static let snapshotKeepalive: Duration = .milliseconds(4_000)
    /// `GROUP_CALL_SNAPSHOT_STALE_MS`: with no snapshot (or keepalive) for this long, the group shows as degraded.
    static let snapshotStale: Duration = .milliseconds(10_000)
    /// `GROUP_CALL_LEAVE_GRACE_MS`: paused → left.
    static let leaveGrace: Duration = .milliseconds(1_500)
    /// `GROUP_CALL_CATCH_UP_MAX_CHARS`. The primary writes the catch-up; the phone never sends one.
    static let catchUpMaximumCharacters = 2_000

    /// `GROUP_CALL_NO_CAP_S` (contract §14): a group call with no limit still sends `capS` and `remainingS`, as this
    /// value. It never counts down and is never 0. Anything below it is a real bound (a phone-started call still
    /// carries what is left of its broker lifetime) and is shown.
    static let noCapSeconds = 86_400

    /// Whether this `capS` / `remainingS` is a real limit to show, rather than the no-limit marker.
    static func isLimited(_ seconds: Int) -> Bool { seconds < noCapSeconds }

    /// The group call's status line when nothing else (reconnecting, hold, mute) takes it: the time left when the
    /// call has a real limit, the ordinary "Live" when it has none.
    static func statusText(remainingSeconds: Int?) -> String {
        guard let remaining = remainingSeconds else { return "Connecting…" }
        guard isLimited(remaining) else { return "Live" }
        return "\(Int((Double(remaining) / 60).rounded(.up))) min left"
    }

    /// The call's time bound. On an upgrade it is what is left of the 1:1 call's own bound, not a fresh cap.
    static func capText(_ seconds: Int) -> String {
        let seconds = max(0, seconds)
        return seconds % 60 == 0 ? "\(seconds / 60) min" : "\(seconds / 60) min \(seconds % 60) s"
    }
}

/// A host's group-call capability, from the catalog's `availability.group` (`?capabilities=group_call`).
nonisolated struct CompanionGroupCallCapability: Equatable, Sendable {
    let version: Int
    let enabled: Bool
    /// Add shows only for a host that answers a version this phone works with, and is enabled.
    var allowsAdd: Bool { version >= CompanionGroupCall.contractVersion && enabled }
}

/// One Dispatcher a person may add: a host and its own voice backend. Mirrors `GroupCallCandidate`.
nonisolated struct CompanionGroupCallCandidate: Equatable, Sendable, Identifiable {
    var id: String { hostID }
    let hostID: String
    /// The Dispatcher's name on that host.
    let label: String
    let providerID: String
    let providerLabel: String
    /// Who hears the person's audio on this leg.
    let audioRecipient: String
    let voice: String
    let voiceLabel: String
    /// Estimated US dollars per active minute; nil when it is not priced per minute.
    let activePerMinute: Double?
    let requiresDataChannel: Bool
    /// A phone can carry this leg today (false when it needs a data channel). Read from the host, never inferred.
    let phoneJoinable: Bool

    static let cantJoinFromPhoneText = "Can't join from phone yet"

    /// The privacy disclosure the consent sheet must show is all there: who runs the voice, who hears the audio, and
    /// which voice. Without it the destination can't be confirmed.
    var isDisclosed: Bool {
        [providerID, providerLabel, audioRecipient, voice, voiceLabel].allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    var priceText: String {
        guard let activePerMinute else { return "Not priced" }
        return String(format: "About $%.2f a minute", activePerMinute)
    }
}

/// A host the person can see but can't add now. Mirrors `GroupCallUnavailable`.
nonisolated struct CompanionGroupCallUnavailable: Equatable, Sendable, Identifiable {
    var id: String { hostID }
    let hostID: String
    let label: String
    let reason: CompanionGroupCallUnavailableReason
}

/// What the Add list shows. Mirrors `GroupCallHosts`.
nonisolated struct CompanionGroupCallHosts: Equatable, Sendable {
    let eligible: [CompanionGroupCallCandidate]
    let unavailable: [CompanionGroupCallUnavailable]
}

/// What the person confirms before any audio leaves the device for a new destination: every destination (existing
/// and new) and the cap. Mirrors `GroupCallConsentRequest`. Used once.
nonisolated struct CompanionGroupCallConsentRequest: Equatable, Sendable, Identifiable {
    let id: String
    /// The existing participant(s) first, then the new one.
    let participants: [CompanionGroupCallCandidate]
    let capSeconds: Int
    /// The 1:1 call id being upgraded, on the first add.
    let upgradeOf: String?
    /// §18: offered only when both Dispatchers can hear each other. The line is shown word for word with the
    /// destinations; the token is echoed on add only because the line was shown.
    var relay: CompanionGroupCallRelayOffer? = nil
}

/// §18 `GroupCallConsentRequest.relay`: `{token, line}`.
nonisolated struct CompanionGroupCallRelayOffer: Equatable, Sendable {
    /// Opaque, single-use, `[A-Za-z0-9._:-]{1,128}`.
    let token: String
    /// Plain text (never Markdown), at most 300 characters, built by the host.
    let line: String
}

/// Mirrors `GroupParticipantView`.
nonisolated struct CompanionGroupParticipant: Equatable, Sendable, Identifiable {
    /// The leg id, stable for the call.
    let id: String
    let hostID: String
    let label: String
    let providerLabel: String
    let voiceLabel: String
    var status: CompanionGroupParticipantStatus
    /// Replies held for this participant until it gets the floor.
    var queued: Int
    /// The primary's own leg. Ending it ends the call.
    let isPrimary: Bool
    /// Contract delta 2: the host says whether this leg hears the person's mic (every live leg, muted included;
    /// false while connecting, paused, left or ended). REQUIRED on the wire: nil means the snapshot is invalid,
    /// which counts as false for the mic and asks for a full pull.
    var hearsMic: Bool?
    /// Delta 4 (§13): that host's Dispatcher chat agent id, for its picture. Optional: without it the face falls back
    /// to initials.
    var agentID: String? = nil
}

/// Mirrors `GroupTranscriptEntryView`. Entry ids are stable.
nonisolated struct CompanionGroupTranscriptEntry: Equatable, Sendable, Identifiable {
    let id: String
    /// The participant (leg) id, or nil for the person.
    let participantID: String?
    let speaker: String
    let text: String
    let isFinal: Bool
}

/// Mirrors `GroupCallNotice`: joined/left, newest last.
nonisolated struct CompanionGroupCallNotice: Equatable, Sendable, Identifiable {
    /// §19 adds `handoff`; a kind this phone doesn't know is skipped.
    enum Kind: String, Equatable, Sendable { case joined, left, handoff }
    let id: String
    let kind: Kind
    /// For `handoff`, `to`'s (who has the floor now).
    let participantID: String
    let label: String
    /// Epoch ms on the primary.
    let at: Double
    /// §19, `handoff` only: whose turn ended.
    var fromID: String? = nil

    /// Notices carry no free text: the words come from the labels. A hand-off names whose turn ended from the
    /// call's participants; if that one can't be found, only who has the floor now.
    func text(in participants: [CompanionGroupParticipant]) -> String {
        switch kind {
        case .joined: return "\(label) joined"
        case .left: return "\(label) left"
        case .handoff:
            guard let from = participants.first(where: { $0.id == fromID })?.label else { return "\(label) takes over" }
            return "\(from) hands over to \(label)"
        }
    }
}

/// The whole call, from the primary. Mirrors `GroupCallSnapshot`.
nonisolated struct CompanionGroupCallSnapshot: Equatable, Sendable {
    enum State: String, Equatable, Sendable { case active, ended }
    /// After the upgrade: the 1:1 call's session id.
    let callID: String
    /// +1 on every change; a keepalive resend keeps it.
    let seq: Int
    let state: State
    var endReason: CompanionGroupCallEndReason?
    let participants: [CompanionGroupParticipant]
    /// The one participant sent the microphone.
    let addressedID: String?
    /// The one participant heard now, if any.
    let audibleID: String?
    /// Includes the 1:1 turns from before the upgrade. On a push with `transcriptDelta`, only changed entries.
    var transcript: [CompanionGroupTranscriptEntry]
    var transcriptDelta: Bool = false
    let notices: [CompanionGroupCallNotice]
    let remainingSeconds: Int
    /// §17: the participant kept answering each time (a keep pick). Absent in auto and after a one-turn pick.
    var pinnedID: String? = nil
    /// §18: the two Dispatchers hear each other.
    var relay: Bool = false
    /// §19: the planned next speaker while a hand-off is pending (equals `addressedID`, differs from `audibleID`).
    var nextID: String? = nil

    /// This push's transcript applied on top of what was already held (upsert by id, order kept, newest appended).
    func merged(onto base: CompanionGroupCallSnapshot?) -> CompanionGroupCallSnapshot {
        guard transcriptDelta, let base else { var full = self; full.transcriptDelta = false; return full }
        var entries = Self.deduplicated(base.transcript)
        var index = Dictionary(uniqueKeysWithValues: entries.enumerated().map { ($1.id, $0) })
        for entry in transcript {
            if let at = index[entry.id] { entries[at] = entry } else { index[entry.id] = entries.count; entries.append(entry) }
        }
        if entries.count > CompanionGroupCall.transcriptMaximum { entries.removeFirst(entries.count - CompanionGroupCall.transcriptMaximum) }
        var merged = self
        merged.transcript = entries
        merged.transcriptDelta = false
        return merged
    }

    /// One entry per id, where it was first seen, with the latest content (a replace by id keeps its position).
    /// Never trusts the primary not to repeat an id.
    static func deduplicated(_ entries: [CompanionGroupTranscriptEntry]) -> [CompanionGroupTranscriptEntry] {
        var result: [CompanionGroupTranscriptEntry] = []
        var index: [String: Int] = [:]
        for entry in entries {
            if let at = index[entry.id] { result[at] = entry } else { index[entry.id] = result.count; result.append(entry) }
        }
        return result
    }
}

/// What `group/add` answers. Mirrors `GroupCallStartedView`.
nonisolated struct CompanionGroupCallStarted: Equatable, Sendable {
    struct Leg: Equatable, Sendable {
        let id: String
        let hostID: String
        /// Only the new leg has one.
        let answerSDP: String?
        let failed: Bool
        /// The upgraded 1:1 leg: it keeps its existing peer connection.
        let adopted: Bool
    }
    let callID: String
    let legs: [Leg]
}

/// §17: how long an address lasts. `turn` is one answer, then back to auto; `keep` keeps asking that participant
/// until a new pick, auto, or that participant is muted or leaves. The phone always sends it.
nonisolated enum CompanionGroupAddressScope: String, Equatable, Sendable {
    case turn, keep
}

/// `group/{callId}/control` actions.
nonisolated enum CompanionGroupCallControl: Equatable, Sendable {
    case address(legID: String, scope: CompanionGroupAddressScope)
    /// §17: back to automatic turn-taking; ends any keep pin. No legId, no scope.
    case auto
    case mute(legID: String)
    case unmute(legID: String)
    case drained(legID: String)
    case mediaLost(legID: String)
    case endLeg(legID: String)
    case endAll

    var action: String {
        switch self {
        case .address: "address"
        case .auto: "auto"
        case .mute: "mute"
        case .unmute: "unmute"
        case .drained: "drained"
        case .mediaLost: "media_lost"
        case .endLeg: "end_leg"
        case .endAll: "end_all"
        }
    }

    var legID: String? {
        switch self {
        case .address(let id, _), .mute(let id), .unmute(let id), .drained(let id), .mediaLost(let id), .endLeg(let id): id
        case .auto, .endAll: nil
        }
    }

    /// Only `address` carries a scope (§17: a scope on any other action is refused).
    var scope: CompanionGroupAddressScope? {
        switch self {
        case .address(_, let scope): scope
        default: nil
        }
    }
}

/// The mic and playback route for one leg. Mirrors the desktop renderer's `groupMediaRoutes`.
nonisolated struct CompanionGroupLegRoute: Equatable, Sendable {
    var sendMicrophone: Bool
    var play: Bool
    static let closed = CompanionGroupLegRoute(sendMicrophone: false, play: false)

    /// Contract deltas 1 and 2: the person's mic goes to every leg the host says `hearsMic` (a muted, listen-only
    /// Dispatcher included) all the time; their own mute stops it to all. `addressedId` only marks who answers
    /// next: it never gates the mic. Playback comes only from `audibleId`, the floor-holder.
    static func routes(_ snapshot: CompanionGroupCallSnapshot, personMuted: Bool) -> [String: CompanionGroupLegRoute] {
        var routes: [String: CompanionGroupLegRoute] = [:]
        let active = snapshot.state == .active
        for participant in snapshot.participants {
            // A status this phone doesn't know closes that leg both ways, the primary's included.
            let known = participant.status != .unknown
            routes[participant.id] = .init(sendMicrophone: active && known && participant.hearsMic == true && !personMuted,
                                           play: active && known && snapshot.audibleID == participant.id)
        }
        return routes
    }
}

/// The phone ↔ primary routes of contract §6, plus the `voice.group.snapshot` event. Swappable: the live transport
/// (`CompanionLiveGroupCallTransport`, gated on the switch and the catalog) or the DEBUG-only mock. Implementations map `{code, message}` refusals to
/// `CompanionGroupCallError` (never showing the host's text) and decode pushes before calling `onSnapshot`.
protocol CompanionGroupCallTransport: AnyObject {
    /// `voice.group.snapshot {sessionId, snapshot}` from a primary host.
    @MainActor var onSnapshot: (@MainActor (_ primaryHostID: String, _ sessionID: String, CompanionGroupCallSnapshot) -> Void)? { get set }
    /// The host's `availability.group` from its catalog, or nil when it sent none (an older host).
    @MainActor func capability(hostID: String) -> CompanionGroupCallCapability?
    /// `GET group/hosts?sessionId=`. Nothing is connected.
    @MainActor func hosts(primaryHostID: String, sessionID: String) async throws -> CompanionGroupCallHosts
    /// `POST group/prepare-add {sessionId, hostId}`. Nothing is connected.
    @MainActor func prepareAdd(primaryHostID: String, sessionID: String, hostID: String) async throws -> CompanionGroupCallConsentRequest
    /// `POST group/add {consentId, offerSdp, relayToken?}`: the person confirmed; upgrades in place and relays the
    /// offer to B. `relayToken` only from a confirmation that showed the relay line (§18).
    @MainActor func add(primaryHostID: String, consentID: String, offerSDP: String, relayToken: String?) async throws -> CompanionGroupCallStarted
    /// `GET group/{callId}/snapshot`: the full snapshot (resync after a gap).
    @MainActor func snapshot(primaryHostID: String, callID: String) async throws -> CompanionGroupCallSnapshot
    /// `POST group/{callId}/control`.
    @MainActor func control(primaryHostID: String, callID: String, _ control: CompanionGroupCallControl) async throws
}

/// No transport (no live 1:1 broker to pair through). Every host has no capability, so the Add control never shows.
@MainActor final class CompanionUnavailableGroupCallTransport: CompanionGroupCallTransport {
    // ARC-only teardown: an optional callback only; see docs/isolated-deinit.md.
    nonisolated deinit {}
    var onSnapshot: (@MainActor (String, String, CompanionGroupCallSnapshot) -> Void)?
    func capability(hostID: String) -> CompanionGroupCallCapability? { nil }
    func hosts(primaryHostID: String, sessionID: String) async throws -> CompanionGroupCallHosts { throw CompanionGroupCallError.hostOutdated }
    func prepareAdd(primaryHostID: String, sessionID: String, hostID: String) async throws -> CompanionGroupCallConsentRequest {
        throw CompanionGroupCallError.hostOutdated
    }
    func add(primaryHostID: String, consentID: String, offerSDP: String, relayToken: String?) async throws -> CompanionGroupCallStarted {
        throw CompanionGroupCallError.hostOutdated
    }
    func snapshot(primaryHostID: String, callID: String) async throws -> CompanionGroupCallSnapshot { throw CompanionGroupCallError.hostOutdated }
    func control(primaryHostID: String, callID: String, _ control: CompanionGroupCallControl) async throws {
        throw CompanionGroupCallError.hostOutdated
    }
}
