#if DEBUG
import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

// DEBUG-only group-call primary (#5189): a small simulated coordinator behind `CompanionGroupCallTransport`, shaped on
// contract voice-group-v1 DRAFT 1. Unit tests, hosted tests and the `--voice-group-mock` simulator flow run the whole
// add → consent → upgrade → floor → end path with no computer, provider or audio. Fixture data, not a verified host.

@MainActor final class CompanionMockGroupCallTransport: CompanionGroupCallTransport {
    // ARC-only teardown: values, fixtures, continuations and a cancellable demo task; see docs/isolated-deinit.md.
    nonisolated deinit {}

    var onSnapshot: (@MainActor (String, String, CompanionGroupCallSnapshot) -> Void)?

    // MARK: Fixtures and scripted results

    /// Every host answers this unless `capabilities` names it. Nil models an older host (no `availability.group`).
    var defaultCapability: CompanionGroupCallCapability? = .init(version: 1, enabled: true)
    var capabilities: [String: CompanionGroupCallCapability?] = [:]
    var primaryLabel = "Navi"
    var hostsFixture = CompanionMockGroupCallTransport.fixture
    var hostsFailure: CompanionGroupCallError?
    var prepareFailure: CompanionGroupCallError?
    var addFailure: CompanionGroupCallError?
    /// The primary upgrades but B's leg fails to start.
    var newLegFails = false
    /// Holds `add` until `releaseAdd()`, to test teardown during an add.
    var holdAdd = false
    /// The 1:1 turns the primary already holds; they open the group transcript after the upgrade.
    var oneToOneTranscript: [(person: Bool, text: String)] = []
    /// The simulator flow: joins, speaks, frees the floor and sends keepalives by itself.
    var demo = false
    /// The primary doesn't answer pulls (a stale or unreachable primary).
    var holdPulls = false
    /// Holds the next control's answer until `releaseControl()`: a slow answer, so a later control could overtake it.
    var holdNextControl = false
    /// The next control is refused with this, once.
    var controlFailure: CompanionGroupCallError?

    static let fixture = CompanionGroupCallHosts(
        eligible: [
            .init(hostID: "mock-host-b", label: "Atlas", providerID: "openai-realtime", providerLabel: "OpenAI (mock)",
                  audioRecipient: "OpenAI", voice: "cedar", voiceLabel: "Cedar", activePerMinute: 0.06,
                  requiresDataChannel: false, phoneJoinable: true),
            CompanionMockGroupCallTransport.inferred(
                hostID: "mock-host-c", label: "Orion", providerID: "azure-voice-live", providerLabel: "Azure Voice Live (mock)",
                audioRecipient: "Microsoft Azure", voice: "ava", voiceLabel: "Ava", activePerMinute: nil),
        ],
        unavailable: [.init(hostID: "mock-host-d", label: "Lab Mac", reason: .hostOffline)])

    /// Mock only: production reads `phoneJoinable` from the host and never infers it from a provider id.
    static func inferred(hostID: String, label: String, providerID: String, providerLabel: String, audioRecipient: String,
                         voice: String, voiceLabel: String, activePerMinute: Double?) -> CompanionGroupCallCandidate {
        let needsDataChannel = providerID.lowercased().hasPrefix("azure")
        return .init(hostID: hostID, label: label, providerID: providerID, providerLabel: providerLabel, audioRecipient: audioRecipient,
                     voice: voice, voiceLabel: voiceLabel, activePerMinute: activePerMinute,
                     requiresDataChannel: needsDataChannel, phoneJoinable: !needsDataChannel)
    }

    // MARK: Recorded requests

    private(set) var hostsRequests: [(host: String, session: String)] = []
    private(set) var prepares: [(session: String, host: String)] = []
    private(set) var adds: [(consentID: String, offer: String, relayToken: String?)] = []
    /// §18: the relay is on (its token was echoed) while the two confirmed hosts are present.
    private var relayOn = false
    /// §18: offer a relay when both legs can take one (no Azure leg). Off to test a call without the offer.
    var offersRelay = true
    private(set) var pulls = 0
    private(set) var controls: [CompanionGroupCallControl] = []
    /// Controls in the order their answers came back.
    private(set) var controlsAnswered: [CompanionGroupCallControl] = []
    private var heldControl: CheckedContinuation<Void, Never>?
    private(set) var pushes: [CompanionGroupCallSnapshot] = []

    // MARK: The simulated coordinator

    private struct Leg {
        let id: String
        let candidate: CompanionGroupCallCandidate
        let primary: Bool
        var phase: CompanionGroupParticipantStatus = .connecting
        var muted = false
        var queued = 0
    }
    private var consents: [String: (session: String, request: CompanionGroupCallConsentRequest)] = [:]
    private var consentCount = 0
    private(set) var callID: String?
    private var primaryHostID: String?
    private var seq = 0
    private var state: CompanionGroupCallSnapshot.State = .active
    private var endReason: CompanionGroupCallEndReason?
    private var legs: [Leg] = []
    private(set) var addressedID: String?
    /// §17: the keep pick, if any.
    private(set) var pinnedID: String?
    /// §19: a pick made while someone else speaks; the floor passes to it when that turn ends (§15).
    private(set) var nextID: String?
    private(set) var audibleID: String?
    private var transcript: [CompanionGroupTranscriptEntry] = []
    private var changed: [String] = []
    private var notices: [CompanionGroupCallNotice] = []
    private var entryCount = 0
    private var heldAdd: CheckedContinuation<Void, Never>?
    private var demoTask: Task<Void, Never>?

    func capability(hostID: String) -> CompanionGroupCallCapability? {
        if let entry = capabilities[hostID] { return entry }
        return defaultCapability
    }

    func hosts(primaryHostID: String, sessionID: String) async throws -> CompanionGroupCallHosts {
        hostsRequests.append((primaryHostID, sessionID))
        if let hostsFailure { throw hostsFailure }
        let inCall = Set(legs.filter { state == .active && $0.phase.isPresent }.map(\.candidate.hostID))
        return .init(eligible: hostsFixture.eligible.filter { !inCall.contains($0.hostID) },
                     unavailable: hostsFixture.unavailable + hostsFixture.eligible.filter { inCall.contains($0.hostID) }
                        .map { .init(hostID: $0.hostID, label: $0.label, reason: .alreadyInCall) })
    }

    func prepareAdd(primaryHostID: String, sessionID: String, hostID: String) async throws -> CompanionGroupCallConsentRequest {
        prepares.append((sessionID, hostID))
        if let prepareFailure { throw prepareFailure }
        guard let candidate = hostsFixture.eligible.first(where: { $0.hostID == hostID }) else { throw CompanionGroupCallError.unknownHost }
        guard state != .active || legs.filter({ $0.phase.isPresent && !$0.primary }).isEmpty else { throw CompanionGroupCallError.tooMany }
        consentCount += 1
        let existing = (state == .active ? legs.first(where: \.primary)?.candidate : nil) ?? primaryCandidate(primaryHostID)
        let relay: CompanionGroupCallRelayOffer? = offersRelay && !existing.requiresDataChannel && !candidate.requiresDataChannel
            ? .init(token: "relay-\(consentCount)",
                    line: "\(existing.label) and \(candidate.label) hear each other: what one says is sent, as text, to the other's provider.")
            : nil
        let request = CompanionGroupCallConsentRequest(id: "consent-\(consentCount)", participants: [existing, candidate],
                                                       capSeconds: CompanionGroupCall.defaultCapSeconds,
                                                       upgradeOf: callID == nil ? sessionID : nil, relay: relay)
        consents[request.id] = (sessionID, request)
        return request
    }

    func add(primaryHostID: String, consentID: String, offerSDP: String, relayToken: String?) async throws -> CompanionGroupCallStarted {
        adds.append((consentID, offerSDP, relayToken))
        // Used once, whatever the outcome.
        guard let consent = consents.removeValue(forKey: consentID) else { throw CompanionGroupCallError.noConsent }
        // A missing or wrong token is no relay, never a refusal.
        relayOn = relayToken != nil && relayToken == consent.request.relay?.token
        if holdAdd { await withCheckedContinuation { heldAdd = $0 } }
        if let addFailure { throw addFailure }
        guard offerSDP.hasPrefix("v=0") else { throw CompanionGroupCallError.badMedia }
        // A new call (the last one ended, or another session): a fresh group. Like the desktop, only that first
        // add answers the adopted 1:1 leg; adding to the existing group answers just the new leg.
        let upgrading = callID == nil || state != .active || callID != consent.session
        if upgrading {
            callID = consent.session
            endReason = nil
            transcript = []
            self.primaryHostID = primaryHostID
            state = .active
            var primary = Leg(id: "\(consent.session)-1", candidate: consent.request.participants[0], primary: true)
            primary.phase = .listening
            legs = [primary]
            addressedID = primary.id
            for (index, line) in oneToOneTranscript.enumerated() {
                upsert(.init(id: "1to1-\(index)", participantID: line.person ? nil : primary.id,
                             speaker: line.person ? "You" : primary.candidate.label, text: line.text, isFinal: true))
            }
        }
        guard let newCandidate = consent.request.participants.last, let callID else { throw CompanionGroupCallError.failed }
        let leg = Leg(id: "\(callID)-\(legs.count + 1)", candidate: newCandidate, primary: false,
                      phase: newLegFails ? .ended : .connecting)
        legs.append(leg)
        seq += 1
        if demo { runDemo(legID: leg.id) }
        let adoptedLeg: [CompanionGroupCallStarted.Leg] = upgrading
            ? [.init(id: legs[0].id, hostID: legs[0].candidate.hostID, answerSDP: nil, failed: false, adopted: true)] : []
        return .init(callID: callID, legs: adoptedLeg + [
            .init(id: leg.id, hostID: newCandidate.hostID, answerSDP: newLegFails ? nil : "v=0 mock-group-answer-\(legs.count)",
                  failed: newLegFails, adopted: false),
        ])
    }

    func releaseAdd() { let held = heldAdd; heldAdd = nil; held?.resume() }

    func snapshot(primaryHostID: String, callID: String) async throws -> CompanionGroupCallSnapshot {
        pulls += 1
        if holdPulls { throw CompanionGroupCallError.hostOffline }
        guard callID == self.callID else { throw CompanionGroupCallError.notActive }
        return current(delta: false)
    }

    func releaseControl() { let held = heldControl; heldControl = nil; held?.resume() }

    func control(primaryHostID: String, callID: String, _ control: CompanionGroupCallControl) async throws {
        controls.append(control)
        if holdNextControl { holdNextControl = false; await withCheckedContinuation { heldControl = $0 } }
        defer { controlsAnswered.append(control) }
        if let failure = controlFailure { controlFailure = nil; throw failure }
        guard callID == self.callID, state == .active else { throw CompanionGroupCallError.notActive }
        switch control {
        case .address(let id, let scope):
            addressedID = id
            pinnedID = scope == .keep ? id : nil
            // §15: a pick lets the current turn finish; the picked one answers next.
            if let audible = audibleID, audible != id { nextID = id } else { nextID = nil }
        case .auto:
            pinnedID = nil
        case .mute(let id):
            update(id) { $0.muted = true }
            if audibleID == id { audibleID = nil }
            if pinnedID == id { pinnedID = nil }
            if nextID == id { nextID = nil }
            if addressedID == id { addressedID = legs.first { $0.phase == .listening && !$0.muted }?.id ?? legs.first { $0.phase.isReachable && !$0.muted }?.id }
        case .unmute(let id):
            update(id) { $0.muted = false }
            if addressedID == nil { addressedID = id }
        case .drained(let id):
            if audibleID == id { turnEnded() }
        case .mediaLost(let id):
            update(id) { $0.phase = .paused }
            if audibleID == id { audibleID = nil }
        case .endLeg(let id):
            leave(id, phase: .ended)
            return
        case .endAll:
            end(.stopped)
            return
        }
        push()
    }

    // MARK: Test and demo drivers

    /// Host B's leg is up: it joins (a `joined` notice) and waits; the primary stays addressed.
    func join(_ legID: String) {
        update(legID) { $0.phase = .waiting }
        notice(.joined, legID)
        push()
    }

    /// A participant speaks: it takes a free floor (or its own); otherwise its reply waits in line.
    func speak(_ legID: String, _ text: String, final: Bool = true, entryID: String? = nil) {
        guard let leg = legs.first(where: { $0.id == legID }), leg.phase.isReachable || leg.phase == .muted, !leg.muted else { return }
        if audibleID == nil || audibleID == legID {
            audibleID = legID
            entryCount += 1
            upsert(.init(id: entryID ?? "t\(entryCount)", participantID: legID, speaker: leg.candidate.label, text: text, isFinal: final))
        } else {
            update(legID) { $0.queued += 1 }
        }
        push()
    }

    func personSays(_ text: String) {
        entryCount += 1
        upsert(.init(id: "t\(entryCount)", participantID: nil, speaker: "You", text: text, isFinal: true))
        push()
    }

    /// The floor holder's turn ends here (the primary's own backstop).
    func floorFreed() { turnEnded(); push() }

    /// The speaker's turn ended: a planned hand-off completes, once, with a `handoff` notice (§19).
    private func turnEnded() {
        if let from = audibleID, let next = nextID, next != from, let to = legs.first(where: { $0.id == next }) {
            notices.append(.init(id: "n\(notices.count + 1)-\(next)", kind: .handoff, participantID: next, label: to.candidate.label,
                                 at: Date().timeIntervalSince1970 * 1000, fromID: from))
            if notices.count > CompanionGroupCall.noticesMaximum { notices.removeFirst() }
        }
        nextID = nil
        audibleID = nil
    }

    /// paused → left after the grace: a `left` notice.
    func leave(_ legID: String, phase: CompanionGroupParticipantStatus = .left) {
        update(legID) { $0.phase = phase; $0.queued = 0 }
        if audibleID == legID { audibleID = nil }
        if addressedID == legID { addressedID = legs.first { $0.phase.isReachable }?.id }
        if pinnedID == legID { pinnedID = nil }
        if nextID == legID { nextID = nil }
        notice(.left, legID)
        push()
    }

    func endCall(_ reason: CompanionGroupCallEndReason) { end(reason) }

    /// A resend with the same seq: empty delta, every other field complete.
    func keepalive() {
        guard let callID, let primaryHostID else { return }
        let snapshot = current(delta: true, changedOnly: [])
        pushes.append(snapshot)
        onSnapshot?(primaryHostID, callID, snapshot)
    }

    /// A push the phone can't place (seq jumps).
    func skipSeq(by count: Int = 2) { seq += count - 1; push() }

    var legIDs: [String] { legs.map(\.id) }

    // MARK: Internals

    private func primaryCandidate(_ hostID: String) -> CompanionGroupCallCandidate {
        .init(hostID: hostID, label: primaryLabel, providerID: "openai-realtime", providerLabel: "OpenAI (mock)", audioRecipient: "OpenAI",
              voice: "marin", voiceLabel: "Marin", activePerMinute: 0.05, requiresDataChannel: false, phoneJoinable: true)
    }

    private func update(_ id: String, _ change: (inout Leg) -> Void) {
        guard let index = legs.firstIndex(where: { $0.id == id }) else { return }
        change(&legs[index])
    }

    private func upsert(_ entry: CompanionGroupTranscriptEntry) {
        if let index = transcript.firstIndex(where: { $0.id == entry.id }) { transcript[index] = entry } else { transcript.append(entry) }
        if transcript.count > CompanionGroupCall.transcriptMaximum { transcript.removeFirst() }
        if !changed.contains(entry.id) { changed.append(entry.id) }
    }

    private func notice(_ kind: CompanionGroupCallNotice.Kind, _ legID: String) {
        guard let leg = legs.first(where: { $0.id == legID }) else { return }
        notices.append(.init(id: "n\(notices.count + 1)-\(legID)", kind: kind, participantID: legID, label: leg.candidate.label,
                             at: Date().timeIntervalSince1970 * 1000))
        if notices.count > CompanionGroupCall.noticesMaximum { notices.removeFirst() }
    }

    private func status(_ leg: Leg) -> CompanionGroupParticipantStatus {
        guard leg.phase.isReachable else { return leg.phase }
        if leg.muted { return .muted }
        if audibleID == leg.id { return .speaking }
        return addressedID == leg.id ? .listening : .waiting
    }

    private func current(delta: Bool, changedOnly: [String]? = nil) -> CompanionGroupCallSnapshot {
        let ids = changedOnly ?? changed
        return .init(callID: callID ?? "", seq: seq, state: state, endReason: endReason,
                     participants: legs.map { .init(id: $0.id, hostID: $0.candidate.hostID, label: $0.candidate.label,
                                                    providerLabel: $0.candidate.providerLabel, voiceLabel: $0.candidate.voiceLabel,
                                                    status: state == .ended ? .ended : status($0), queued: $0.queued, isPrimary: $0.primary,
                                                    hearsMic: state == .active && ($0.phase.isReachable)) },
                     addressedID: state == .active ? addressedID : nil, audibleID: state == .active ? audibleID : nil,
                     transcript: delta ? transcript.filter { ids.contains($0.id) } : transcript, transcriptDelta: delta,
                     notices: notices, remainingSeconds: state == .active ? CompanionGroupCall.defaultCapSeconds : 0,
                     pinnedID: state == .active ? pinnedID : nil,
                     relay: state == .active && relayOn && legs.filter(\.phase.isPresent).count == 2,
                     nextID: state == .active ? nextID : nil)
    }

    private func push() {
        guard let callID, let primaryHostID else { return }
        seq += 1
        let snapshot = current(delta: true)
        changed = []
        pushes.append(snapshot)
        onSnapshot?(primaryHostID, callID, snapshot)
    }

    private func end(_ reason: CompanionGroupCallEndReason) {
        guard state == .active else { return }
        state = .ended
        endReason = reason
        demoTask?.cancel(); demoTask = nil
        push()
        transcript = []
    }

    private func runDemo(legID: String) {
        demoTask?.cancel()
        demoTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            self?.join(legID)
            try? await Task.sleep(for: .milliseconds(400))
            self?.speak(legID, "Hi, Atlas here. I'm caught up on the build.", entryID: "demo-b-1")
            try? await Task.sleep(for: .milliseconds(1_200))
            self?.floorFreed()
            while !Task.isCancelled {
                try? await Task.sleep(for: CompanionGroupCall.snapshotKeepalive)
                guard let self, self.state == .active else { return }
                self.keepalive()
            }
        }
    }
}

/// `--voice-group-mock` (with `--voice-mock`): group calls on, and the mock primary above.
@MainActor enum CompanionVoiceGroupMockScenario {
    static var isRequested: Bool { ProcessInfo.processInfo.arguments.contains("--voice-group-mock") }

    static func makeTransport() -> CompanionMockGroupCallTransport {
        let transport = CompanionMockGroupCallTransport()
        transport.demo = true
        transport.oneToOneTranscript = [(true, "What is the build doing?"), (false, "The build agent is on step 3 of 5. Tests are next.")]
        return transport
    }

    static func makeController(voice: CompanionVoiceController, isEnabled: @escaping @MainActor () -> Bool) -> CompanionGroupCallController {
        CompanionGroupCallController(voice: voice, transport: makeTransport(), makePeer: { CompanionMockVoicePeer() }, isEnabled: isEnabled)
    }
}
#endif
