import Foundation
import AnnexTestSupport
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

// Group calls (Agent-Clubhouse/Clubhouse#5189): the live transport against the desktop's phone routes
// (voice-group-v1 §6), desktop PR Agent-Clubhouse/Clubhouse#5420 at 69536b98600727e4afb91511ffcc75ace64fbc49, merged to
// Clubhouse main as d4db0e597 at exactly that head (review fixes cd7018aeb). The fixtures below are unchanged from the
// first pin, 95c4b0a3d.
// Every JSON body below is copied from a desktop test or type at that SHA; each cites its file and line.
// The HTTP boundary is the voice send closure (the same one the 1:1 call uses, over the paired mTLS client), so these
// stub it rather than URLProtocol: the real client pins the host certificate and can't be pointed at a stub server.

private enum Desktop {
    static let sha = "69536b98600727e4afb91511ffcc75ace64fbc49"

    // src/main/services/annex-voice-broker.test.ts:2459 (CANDIDATE)
    static let candidate = """
    {"hostId":"peer:laptop","label":"Nova","providerId":"gpt-live","providerLabel":"GPT-Live","audioRecipient":"GPT-Live Inc.",\
    "voice":"v","voiceLabel":"V","activePerMin":0.1,"requiresDataChannel":false,"phoneJoinable":true}
    """
    // annex-voice-broker.test.ts:2478 (port.hosts)
    static let hosts = #"{"eligible":[\#(candidate)],"unavailable":[]}"#
    // annex-voice-broker.test.ts:2558 (prepare-add's 200 body)
    static func consent(upgradeOf: String?) -> String {
        #"{"id":"consent-1","participants":[\#(candidate)],"capS":1200\#(upgradeOf.map { #","upgradeOf":"\#($0)""# } ?? "")}"#
    }
    // annex-voice-broker.test.ts:2495 (add's answer)
    static func started(_ id: String) -> String {
        #"{"callId":"\#(id)","legs":[{"id":"\#(id)-1","hostId":"this-computer","adopted":true},{"id":"\#(id)-2","hostId":"peer:laptop","answerSdp":"v=0 b"}]}"#
    }
    // src/renderer/features/dispatcher/voice/group/group-media-route.test.ts:8 (a participant view)
    static func participant(_ id: String, host: String, label: String, status: String, primary: Bool, hearsMic: Bool) -> String {
        #"{"id":"\#(id)","hostId":"\#(host)","label":"\#(label)","providerLabel":"P","voiceLabel":"V","status":"\#(status)","queued":0,"primary":\#(primary),"hearsMic":\#(hearsMic)}"#
    }
    // annex-voice-broker.test.ts:2491 (the first snapshot), 2600/2611 (pushes carry transcriptDelta), 2464 (entry)
    static func snapshot(_ id: String, seq: Int, state: String = "active", participants: [String] = [], audible: String? = nil,
                         transcript: [(String, String)] = [], delta: Bool, endReason: String? = nil) -> String {
        let words = transcript.map { #"{"id":"\#($0.0)","participantId":null,"speaker":"Person","text":"\#($0.1)","final":true}"# }
        return #"{"callId":"\#(id)","seq":\#(seq),"state":"\#(state)","participants":[\#(participants.joined(separator: ","))],"addressedId":null,"# +
            #""audibleId":\#(audible.map { "\"\($0)\"" } ?? "null"),"transcript":[\#(words.joined(separator: ","))],"notices":[],"remainingS":1200"# +
            (delta ? #","transcriptDelta":true"# : "") + (endReason.map { #","endReason":"\#($0)""# } ?? "") + "}"
    }
    // annex-voice-broker.ts:1325 / src/shared/voice-broker.ts:415 (the event: {type, sessionId, snapshot})
    static func event(_ sessionID: String, _ snapshot: String) -> String {
        #"{"type":"voice.group.snapshot","sessionId":"\#(sessionID)","snapshot":\#(snapshot)}"#
    }
    // annex-voice-routes.ts:227 (the catalog) and src/shared/voice-broker.ts:473 (VoiceBrokerGroupAvailability)
    static func catalog(version: Int, enabled: Bool, reasons: String = "") -> String {
        #"{"providers":[],"availability":{"voice":{"enabled":true,"disclosureVersion":2},"group":{"version":\#(version),"enabled":\#(enabled),"# +
            #""reasons":[\#(reasons)],"label":"Nova","providerId":"gpt-live","providerLabel":"GPT-Live","audioRecipient":"GPT-Live Inc.","# +
            #""voice":"v","voiceLabel":"V","activePerMin":0.1,"requiresDataChannel":false}}}"#
    }
    // annex-voice-broker.test.ts:2633 (control's answer)
    static let controlAnswer = #"{"ok":true}"#
    // src/shared/voice-group.ts:213 GROUP_CALL_ERROR_CODES, and src/shared/voice-broker.ts:255 voiceBrokerGroupRefusalStatus
    static let groupCodes = ["off", "busy", "too_many", "unknown_host", "no_consent", "consent_changed", "bad_media", "not_active",
                             "not_paused", "not_owner", "failed", "host_offline", "group_calls_off", "voice_calls_off",
                             "voice_not_configured", "provider_needs_data_channel", "host_outdated", "not_upgradable"]
    static func status(of code: String) -> Int {
        switch code { case "not_owner": 403; case "bad_media": 400; case "unknown_host": 404; case "not_active": 410; default: 409 }
    }
    // src/shared/voice-broker.ts:166 VOICE_BROKER_REFUSAL_STATUS: the voice layer's refusals the group routes send first.
    static let voiceRefusals: [(code: String, status: Int)] = [("not_paired", 401), ("session_gone", 410), ("bad_request", 400)]
    static func refusal(_ code: String, _ message: String = "Some host text.") -> String { #"{"code":"\#(code)","message":"\#(message)"}"# }
}

private func reply(_ status: Int, _ body: String) -> AnnexHTTPResponse { .init(status: status, data: Data(body.utf8)) }
private func json(_ text: String) -> AnnexJSON { try! JSONDecoder().decode(AnnexJSON.self, from: Data(text.utf8)) }

/// The transport over a scripted send: records every request (route, pairing, body) and answers from `answer`.
@MainActor private final class Wire {
    struct Sent { let binding: CompanionVoicePairingBinding; let route: AnnexVoiceRoute; let body: AnnexJSON? }
    let pairing = CompanionVoicePairingBinding(hostID: "host-a", incarnation: UUID(), epoch: UUID())
    var sessions: Set<String> = ["s_1"]
    var enabled = true
    var capability: CompanionGroupCallCapability? = .init(version: 1, enabled: true)
    var sent: [Sent] = []
    var answer: (AnnexVoiceRoute, AnnexJSON?) throws -> AnnexHTTPResponse = { _, _ in reply(500, "") }
    var received: [(String, String, CompanionGroupCallSnapshot)] = []
    var transport: CompanionLiveGroupCallTransport!

    init() {
        transport = CompanionLiveGroupCallTransport(
            binding: { [weak self] host, session in
                guard let self else { return nil }
                return host == pairing.hostID && sessions.contains(session) ? pairing : nil
            },
            catalog: { [weak self] host in host == self?.pairing.hostID ? self?.capability : nil },
            isEnabled: { [weak self] in self?.enabled ?? false }) { [weak self] binding, route, body in
            guard let self else { throw AnnexTransportError.disconnected }
            let decoded = try body.map { try JSONDecoder().decode(AnnexJSON.self, from: $0) }
            sent.append(.init(binding: binding, route: route, body: decoded))
            return try answer(route, decoded)
        }
        transport.onSnapshot = { [weak self] host, session, snapshot in self?.received.append((host, session, snapshot)) }
    }

    /// prepare-add then add, as the desktop answers them: the group's call id is the 1:1 session's.
    func addNova() async throws -> CompanionGroupCallStarted {
        answer = { route, _ in
            switch route {
            case .groupPrepareAdd: reply(200, Desktop.consent(upgradeOf: "s_1"))
            case .groupAdd: reply(200, Desktop.started("s_1"))
            default: reply(500, "")
            }
        }
        let consent = try await transport.prepareAdd(primaryHostID: "host-a", sessionID: "s_1", hostID: "peer:laptop")
        return try await transport.add(primaryHostID: "host-a", consentID: consent.id, offerSDP: "v=0 offer")
    }
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct CompanionVoiceGroupLiveTransportTests {

    // MARK: The desktop's fixtures decode

    @Test func theDesktopsFixturesDecode() throws {
        let hosts = try CompanionVoiceGroupWire.hosts(from: reply(200, Desktop.hosts))
        #expect(hosts.unavailable.isEmpty)
        let nova = try #require(hosts.eligible.first)
        #expect(nova.hostID == "peer:laptop" && nova.label == "Nova" && nova.providerID == "gpt-live" && nova.providerLabel == "GPT-Live")
        #expect(nova.audioRecipient == "GPT-Live Inc." && nova.voiceLabel == "V" && nova.activePerMinute == 0.1)
        #expect(nova.phoneJoinable && !nova.requiresDataChannel)

        let consent = try CompanionVoiceGroupWire.consent(from: reply(200, Desktop.consent(upgradeOf: "s_1")))
        #expect(consent.id == "consent-1" && consent.capSeconds == 1200 && consent.upgradeOf == "s_1" && consent.participants == [nova])
        #expect(try CompanionVoiceGroupWire.consent(from: reply(200, Desktop.consent(upgradeOf: nil))).upgradeOf == nil)

        let started = try CompanionVoiceGroupWire.started(from: reply(200, Desktop.started("s_1")))
        #expect(started.callID == "s_1")
        #expect(started.legs.map(\.id) == ["s_1-1", "s_1-2"] && started.legs.map(\.hostID) == ["this-computer", "peer:laptop"])
        #expect(started.legs[0].adopted && started.legs[0].answerSDP == nil)
        #expect(!started.legs[1].adopted && started.legs[1].answerSDP == "v=0 b" && !started.legs[1].failed)

        try CompanionVoiceGroupWire.controlAccepted(from: reply(200, Desktop.controlAnswer))

        let people = [Desktop.participant("a", host: "a", label: "a", status: "listening", primary: true, hearsMic: true),
                      Desktop.participant("b", host: "b", label: "b", status: "muted", primary: false, hearsMic: false)]
        let event = try #require(CompanionVoiceGroupWire.snapshotEvent(payload: json(Desktop.event("s_1",
            Desktop.snapshot("s_1", seq: 1, participants: people, audible: "a", transcript: [("s_1-t0", "hello")], delta: true)))))
        #expect(event.sessionID == "s_1")
        let snapshot = event.snapshot
        #expect(snapshot.callID == "s_1" && snapshot.seq == 1 && snapshot.state == .active && snapshot.transcriptDelta)
        #expect(snapshot.participants.map(\.status) == [.listening, .muted] && snapshot.participants.map(\.hearsMic) == [true, false])
        #expect(snapshot.participants[0].isPrimary && !snapshot.participants[1].isPrimary && snapshot.audibleID == "a")
        #expect(snapshot.transcript.map(\.text) == ["hello"] && snapshot.transcript[0].participantID == nil && snapshot.transcript[0].isFinal)
        #expect(snapshot.remainingSeconds == 1200 && snapshot.addressedID == nil)
        // A pull carries the whole transcript and no transcriptDelta (annex-voice-broker.test.ts:2615).
        let pulled = try CompanionVoiceGroupWire.snapshot(from: reply(200, Desktop.snapshot("s_1", seq: 3, transcript: [("a", "x")], delta: false)))
        #expect(!pulled.transcriptDelta && pulled.seq == 3)
        // The last one, as end_all sends it (annex-voice-broker.test.ts:2507, endReason from its scripted end).
        let ended = try #require(CompanionVoiceGroupWire.snapshotEvent(payload: json(Desktop.event("s_1",
            Desktop.snapshot("s_1", seq: 4, state: "ended", delta: true, endReason: "stopped")))))
        #expect(ended.snapshot.state == .ended && ended.snapshot.endReason == .stopped)
    }

    @Test func theCatalogsGroupBlockDecides() {
        #expect(CompanionVoiceGroupWire.capability(from: reply(200, Desktop.catalog(version: 1, enabled: true))) == .init(version: 1, enabled: true))
        let off = CompanionVoiceGroupWire.capability(from: reply(200, Desktop.catalog(version: 1, enabled: false, reasons: #""group_calls_off""#)))
        #expect(off == .init(version: 1, enabled: false) && off?.allowsAdd == false)
        // A host that sent no group block (it predates group calls, or wasn't asked) has none.
        #expect(CompanionVoiceGroupWire.capability(from: reply(200, #"{"providers":[],"availability":{"voice":{"enabled":true}}}"#)) == nil)
        #expect(CompanionVoiceGroupWire.capability(from: reply(200, #"{"availability":{"group":{"version":"1","enabled":true}}}"#)) == nil)
        #expect(CompanionVoiceGroupWire.capability(from: reply(409, Desktop.refusal("not_paired"))) == nil)
    }

    // MARK: Refusals

    @Test func everyGroupRefusalMapsByCodeAtItsDesktopStatus() {
        for code in Desktop.groupCodes {
            let error = CompanionVoiceGroupWire.failure(from: reply(Desktop.status(of: code), Desktop.refusal(code)))
            #expect(error == CompanionGroupCallError(code: code), "\(code)")
            #expect(code == "failed" || error != .failed, "\(code) has its own text")
            #expect(!error.message.contains("Some host text."), "the host's text is never shown")
        }
    }

    @Test func voiceLayerRefusalsAndOlderComputersMapToFixedErrors() {
        #expect(CompanionVoiceGroupWire.failure(from: reply(409, Desktop.refusal("session_gone"))) == .notActive)
        #expect(CompanionVoiceGroupWire.failure(from: reply(409, Desktop.refusal("voice_off"))) == .voiceCallsOff)
        #expect(CompanionVoiceGroupWire.failure(from: reply(409, Desktop.refusal("key_missing"))) == .voiceNotConfigured)
        for code in ["not_paired", "bad_request", "rate_limited", "dispatcher_off", "a_future_code"] {
            #expect(CompanionVoiceGroupWire.failure(from: reply(409, Desktop.refusal(code))) == .failed, "\(code)")
        }
        // annex-server.ts:3352, the server's unknown-route answer: a computer without the group routes.
        #expect(CompanionVoiceGroupWire.failure(from: reply(404, #"{"error":"not_found"}"#)) == .hostOutdated)
        #expect(CompanionVoiceGroupWire.failure(from: reply(409, #"{"error":"not_found"}"#)) == .failed)
        for status in [404, 405, 501] { #expect(CompanionVoiceGroupWire.failure(from: reply(status, "")) == .hostOutdated) }
        for status in [400, 409, 500, 503] { #expect(CompanionVoiceGroupWire.failure(from: reply(status, "")) == .failed) }
        #expect(CompanionVoiceGroupWire.failure(from: AnnexTransportError.unsupportedCapability("voice")) == .hostOutdated)
        #expect(CompanionVoiceGroupWire.failure(from: AnnexTransportError.disconnected) == .failed)
    }

    @Test func malformedAnswersFailClosed() {
        #expect(throws: CompanionGroupCallError.failed) { try CompanionVoiceGroupWire.hosts(from: reply(200, "not json")) }
        #expect(throws: CompanionGroupCallError.failed) { try CompanionVoiceGroupWire.hosts(from: reply(200, #"{"eligible":[]}"#)) }
        // A consent with a participant that can't be read could hide where audio goes: refused whole.
        #expect(throws: CompanionGroupCallError.failed) {
            try CompanionVoiceGroupWire.consent(from: reply(200, #"{"id":"consent-1","participants":[{"hostId":"x"}],"capS":1200}"#))
        }
        #expect(throws: CompanionGroupCallError.failed) {
            try CompanionVoiceGroupWire.started(from: reply(200, #"{"callId":"c","legs":[{"id":"bad id/with slash","hostId":"h"}]}"#))
        }
        // A snapshot with an unreadable participant is dropped (it could be one the mic must not reach).
        let bad = Desktop.snapshot("s_1", seq: 2, participants: [#"{"id":"b"}"#], delta: true)
        #expect(CompanionVoiceGroupWire.snapshotEvent(payload: json(Desktop.event("s_1", bad))) == nil)
        #expect(throws: CompanionGroupCallError.failed) { try CompanionVoiceGroupWire.snapshot(from: reply(200, bad)) }
        // A non-SDP answer isn't used as one.
        let started = try? CompanionVoiceGroupWire.started(from: reply(200,
            #"{"callId":"c","legs":[{"id":"c-2","hostId":"h","answerSdp":"<html>"}]}"#))
        #expect(started?.legs.first?.answerSDP == nil)
    }

    // MARK: Routes and bodies

    @Test func eachRouteSendsTheContractsRequestOverTheSessionsPairing() async throws {
        let w = Wire()
        w.answer = { _, _ in reply(200, Desktop.hosts) }
        _ = try await w.transport.hosts(primaryHostID: "host-a", sessionID: "s_1")
        _ = try await w.addNova()
        w.answer = { route, _ in
            if case .groupSnapshot = route { return reply(200, Desktop.snapshot("s_1", seq: 1, delta: false)) }
            return reply(200, Desktop.controlAnswer)
        }
        _ = try await w.transport.snapshot(primaryHostID: "host-a", callID: "s_1")
        try await w.transport.control(primaryHostID: "host-a", callID: "s_1", .mute(legID: "s_1-2"))
        try await w.transport.control(primaryHostID: "host-a", callID: "s_1", .endAll)

        #expect(w.sent.map(\.route) == [.groupHosts(sessionID: "s_1"), .groupPrepareAdd, .groupAdd, .groupSnapshot(callID: "s_1"),
                                        .groupControl(callID: "s_1"), .groupControl(callID: "s_1")])
        #expect(w.sent.allSatisfy { $0.binding == w.pairing })
        #expect(w.sent.map(\.body) == [
            nil,
            json(#"{"sessionId":"s_1","hostId":"peer:laptop"}"#),
            json(#"{"consentId":"consent-1","offerSdp":"v=0 offer"}"#),
            nil,
            json(#"{"action":"mute","legId":"s_1-2"}"#),
            json(#"{"action":"end_all"}"#),   // no legId: the desktop refuses end_all with one (annex-voice-broker.test.ts:2632)
        ])
    }

    @Test func everyControlEncodesAsTheDesktopParsesIt() {
        let cases: [(CompanionGroupCallControl, String)] = [
            (.address(legID: "l"), #"{"action":"address","legId":"l"}"#), (.mute(legID: "l"), #"{"action":"mute","legId":"l"}"#),
            (.unmute(legID: "l"), #"{"action":"unmute","legId":"l"}"#), (.interrupt, #"{"action":"interrupt"}"#),
            (.drained(legID: "l"), #"{"action":"drained","legId":"l"}"#), (.mediaLost(legID: "l"), #"{"action":"media_lost","legId":"l"}"#),
            (.endLeg(legID: "l"), #"{"action":"end_leg","legId":"l"}"#), (.endAll, #"{"action":"end_all"}"#),
        ]
        for (control, expected) in cases {
            #expect(json(String(decoding: CompanionVoiceGroupWire.controlBody(control), as: UTF8.self)) == json(expected))
        }
    }

    @Test func aRefusalFromARouteIsThrownAsItsFixedError() async {
        let w = Wire()
        w.answer = { _, _ in reply(404, Desktop.refusal("unknown_host", "That Dispatcher is not available for a group call.")) }
        await #expect(throws: CompanionGroupCallError.unknownHost) {
            _ = try await w.transport.prepareAdd(primaryHostID: "host-a", sessionID: "s_1", hostID: "peer:elsewhere")
        }
        w.answer = { _, _ in throw AnnexTransportError.disconnected }
        await #expect(throws: CompanionGroupCallError.failed) { _ = try await w.transport.hosts(primaryHostID: "host-a", sessionID: "s_1") }
    }

    // MARK: Gating

    @Test func nothingIsOfferedOrSentWithoutTheSwitchAndAnEnabledCatalog() async {
        let w = Wire()
        #expect(w.transport.capability(hostID: "host-a") == .init(version: 1, enabled: true))
        for (enabled, capability) in [(false, CompanionGroupCallCapability(version: 1, enabled: true)), (true, .init(version: 1, enabled: false)),
                                      (true, .init(version: 0, enabled: true)), (true, nil)] as [(Bool, CompanionGroupCallCapability?)] {
            w.enabled = enabled; w.capability = capability
            #expect(w.transport.capability(hostID: "host-a") == nil)
            await #expect(throws: CompanionGroupCallError.off) { _ = try await w.transport.hosts(primaryHostID: "host-a", sessionID: "s_1") }
            await #expect(throws: CompanionGroupCallError.off) {
                _ = try await w.transport.prepareAdd(primaryHostID: "host-a", sessionID: "s_1", hostID: "peer:laptop")
            }
        }
        #expect(w.sent.isEmpty)
        #expect(w.transport.capability(hostID: "host-b") == nil, "another host's catalog doesn't count")
    }

    @Test func aSessionThisPhoneDidntStartOrWhosePairingWasReplacedSendsNothing() async {
        let w = Wire()
        await #expect(throws: CompanionGroupCallError.notActive) { _ = try await w.transport.hosts(primaryHostID: "host-a", sessionID: "s_other") }
        // Another host: no catalog of its own, so nothing is admitted there.
        await #expect(throws: CompanionGroupCallError.off) { _ = try await w.transport.hosts(primaryHostID: "host-b", sessionID: "s_1") }
        // The pairing was replaced: the session is no longer bound to a current one.
        w.sessions = []
        await #expect(throws: CompanionGroupCallError.notActive) { _ = try await w.transport.hosts(primaryHostID: "host-a", sessionID: "s_1") }
        #expect(w.sent.isEmpty)
    }

    @Test func aConsentIsUsedOnceAndOnlyIfThisTransportListedIt() async throws {
        let w = Wire()
        await #expect(throws: CompanionGroupCallError.noConsent) {
            _ = try await w.transport.add(primaryHostID: "host-a", consentID: "consent-1", offerSDP: "v=0 o")
        }
        #expect(w.sent.isEmpty)
        _ = try await w.addNova()
        await #expect(throws: CompanionGroupCallError.noConsent) {
            _ = try await w.transport.add(primaryHostID: "host-a", consentID: "consent-1", offerSDP: "v=0 o")
        }
        #expect(w.sent.filter { $0.route == .groupAdd }.count == 1)
        // A refused Add uses it up too.
        w.answer = { route, _ in route == .groupPrepareAdd ? reply(200, Desktop.consent(upgradeOf: "s_1")) : reply(409, Desktop.refusal("host_offline")) }
        let consent = try await w.transport.prepareAdd(primaryHostID: "host-a", sessionID: "s_1", hostID: "peer:laptop")
        await #expect(throws: CompanionGroupCallError.hostOffline) { _ = try await w.transport.add(primaryHostID: "host-a", consentID: consent.id, offerSDP: "v=0") }
        await #expect(throws: CompanionGroupCallError.noConsent) { _ = try await w.transport.add(primaryHostID: "host-a", consentID: consent.id, offerSDP: "v=0") }
    }

    @Test func aStartedGroupCanAlwaysBeResyncedAndEnded() async throws {
        let w = Wire()
        _ = try await w.addNova()
        w.enabled = false; w.capability = nil
        w.answer = { route, _ in
            if case .groupSnapshot = route { return reply(200, Desktop.snapshot("s_1", seq: 2, delta: false)) }
            return reply(200, Desktop.controlAnswer)
        }
        #expect(try await w.transport.snapshot(primaryHostID: "host-a", callID: "s_1").seq == 2)
        try await w.transport.control(primaryHostID: "host-a", callID: "s_1", .endAll)
        // The group has ended: the desktop answers not_active 410 (voiceBrokerGroupRefusalStatus).
        w.answer = { _, _ in reply(410, Desktop.refusal("not_active")) }
        await #expect(throws: CompanionGroupCallError.notActive) { _ = try await w.transport.snapshot(primaryHostID: "host-a", callID: "s_1") }
        // A call this phone never learned of has no pairing to go over.
        await #expect(throws: CompanionGroupCallError.notActive) { _ = try await w.transport.snapshot(primaryHostID: "host-a", callID: "s_9") }
        #expect(w.sent.filter { $0.route == .groupSnapshot(callID: "s_9") }.isEmpty)
    }

    // MARK: Events

    @Test func snapshotEventsReachTheControllerAndNameTheCallsSession() async throws {
        let w = Wire()
        w.transport.receive(hostID: "host-a", payload: json(Desktop.event("s_1", Desktop.snapshot("g_7", seq: 1, delta: true))))
        #expect(w.received.count == 1 && w.received[0].0 == "host-a" && w.received[0].1 == "s_1" && w.received[0].2.callID == "g_7")
        // The event named the session: its call can be pulled over that session's pairing.
        w.answer = { _, _ in reply(200, Desktop.snapshot("g_7", seq: 2, delta: false)) }
        #expect(try await w.transport.snapshot(primaryHostID: "host-a", callID: "g_7").seq == 2)
        // Not for a session this phone started: passed on (the controller ignores it) but it names no pairing.
        w.transport.receive(hostID: "host-a", payload: json(Desktop.event("s_x", Desktop.snapshot("g_8", seq: 1, delta: true))))
        await #expect(throws: CompanionGroupCallError.notActive) { _ = try await w.transport.snapshot(primaryHostID: "host-a", callID: "g_8") }
        // Unreadable payloads are dropped.
        w.transport.receive(hostID: "host-a", payload: json(#"{"type":"voice.group.snapshot","sessionId":"s_1"}"#))
        w.transport.receive(hostID: "host-a", payload: json(#"{"type":"voice.group.snapshot","sessionId":"bad id","snapshot":{}}"#))
        #expect(w.received.count == 2)
    }

    @Test func onlyTheGroupSnapshotEventIsRoutedToTheGroup() {
        #expect(CompanionVoiceGroupWire.isSnapshotEvent("voice.group.snapshot"))
        for other in ["voice.ended", "voice.transcript", "voice.group", "voice.group.snapshots", "group.snapshot.extra"] {
            #expect(!CompanionVoiceGroupWire.isSnapshotEvent(other), "\(other)")
        }
    }

    // MARK: End to end: the controller over the live transport against a scripted desktop

    @Test func theControllerAddsOrdersPushesAndPullsOverTheLiveTransport() async throws {
        let voiceBroker = CompanionMockVoiceBroker()
        let clock = AnnexManualClock(origin: Date(timeIntervalSince1970: 1_800_000_000))
        let voice = CompanionVoiceController(
            broker: voiceBroker, makePeer: { CompanionMockVoicePeer() }, audio: CompanionMockVoiceAudio(), pathMonitor: CompanionMockVoicePath(),
            disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion), clock: clock.clock)
        let pairing = CompanionVoicePairingBinding(hostID: "host-a", incarnation: UUID(), epoch: UUID())
        var sent: [(AnnexVoiceRoute, AnnexJSON?)] = []
        var session = ""
        var current = ""
        var answer: (AnnexVoiceRoute) -> AnnexHTTPResponse = { _ in reply(500, "") }
        let transport = CompanionLiveGroupCallTransport(
            binding: { host, id in host == "host-a" && id == session ? pairing : nil },
            catalog: { _ in .init(version: 1, enabled: true) }, isEnabled: { true }) { _, route, body in
            sent.append((route, try body.map { try JSONDecoder().decode(AnnexJSON.self, from: $0) }))
            return answer(route)
        }
        var peers: [CompanionMockVoicePeer] = []
        let group = CompanionGroupCallController(voice: voice, transport: transport,
                                                 makePeer: { let p = CompanionMockVoicePeer(); peers.append(p); return p },
                                                 clock: clock.clock, isEnabled: { true })
        defer { group.shutdown(); voice.shutdown() }
        func push(_ snapshot: String) { transport.receive(hostID: "host-a", payload: json(Desktop.event(session, snapshot))) }

        try await groupStep("start scripted 1:1 voice") {
            await voice.start(hostID: "host-a", hostName: "Studio Mac", targetName: "Navi")
        }
        session = try #require(voice.sessionID)
        #expect(group.showsAdd)
        let people = [Desktop.participant("\(session)-1", host: "this-computer", label: "Navi", status: "listening", primary: true, hearsMic: true),
                      Desktop.participant("\(session)-2", host: "peer:laptop", label: "Nova", status: "listening", primary: false, hearsMic: true)]
        answer = { route in
            switch route {
            case .groupHosts: return reply(200, Desktop.hosts)
            case .groupPrepareAdd: return reply(200, Desktop.consent(upgradeOf: session))
            case .groupAdd: return reply(200, Desktop.started(session))
            case .groupSnapshot: return reply(200, current)
            default: return reply(200, Desktop.controlAnswer)
            }
        }
        try await group.beginTestAdd()
        group.select("peer:laptop")
        try await group.reviewTestAdd()
        guard case .confirming(let consent) = group.sheet else { Issue.record("no consent sheet"); return }
        #expect(consent.upgradeOf == session)
        try await group.confirmTestAdd(consent)
        try await waitForGroup("initial empty snapshot request") { sent.contains { if case .groupSnapshot = $0.0 { true } else { false } } }
        // The desktop pushes the first snapshot (seq 1, a delta).
        current = Desktop.snapshot(session, seq: 1, participants: people, transcript: [("\(session)-t0", "hello")], delta: false)
        push(Desktop.snapshot(session, seq: 1, participants: people, transcript: [("\(session)-t0", "hello")], delta: true))
        try await waitForGroup("first delta triggers full snapshot") { group.snapshot?.seq == 1 }
        #expect(group.snapshot?.seq == 1 && group.snapshot?.participants.count == 2)
        #expect(sent.map(\.0).prefix(3) == [.groupHosts(sessionID: session), .groupPrepareAdd, .groupAdd])

        // A delta adds an entry; a keepalive (same seq, empty transcript) keeps it.
        push(Desktop.snapshot(session, seq: 2, participants: people, transcript: [("g1", "nova, check")], delta: true))
        push(Desktop.snapshot(session, seq: 2, participants: people, delta: true))
        #expect(group.snapshot?.seq == 2)
        #expect(group.transcriptRows.compactMap { if case .entry(let e) = $0 { e.text } else { nil } }.suffix(2) == ["hello", "nova, check"])
        let pullsBefore = sent.filter { if case .groupSnapshot = $0.0 { true } else { false } }.count

        // A gap (seq 2 → 5) pulls the whole snapshot over the session's pairing.
        current = Desktop.snapshot(session, seq: 5, participants: people,
                                   transcript: [("\(session)-t0", "hello"), ("g1", "nova, check the calendar")], delta: false)
        push(Desktop.snapshot(session, seq: 5, participants: people, transcript: [("g1", "nova, check the calendar")], delta: true))
        try await waitForGroup("gap resync to sequence 5") { group.snapshot?.seq == 5 }
        let pulls = sent.filter { if case .groupSnapshot = $0.0 { true } else { false } }.count
        #expect(pulls == pullsBefore + 1)
        #expect(group.snapshot?.seq == 5)
        // An older push after that is ignored.
        push(Desktop.snapshot(session, seq: 4, state: "ended", participants: people, delta: true))
        #expect(group.snapshot?.seq == 5 && group.snapshot?.state == .active)

        // Controls go over the route in the desktop's shape.
        group.address("\(session)-2")
        try await waitForGroup("live address control") { !group.isSendingControlForTesting }
        let control = try #require(sent.last)
        #expect(control.0 == .groupControl(callID: session) && control.1 == json(#"{"action":"address","legId":"\#(session)-2"}"#))
    }
}

private extension LiveServiceHarness {
    static func startGroupStream(prepare: @escaping (CompanionLiveService) -> Void) async throws -> LiveServiceHarness {
        let harness = try await groupStep("register group event stream") {
            let harness = try await Self.start(waitForConnection: false, prepare: prepare)
            if Task.isCancelled { harness.stop(); throw CancellationError() }
            return harness
        }
        do {
            try await waitForGroup("group stream connection") { harness.host?.connection == .connected }
            return harness
        } catch {
            harness.stop()
            throw error
        }
    }

    func emitGroupEvent(_ envelope: AnnexEnvelope) async throws {
        try await groupStep("emit \(envelope.type) seq \(envelope.seq ?? -1)") {
            await self.transport.emit(.message(envelope))
        }
    }
}

/// The paired event stream hands live `voice.group.snapshot` frames (and only those) to the group transport.
@Suite @MainActor struct CompanionVoiceGroupEventStreamTests {
    @Test func liveGroupSnapshotsGoToTheGroupAndReplaysDont() async throws {
        var group: [(String, AnnexJSON)] = []
        var voice: [CompanionVoiceEvent] = []
        let harness = try await LiveServiceHarness.startGroupStream(prepare: { service in
            service.onVoiceGroupSnapshot = { host, payload in group.append((host, payload)) }
            service.onVoiceEvent = { _, event in voice.append(event) }
        })
        defer { harness.stop() }
        let payload = json(Desktop.event("s_1", Desktop.snapshot("s_1", seq: 1, delta: true)))
        try await harness.emitGroupEvent(.init(type: "voice.group.snapshot", payload: payload, seq: 201, replayed: true))
        try await harness.emitGroupEvent(.init(type: "voice.group.snapshot", payload: payload, seq: 202))
        try await harness.emitGroupEvent(.init(type: "voice.ended", payload: json(#"{"type":"voice.ended","sessionId":"s_1","reason":"hangup"}"#), seq: 203))
        try await waitForGroup("voice.ended after replay and live group snapshot") { !voice.isEmpty }
        #expect(group.count == 1 && group.first?.0 == LiveServiceHarness.hostID && group.first?.1 == payload)
        #expect(voice.count == 1, "the group snapshot is not also a 1:1 voice event")
    }
}

/// The catalog's group block is kept per pairing: only an answer replaces it, and a new pairing forgets it.
@Suite @MainActor struct CompanionVoiceGroupCatalogTests {
    @Test func theGroupCapabilityFollowsTheCatalogAndThePairing() async throws {
        var pairing = CompanionVoicePairingBinding(hostID: "host-a", incarnation: UUID(), epoch: UUID())
        var next: Result<AnnexHTTPResponse, Error> = .success(reply(200, Desktop.catalog(version: 1, enabled: true)))
        let availability = CompanionVoiceAvailability(binding: { _ in pairing }, fetch: { _ in try next.get() }, log: { _ in })
        func refresh(_ step: String) async throws {
            let task = try #require(availability.refresh(hostID: "host-a", enabledLocally: true, force: true))
            defer { task.cancel() }
            try await groupStep(step) { await task.value }
        }
        #expect(availability.groupCapability(hostID: "host-a") == nil)
        try await refresh("initial group catalog")
        #expect(availability.groupCapability(hostID: "host-a") == .init(version: 1, enabled: true))
        // A failed request keeps what was read.
        next = .failure(AnnexTransportError.disconnected)
        try await refresh("failed catalog fetch")
        #expect(availability.groupCapability(hostID: "host-a") == .init(version: 1, enabled: true))
        // An answer without the block (an older computer) clears it.
        next = .success(reply(200, #"{"providers":[],"availability":{"voice":{"enabled":true,"disclosureVersion":2}}}"#))
        try await refresh("catalog without group capability")
        #expect(availability.groupCapability(hostID: "host-a") == nil)
        next = .success(reply(200, Desktop.catalog(version: 1, enabled: false, reasons: #""group_calls_off""#)))
        try await refresh("disabled group catalog")
        #expect(availability.groupCapability(hostID: "host-a") == .init(version: 1, enabled: false))
        // A replaced pairing: what the old one said no longer counts.
        next = .success(reply(200, Desktop.catalog(version: 1, enabled: true)))
        try await refresh("catalog before pairing replacement")
        pairing = .init(hostID: "host-a", incarnation: UUID(), epoch: UUID())
        #expect(availability.groupCapability(hostID: "host-a") == nil)
    }
}

// MARK: Review round 1 (go-review-group-live on 50f712c9a): ownership, disclosure, unknown status; desktop #5420 changes

/// Two hosts on one transport, each with its own pairing; `sessions` says which sessions each host has.
@MainActor private final class TwoHosts {
    var pairings: [String: CompanionVoicePairingBinding] = [
        "host-a": .init(hostID: "host-a", incarnation: UUID(), epoch: UUID()),
        "host-b": .init(hostID: "host-b", incarnation: UUID(), epoch: UUID()),
    ]
    var sessions: [String: Set<String>] = ["host-a": ["s_1"], "host-b": ["s_1", "s_other"]]
    var sent: [(host: String, route: AnnexVoiceRoute)] = []
    var transport: CompanionLiveGroupCallTransport!

    init() {
        transport = CompanionLiveGroupCallTransport(
            binding: { [weak self] host, session in self?.sessions[host]?.contains(session) == true ? self?.pairings[host] : nil },
            catalog: { _ in .init(version: 1, enabled: true) }, isEnabled: { true }) { [weak self] binding, route, _ in
            guard let self else { throw AnnexTransportError.disconnected }
            sent.append((binding.hostID, route))
            switch route {
            case .groupPrepareAdd: return reply(200, Desktop.consent(upgradeOf: "s_1"))
            case .groupAdd: return reply(200, Desktop.started("s_1"))
            case .groupSnapshot: return reply(200, Desktop.snapshot("s_1", seq: 1, delta: false))
            default: return reply(200, Desktop.controlAnswer)
            }
        }
    }
    func sent(to host: String, _ route: AnnexVoiceRoute) -> Bool { sent.contains { $0.host == host && $0.route == route } }
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct CompanionVoiceGroupOwnershipTests {
    @Test func aConsentIsUsedOnlyOnTheHostThatListedIt() async throws {
        let h = TwoHosts()
        let consent = try await h.transport.prepareAdd(primaryHostID: "host-a", sessionID: "s_1", hostID: "peer:laptop")
        await #expect(throws: CompanionGroupCallError.noConsent) {
            _ = try await h.transport.add(primaryHostID: "host-b", consentID: consent.id, offerSDP: "v=0 fixture")
        }
        #expect(!h.sent(to: "host-b", .groupAdd), "A's consent and offer never go to B")
        // And it was used up: it can't then be used on A either.
        await #expect(throws: CompanionGroupCallError.noConsent) {
            _ = try await h.transport.add(primaryHostID: "host-a", consentID: consent.id, offerSDP: "v=0 fixture")
        }
        #expect(!h.sent(to: "host-a", .groupAdd))
    }

    @Test func aCallIsPulledAndControlledOnlyOnItsHost() async throws {
        let h = TwoHosts()
        let consent = try await h.transport.prepareAdd(primaryHostID: "host-a", sessionID: "s_1", hostID: "peer:laptop")
        _ = try await h.transport.add(primaryHostID: "host-a", consentID: consent.id, offerSDP: "v=0 fixture")
        await #expect(throws: CompanionGroupCallError.notActive) { try await h.transport.control(primaryHostID: "host-b", callID: "s_1", .endAll) }
        await #expect(throws: CompanionGroupCallError.notActive) { _ = try await h.transport.snapshot(primaryHostID: "host-b", callID: "s_1") }
        #expect(!h.sent(to: "host-b", .groupControl(callID: "s_1")) && !h.sent(to: "host-b", .groupSnapshot(callID: "s_1")))
        try await h.transport.control(primaryHostID: "host-a", callID: "s_1", .endAll)
        #expect(h.sent(to: "host-a", .groupControl(callID: "s_1")))
    }

    @Test func anotherHostsPushNeverReplacesACallsRecord() async throws {
        let h = TwoHosts()
        let consent = try await h.transport.prepareAdd(primaryHostID: "host-a", sessionID: "s_1", hostID: "peer:laptop")
        _ = try await h.transport.add(primaryHostID: "host-a", consentID: consent.id, offerSDP: "v=0 fixture")
        // B pushes a snapshot naming A's call id, for one of B's own sessions.
        h.transport.receive(hostID: "host-b", payload: json(Desktop.event("s_other", Desktop.snapshot("s_1", seq: 999, delta: true))))
        try await h.transport.control(primaryHostID: "host-a", callID: "s_1", .endAll)
        #expect(h.sent.last?.host == "host-a" && h.sent.last?.route == .groupControl(callID: "s_1"))
        // B's push recorded B's call under B only: it goes to B, never to A.
        try await h.transport.control(primaryHostID: "host-b", callID: "s_1", .endAll)
        #expect(h.sent.last?.host == "host-b")
    }

    @Test func anotherSessionsPushOnTheSameHostNeverReplacesACurrentCall() async throws {
        let h = TwoHosts()
        h.sessions["host-a"] = ["s_1", "s_2"]
        let consent = try await h.transport.prepareAdd(primaryHostID: "host-a", sessionID: "s_1", hostID: "peer:laptop")
        _ = try await h.transport.add(primaryHostID: "host-a", consentID: consent.id, offerSDP: "v=0 fixture")
        h.transport.receive(hostID: "host-a", payload: json(Desktop.event("s_2", Desktop.snapshot("s_1", seq: 2, delta: true))))
        // s_1's record stands: dropping s_1 (not s_2) makes the call unreachable.
        h.sessions["host-a"] = ["s_2"]
        await #expect(throws: CompanionGroupCallError.notActive) { try await h.transport.control(primaryHostID: "host-a", callID: "s_1", .endAll) }
    }

    /// The real broker: a re-pair, then a new session on the new pairing that reuses the session id.
    @Test func aConsentFromBeforeARepairIsNeverSentOnTheNewPairing() async throws {
        var current = CompanionVoicePairingBinding(hostID: "host-a", incarnation: UUID(), epoch: UUID())
        let initial = current
        let broker = CompanionLiveVoiceBroker(binding: { host in host == current.hostID ? current : nil }) { _, _, _ in
            reply(200, #"{"sessionId":"s_1","answerSdp":"v=0 fixture"}"#)
        }
        _ = try await broker.start(hostID: initial.hostID, .init(offerSDP: "v=0 fixture", clientSessionID: "client-1", disclosureVersion: 2, resumeOf: nil))
        var sent: [(CompanionVoicePairingBinding, AnnexVoiceRoute)] = []
        let transport = CompanionLiveGroupCallTransport(binding: { host, session in broker.pairing(hostID: host, sessionID: session) },
                                                        catalog: { _ in .init(version: 1, enabled: true) }, isEnabled: { true }) { binding, route, _ in
            // LiveService refuses a pairing that is no longer current, too.
            guard binding == current else { throw AnnexTransportError.credentialMissing }
            sent.append((binding, route))
            return route == .groupPrepareAdd ? reply(200, Desktop.consent(upgradeOf: "s_1")) : reply(200, Desktop.started("s_1"))
        }
        let consent = try await transport.prepareAdd(primaryHostID: initial.hostID, sessionID: "s_1", hostID: "peer:laptop")
        current = .init(hostID: initial.hostID, incarnation: UUID(), epoch: UUID())
        _ = try await broker.start(hostID: initial.hostID, .init(offerSDP: "v=0 fixture", clientSessionID: "client-2", disclosureVersion: 2, resumeOf: nil))
        #expect(broker.pairing(hostID: "host-a", sessionID: "s_1") == current, "the id now names the new pairing's session")
        await #expect(throws: CompanionGroupCallError.noConsent) {
            _ = try await transport.add(primaryHostID: initial.hostID, consentID: consent.id, offerSDP: "v=0 fixture")
        }
        #expect(!sent.contains { $0.1 == .groupAdd }, "a pre-repair consent is never sent")
    }

    @Test func aCallFromBeforeARepairIsNeverControlledOnTheNewPairing() async throws {
        let h = TwoHosts()
        let consent = try await h.transport.prepareAdd(primaryHostID: "host-a", sessionID: "s_1", hostID: "peer:laptop")
        _ = try await h.transport.add(primaryHostID: "host-a", consentID: consent.id, offerSDP: "v=0 fixture")
        let before = h.sent.count
        h.pairings["host-a"] = .init(hostID: "host-a", incarnation: UUID(), epoch: UUID())
        await #expect(throws: CompanionGroupCallError.notActive) { try await h.transport.control(primaryHostID: "host-a", callID: "s_1", .endAll) }
        await #expect(throws: CompanionGroupCallError.notActive) { _ = try await h.transport.snapshot(primaryHostID: "host-a", callID: "s_1") }
        #expect(h.sent.count == before)
        // A push for the same call on the new pairing's session names it afresh, on the new pairing.
        h.transport.receive(hostID: "host-a", payload: json(Desktop.event("s_1", Desktop.snapshot("s_1", seq: 1, delta: true))))
        try await h.transport.control(primaryHostID: "host-a", callID: "s_1", .endAll)
        #expect(h.sent.count == before + 1)
    }

    // MARK: Disclosure

    @Test func aConsentWithoutTheFullDisclosureFailsClosed() throws {
        func consent(_ edit: (inout [String: AnnexJSON]) -> Void) -> AnnexHTTPResponse {
            guard case .object(var candidate) = json(Desktop.candidate) else { fatalError() }
            edit(&candidate)
            let body: AnnexJSON = .object(["id": .string("consent-1"), "participants": .array([.object(candidate)]), "capS": .integer(1200)])
            return .init(status: 200, data: try! JSONEncoder().encode(body))
        }
        _ = try CompanionVoiceGroupWire.consent(from: consent { _ in })
        for field in ["providerId", "providerLabel", "audioRecipient", "voice", "voiceLabel"] {
            for (label, value) in [("missing", nil), ("number", AnnexJSON.integer(1)), ("null", .null), ("empty", .string("")),
                                   ("blank", .string("  \n\t ")), ("control-only", .string("\u{0007}\u{0001}"))] as [(String, AnnexJSON?)] {
                #expect(throws: CompanionGroupCallError.failed, "\(field) \(label)") {
                    try CompanionVoiceGroupWire.consent(from: consent { $0[field] = value })
                }
            }
        }
        // The reviewer's minimal consent: no provider or audio recipient at all.
        let incomplete = #"{"id":"c","participants":[{"hostId":"peer:laptop","label":"Nova","phoneJoinable":true,"requiresDataChannel":false}],"capS":1200}"#
        #expect(throws: CompanionGroupCallError.failed) { try CompanionVoiceGroupWire.consent(from: reply(200, incomplete)) }
        // A hosts listing drops an undisclosed candidate rather than offering it.
        guard case .object(var bare) = json(Desktop.candidate) else { return }
        bare["audioRecipient"] = nil
        let hosts = try CompanionVoiceGroupWire.hosts(from: .init(status: 200, data: try JSONEncoder().encode(
            AnnexJSON.object(["eligible": .array([.object(bare), json(Desktop.candidate)]), "unavailable": .array([])]))))
        #expect(hosts.eligible.map(\.hostID) == ["peer:laptop"] && hosts.eligible.count == 1)
    }

    // MARK: Unknown status

    @Test func anUnknownStatusIsAPresentClosedLegAndAMalformedOneIsRejected() throws {
        func raw(_ status: String?) -> String {
            let primary = Desktop.participant("a", host: "this-computer", label: "Navi", status: "listening", primary: true, hearsMic: true)
                .replacingOccurrences(of: #""status":"listening","#, with: status.map { #""status":\#($0),"# } ?? "")
            let added = Desktop.participant("b", host: "peer:laptop", label: "Nova", status: "listening", primary: false, hearsMic: true)
            return Desktop.snapshot("s_1", seq: 1, participants: [primary, added], audible: "a", delta: false)
        }
        // An unknown string: kept, with its id, host and primary flag, as `.unknown`; closed whatever hearsMic or audibleId say.
        for status in [#""not-a-status""#, #""__unknown__""#, #""""#] {
            let snapshot = try #require(CompanionVoiceGroupWire.snapshot(json(raw(status))), "\(status)")
            let leg = try #require(snapshot.participants.first)
            #expect(leg.id == "a" && leg.hostID == "this-computer" && leg.isPrimary && leg.status == .unknown && leg.hearsMic == true)
            #expect(leg.status.isPresent && !leg.status.isReachable)
            #expect(CompanionGroupLegRoute.routes(snapshot, personMuted: false)["a"] == .closed)
            #expect(CompanionGroupLegRoute.routes(snapshot, personMuted: false)["b"] == .init(sendMicrophone: true, play: false))
        }
        // Missing, null or not a string: malformed. The snapshot is rejected, and as a push never handed on.
        for status in ["1", "null", "true", #"{"s":"listening"}"#, nil] as [String?] {
            #expect(CompanionVoiceGroupWire.snapshot(json(raw(status))) == nil, "\(status ?? "missing")")
            let w = Wire()
            w.transport.receive(hostID: "host-a", payload: json(Desktop.event("s_1", raw(status))))
            #expect(w.received.isEmpty)
        }
    }

    // MARK: Desktop #5420 §6: the voice layer's refusals come first

    @Test func theVoiceRefusalsTheGroupRoutesSendMapToFixedErrors() async throws {
        // annex-voice-broker.test.ts:2537-2539 (hosts: another phone → session_gone, a re-paired phone → not_paired,
        // an extra key → bad_request), 2731 (another phone's control → session_gone; not_owner is never sent).
        let expected: [String: CompanionGroupCallError] = ["not_paired": .failed, "session_gone": .notActive, "bad_request": .failed]
        for (code, status) in Desktop.voiceRefusals {
            let response = reply(status, Desktop.refusal(code, "That voice session is no longer on."))
            #expect(CompanionVoiceGroupWire.failure(from: response) == expected[code], "\(code) \(status)")
            let w = Wire()
            _ = try await w.addNova()
            w.answer = { _, _ in response }
            await #expect(throws: expected[code]!) { try await w.transport.control(primaryHostID: "host-a", callID: "s_1", .endAll) }
            await #expect(throws: expected[code]!) { _ = try await w.transport.hosts(primaryHostID: "host-a", sessionID: "s_1") }
        }
    }

    // MARK: Desktop #5420: an upgrade's cap is the call's time left

    @Test func anUpgradesCapIsTheTimeLeftOnTheCall() throws {
        let body = Desktop.consent(upgradeOf: "s_1").replacingOccurrences(of: #""capS":1200"#, with: #""capS":1387"#)
        let consent = try CompanionVoiceGroupWire.consent(from: reply(200, body))
        #expect(consent.capSeconds == 1387 && consent.upgradeOf == "s_1")
        #expect(CompanionGroupCall.capText(consent.capSeconds) == "23 min 7 s")
        #expect(CompanionGroupCall.capText(0) == "0 min" && CompanionGroupCall.capText(-5) == "0 min", "never a negative time")
        let snapshot = try CompanionVoiceGroupWire.snapshot(from: reply(200, Desktop.snapshot("s_1", seq: 1, delta: false)
            .replacingOccurrences(of: #""remainingS":1200"#, with: #""remainingS":1387"#)))
        #expect(snapshot.remainingSeconds == 1387)
    }
}

/// The controller over the live transport against a scripted desktop, added and live.
@MainActor private final class LiveGroup {
    let clock = AnnexManualClock(origin: Date(timeIntervalSince1970: 1_800_000_000))
    let voice: CompanionVoiceController
    var group: CompanionGroupCallController!
    var transport: CompanionLiveGroupCallTransport!
    let pairing = CompanionVoicePairingBinding(hostID: "host-a", incarnation: UUID(), epoch: UUID())
    var sent: [(AnnexVoiceRoute, AnnexJSON?)] = []
    var session = ""
    var peers: [CompanionMockVoicePeer] = []

    init() {
        voice = CompanionVoiceController(
            broker: CompanionMockVoiceBroker(), makePeer: { CompanionMockVoicePeer() }, audio: CompanionMockVoiceAudio(),
            pathMonitor: CompanionMockVoicePath(),
            disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion), clock: clock.clock)
        transport = CompanionLiveGroupCallTransport(
            binding: { [weak self] host, id in
                guard let self else { return nil }
                return host == "host-a" && id == session ? pairing : nil
            },
            catalog: { _ in .init(version: 1, enabled: true) }, isEnabled: { true }) { [weak self] _, route, body in
            guard let self else { throw AnnexTransportError.disconnected }
            sent.append((route, try body.map { try JSONDecoder().decode(AnnexJSON.self, from: $0) }))
            switch route {
            case .groupHosts: return reply(200, Desktop.hosts)
            case .groupPrepareAdd: return reply(200, Desktop.consent(upgradeOf: session))
            case .groupAdd: return reply(200, Desktop.started(session))
            case .groupSnapshot: return reply(200, Desktop.snapshot(session, seq: 1, participants: people, delta: false))
            default: return reply(200, Desktop.controlAnswer)
            }
        }
        group = CompanionGroupCallController(voice: voice, transport: transport,
                                             makePeer: { [weak self] in let p = CompanionMockVoicePeer(); self?.peers.append(p); return p },
                                             clock: clock.clock, isEnabled: { true })
    }

    var people: [String] {
        [Desktop.participant("\(session)-1", host: "this-computer", label: "Navi", status: "listening", primary: true, hearsMic: true),
         Desktop.participant("\(session)-2", host: "peer:laptop", label: "Nova", status: "listening", primary: false, hearsMic: true)]
    }
    func push(_ snapshot: String) { transport.receive(hostID: "host-a", payload: json(Desktop.event(session, snapshot))) }
    var controls: [AnnexJSON?] { sent.filter { if case .groupControl = $0.0 { true } else { false } }.map(\.1) }

    func added() async throws {
        try await groupStep("start scripted 1:1 voice") {
            await self.voice.start(hostID: "host-a", hostName: "Studio Mac", targetName: "Navi")
        }
        session = try #require(voice.sessionID)
        try await group.beginTestAdd()
        group.select("peer:laptop")
        try await group.reviewTestAdd()
        guard case .confirming(let consent) = group.sheet else { Issue.record("no consent sheet"); return }
        try await group.confirmTestAdd(consent)
        try await waitForGroup("desktop first snapshot") { group.snapshot?.seq == 1 }
        push(Desktop.snapshot(session, seq: 1, participants: people, audible: "\(session)-2", delta: true))
        #expect(group.snapshot?.seq == 1 && voice.phase == .live)
    }
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct CompanionVoiceGroupDesktopEndTests {
    /// Desktop #5420: the broker ends the call first (hang-up, silence, cap, revoke): the last group snapshot says
    /// ended, then voice.ended hangup. The call ends once, with the snapshot's reason, and the phone sends nothing.
    @Test(arguments: [("idle", CompanionVoiceEndReason.quietPeriod), ("cap", .lifetimeCap), ("stopped", .hangup),
                      ("turned_off", .dispatcherStopped), ("a_future_reason", .hangup)])
    func theBrokersFinalEndedSnapshotEndsTheCallOnce(_ wire: String, _ reason: CompanionVoiceEndReason) async throws {
        let g = LiveGroup()
        defer { g.group.shutdown(); g.voice.shutdown() }
        try await g.added()
        let leg = try #require(g.peers.last)
        g.push(Desktop.snapshot(g.session, seq: 2, state: "ended", participants: g.people, delta: true, endReason: wire))
        #expect(g.voice.phase == .ended(reason))
        #expect(leg.closeCount == 1)
        #expect(g.group.snapshot == nil && g.voice.groupLines == nil)
        // The 1:1 end that follows changes nothing.
        g.voice.handle(.ended(.hangup, sessionID: g.session), hostID: "host-a")
        g.push(Desktop.snapshot(g.session, seq: 2, state: "ended", participants: g.people, delta: true, endReason: wire))
        #expect(g.voice.phase == .ended(reason) && leg.closeCount == 1)
        #expect(g.controls.isEmpty, "the broker ended it: no end_all from the phone")
    }

    /// Should the 1:1 end arrive first anyway, the call still ends once and a later ended snapshot is ignored.
    @Test func aOneToOneEndBeforeTheFinalSnapshotStillEndsOnce() async throws {
        let g = LiveGroup()
        defer { g.group.shutdown(); g.voice.shutdown() }
        try await g.added()
        let leg = try #require(g.peers.last)
        g.voice.handle(.ended(.hangup, sessionID: g.session), hostID: "host-a")
        try await waitForGroup("end_all after 1:1 end") { !g.controls.isEmpty }
        #expect(g.voice.phase == .ended(.hangup) && leg.closeCount == 1 && g.group.snapshot == nil)
        g.push(Desktop.snapshot(g.session, seq: 2, state: "ended", participants: g.people, delta: true, endReason: "idle"))
        #expect(g.voice.phase == .ended(.hangup) && leg.closeCount == 1 && g.group.snapshot == nil)
        #expect(g.controls.count <= 1)
    }

    /// Desktop #5420: voice.attention keeps flowing in a group call; the approval card shows and the group goes on.
    @Test func approvalsStillArriveDuringAGroupCall() async throws {
        let g = LiveGroup()
        defer { g.group.shutdown(); g.voice.shutdown() }
        try await g.added()
        var raised: [CompanionVoiceAttention] = []
        g.voice.onAttention = { raised.append($0) }
        g.voice.handle(.attention(agentID: "agent-7", sessionID: g.session), hostID: "host-a")
        #expect(g.voice.attention == [CompanionVoiceAttention(hostID: "host-a", agentID: "agent-7")] && raised.count == 1)
        #expect(g.group.isGroup && g.voice.phase == .live && g.group.snapshot?.seq == 1)
        // A later group push keeps the card (it is cleared only by answering it or by the call ending).
        g.push(Desktop.snapshot(g.session, seq: 2, participants: g.people, transcript: [("g1", "checking")], delta: true))
        #expect(g.voice.attention.count == 1 && g.group.snapshot?.seq == 2)
    }
}

// MARK: Review round 2 (go-review-group-live on dc76edfca)

/// The controller over the live transport, through LiveService's event routing (from the reviewer's flow probes).
@MainActor private final class ReviewFlow {
    let host = LiveServiceHarness.hostID
    let clock = AnnexManualClock(origin: Date(timeIntervalSince1970: 1_800_000_000))
    let voice: CompanionVoiceController
    var group: CompanionGroupCallController!
    var transport: CompanionLiveGroupCallTransport!
    var session = ""
    var peers: [CompanionMockVoicePeer] = []
    var pullBody: String?
    var pullFails = false
    var pulls = 0
    var controls = 0
    var reviewedCap: Int?
    let pairing = CompanionVoicePairingBinding(hostID: LiveServiceHarness.hostID, incarnation: UUID(), epoch: UUID())

    init() {
        voice = CompanionVoiceController(broker: CompanionMockVoiceBroker(), makePeer: { CompanionMockVoicePeer() },
            audio: CompanionMockVoiceAudio(), pathMonitor: CompanionMockVoicePath(),
            disclosure: CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion), clock: clock.clock)
        transport = CompanionLiveGroupCallTransport(binding: { [weak self] host, session in
            guard let self else { return nil }
            return host == self.host && session == self.session ? pairing : nil
        }, catalog: { _ in .init(version: 1, enabled: true) }, isEnabled: { true }) { [weak self] _, route, _ in
            guard let self else { throw AnnexTransportError.disconnected }
            switch route {
            case .groupHosts: return reply(200, Desktop.hosts)
            case .groupPrepareAdd:
                // Desktop #5420 B3: an upgrade's cap is the call's time left.
                return reply(200, Desktop.consent(upgradeOf: session).replacingOccurrences(of: #""capS":1200"#, with: #""capS":1387"#))
            case .groupAdd: return reply(200, Desktop.started(session))
            case .groupSnapshot:
                pulls += 1
                return pullFails ? reply(410, Desktop.refusal("not_active")) : reply(200, pullBody ?? snapshot(seq: 1))
            case .groupControl: controls += 1; return reply(200, Desktop.controlAnswer)
            default: return reply(500, "")
            }
        }
        group = CompanionGroupCallController(voice: voice, transport: transport, makePeer: { [weak self] in
            let peer = CompanionMockVoicePeer(); self?.peers.append(peer); return peer
        }, clock: clock.clock, isEnabled: { true })
    }

    func snapshot(seq: Int, primaryStatus: String = "listening", addedStatus: String = "listening", hears: Bool = true,
                  audible: String? = nil) -> String {
        let people = [Desktop.participant("\(session)-1", host: "this-computer", label: "Navi", status: primaryStatus, primary: true, hearsMic: hears),
                      Desktop.participant("\(session)-2", host: "peer:laptop", label: "Nova", status: addedStatus, primary: false, hearsMic: hears)]
        return Desktop.snapshot(session, seq: seq, participants: people, audible: audible ?? "\(session)-2", delta: false)
    }
    func push(_ snapshot: String) { transport.receive(hostID: host, payload: json(Desktop.event(session, snapshot))) }
    var leg: CompanionMockVoicePeer? { peers.last }

    /// Live, consent reviewed and confirmed; `pullFirst` false leaves the call with no base snapshot.
    func added(pullFirst: Bool = true) async throws {
        pullFails = !pullFirst
        try await groupStep("start scripted 1:1 voice") {
            await self.voice.start(hostID: self.host, hostName: "Fixture", targetName: "Navi")
        }
        session = try #require(voice.sessionID)
        try await group.beginTestAdd()
        group.select("peer:laptop")
        try await group.reviewTestAdd()
        guard case .confirming(let consent) = group.sheet else { Issue.record("no consent"); return }
        reviewedCap = consent.capSeconds
        try await group.confirmTestAdd(consent)
        try await waitForGroup("reviewed group first snapshot request") { pulls == 1 }
        #expect(group.isGroup && voice.phase == .live)
        if pullFirst { #expect(group.snapshot?.seq == 1 && voice.groupRoute?.sendMicrophone == true) } else { #expect(group.snapshot == nil) }
    }
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct CompanionVoiceGroupTerminalAndUnknownTests {
    /// Desktop #5420: attention keeps flowing, and the final ended snapshot comes before voice.ended, raw through
    /// LiveService. Seq 2 is the next push; seq 4 is across a gap: either way the call ends once with the snapshot's
    /// reason, the added leg closes once, and the phone sends no end_all.
    @Test(arguments: [2, 4]) func attentionAndTheFinalSnapshotThroughLiveService(_ finalSeq: Int) async throws {
        let g = ReviewFlow()
        defer { g.group.shutdown(); g.voice.shutdown() }
        try await g.added()
        #expect(g.reviewedCap == 1387 && CompanionGroupCall.capText(g.reviewedCap!) == "23 min 7 s")
        var voiceEvents = 0
        let h = try await LiveServiceHarness.startGroupStream(prepare: { service in
            service.onVoiceGroupSnapshot = { host, payload in g.transport.receive(hostID: host, payload: payload) }
            service.onVoiceEvent = { host, event in voiceEvents += 1; g.voice.handle(event, hostID: host) }
        })
        defer { h.stop() }
        // annex-voice-broker.test.ts:2685 (voice.attention during a group call).
        let attention: AnnexJSON = .object(["type": .string("voice.attention"), "sessionId": .string(g.session), "kind": .string("approval"),
                                            "agentId": .string("agent-7"), "requestId": .string("r1"), "cardKind": .string("grant")])
        try await h.emitGroupEvent(.init(type: "voice.attention", payload: attention, seq: 201))
        try await waitForGroup("voice.attention delivery") { g.voice.attention.count == 1 }
        #expect(g.group.isGroup && g.voice.phase == .live)
        let pulls = g.pulls
        let final = Desktop.snapshot(g.session, seq: finalSeq, state: "ended", delta: true, endReason: "idle")
        try await h.emitGroupEvent(.init(type: "voice.group.snapshot", payload: json(Desktop.event(g.session, final)), seq: 202))
        try await h.emitGroupEvent(.init(type: "voice.ended", payload: .object(["type": .string("voice.ended"),
            "sessionId": .string(g.session), "reason": .string("hangup")]), seq: 203))
        try await waitForGroup("terminal group snapshot followed by voice.ended") { voiceEvents == 2 }
        #expect(g.voice.phase == .ended(.quietPeriod) && g.group.snapshot == nil && !g.group.isGroup)
        #expect(g.leg?.closeCount == 1 && g.controls == 0 && g.pulls == pulls, "no end_all, no resync")
    }

    /// No base snapshot yet (the first pull failed): an ended push is still final, with its reason.
    @Test(arguments: [("idle", CompanionVoiceEndReason.quietPeriod), ("cap", .lifetimeCap), ("stopped", .hangup)])
    func anEndedPushWithNoBaseEndsTheCall(_ wire: String, _ reason: CompanionVoiceEndReason) async throws {
        let g = ReviewFlow()
        defer { g.group.shutdown(); g.voice.shutdown() }
        try await g.added(pullFirst: false)
        let pulls = g.pulls
        g.push(Desktop.snapshot(g.session, seq: 3, state: "ended", delta: true, endReason: wire))
        #expect(g.voice.phase == .ended(reason) && !g.group.isGroup)
        #expect(g.leg?.closeCount == 1 && g.controls == 0 && g.pulls == pulls)
        // The 1:1 end that follows changes nothing.
        g.voice.handle(.ended(.hangup, sessionID: g.session), hostID: g.host)
        #expect(g.voice.phase == .ended(reason) && g.leg?.closeCount == 1 && g.controls == 0)
    }

    /// An older ended push (behind the applied seq) is ignored; another call's is never terminal for this one.
    @Test func onlyThisCallsCurrentEndIsTerminal() async throws {
        let g = ReviewFlow()
        defer { g.group.shutdown(); g.voice.shutdown() }
        try await g.added()
        g.pullBody = g.snapshot(seq: 5)
        g.push(g.snapshot(seq: 5))
        try await waitForGroup("current call gap to sequence 5") { g.group.snapshot?.seq == 5 }
        #expect(g.group.snapshot?.seq == 5)
        g.push(Desktop.snapshot(g.session, seq: 4, state: "ended", delta: true, endReason: "idle"))
        g.transport.receive(hostID: g.host, payload: json(Desktop.event(g.session,
            Desktop.snapshot("other_call", seq: 9, state: "ended", delta: true, endReason: "idle"))))
        #expect(g.group.isGroup && g.voice.phase == .live && g.group.snapshot?.seq == 5 && g.leg?.closeCount == 0)
    }

    /// An unknown status on the primary closes the primary's mic and playback at once (not after staleness).
    @Test func anUnknownStatusOnThePrimaryClosesItAndAKnownOneReopensIt() async throws {
        let g = ReviewFlow()
        defer { g.group.shutdown(); g.voice.shutdown() }
        try await g.added()
        g.push(g.snapshot(seq: 2, primaryStatus: "future-paused-state", audible: "\(g.session)-1"))
        #expect(g.group.snapshot?.seq == 2, "the snapshot is kept, not dropped")
        #expect(g.voice.groupRoute == .closed)
        #expect(g.group.participants.first { $0.isPrimary }?.status == .unknown)
        #expect(g.leg?.microphoneEnabled == true, "the added leg it doesn't name stays as routed")
        g.push(g.snapshot(seq: 3, audible: "\(g.session)-1"))
        #expect(g.voice.groupRoute == .init(sendMicrophone: true, play: true))
    }

    /// An unknown status on an added leg closes that leg both ways, whatever hearsMic and audibleId say; it stays in
    /// the call (its peer kept) and a known status reopens it.
    @Test func anUnknownStatusOnAnAddedLegClosesItAndAKnownOneReopensIt() async throws {
        let g = ReviewFlow()
        defer { g.group.shutdown(); g.voice.shutdown() }
        try await g.added()
        let leg = try #require(g.leg)
        #expect(leg.microphoneEnabled && leg.remoteAudioEnabled)
        g.push(g.snapshot(seq: 2, addedStatus: "future-state"))
        #expect(!leg.microphoneEnabled && !leg.remoteAudioEnabled && leg.closeCount == 0)
        #expect(g.group.participants.contains { $0.id == "\(g.session)-2" && $0.status == .unknown })
        #expect(g.voice.groupRoute?.sendMicrophone == true, "the primary is unaffected")
        g.push(g.snapshot(seq: 3))
        #expect(leg.microphoneEnabled && leg.remoteAudioEnabled && g.peers.count == 1)
    }

    /// Across a gap the unknown status still bounds the routes (pending bound) until the pull places it.
    @Test func anUnknownStatusAcrossAGapClosesTheLegBeforeTheResync() async throws {
        let g = ReviewFlow()
        defer { g.group.shutdown(); g.voice.shutdown() }
        try await g.added()
        let leg = try #require(g.leg)
        let unknown = g.snapshot(seq: 5, primaryStatus: "future-state", addedStatus: "future-state")
        g.pullBody = unknown
        g.push(unknown)
        try await waitForGroup("unknown status gap resync") { g.group.snapshot?.seq == 5 }
        #expect(g.voice.groupRoute == .closed && !leg.microphoneEnabled && !leg.remoteAudioEnabled)
        #expect(g.group.snapshot?.seq == 5 && g.group.isGroup && g.voice.phase == .live)
    }
}
