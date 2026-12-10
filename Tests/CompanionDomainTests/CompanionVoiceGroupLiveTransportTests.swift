import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

// Group calls (Agent-Clubhouse/Clubhouse#5189): the live transport against the desktop's phone routes
// (voice-group-v1 §6), desktop draft PR Agent-Clubhouse/Clubhouse#5420 at 95c4b0a3d08ccd17b13c617a8dd7a14caceae958.
// Every JSON body below is copied from a desktop test or type at that SHA; each cites its file and line.
// The HTTP boundary is the voice send closure (the same one the 1:1 call uses, over the paired mTLS client), so these
// stub it rather than URLProtocol: the real client pins the host certificate and can't be pointed at a stub server.

private enum Desktop {
    static let sha = "95c4b0a3d08ccd17b13c617a8dd7a14caceae958"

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
    // annex-voice-broker.test.ts:2491 (the first snapshot), 2600/2611 (pushes carry transcriptDelta), 2465 (entry)
    static func snapshot(_ id: String, seq: Int, state: String = "active", participants: [String] = [], audible: String? = nil,
                         transcript: [(String, String)] = [], delta: Bool, endReason: String? = nil) -> String {
        let words = transcript.map { #"{"id":"\#($0.0)","participantId":null,"speaker":"Person","text":"\#($0.1)","final":true}"# }
        return #"{"callId":"\#(id)","seq":\#(seq),"state":"\#(state)","participants":[\#(participants.joined(separator: ","))],"addressedId":null,"# +
            #""audibleId":\#(audible.map { "\"\($0)\"" } ?? "null"),"transcript":[\#(words.joined(separator: ","))],"notices":[],"remainingS":1200"# +
            (delta ? #","transcriptDelta":true"# : "") + (endReason.map { #","endReason":"\#($0)""# } ?? "") + "}"
    }
    // annex-voice-broker.ts:1299 / src/shared/voice-broker.ts:415 (the event: {type, sessionId, snapshot})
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
    // src/shared/voice-group.ts GROUP_CALL_ERROR_CODES, and src/shared/voice-broker.ts:255 voiceBrokerGroupRefusalStatus
    static let groupCodes = ["off", "busy", "too_many", "unknown_host", "no_consent", "consent_changed", "bad_media", "not_active",
                             "not_paused", "not_owner", "failed", "host_offline", "group_calls_off", "voice_calls_off",
                             "voice_not_configured", "provider_needs_data_channel", "host_outdated", "not_upgradable"]
    static func status(of code: String) -> Int {
        switch code { case "not_owner": 403; case "bad_media": 400; case "unknown_host": 404; case "not_active": 410; default: 409 }
    }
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
            binding: { [unowned self] host, session in host == pairing.hostID && sessions.contains(session) ? pairing : nil },
            catalog: { [unowned self] host in host == pairing.hostID ? capability : nil },
            isEnabled: { [unowned self] in enabled }) { [unowned self] binding, route, body in
            let decoded = try body.map { try JSONDecoder().decode(AnnexJSON.self, from: $0) }
            sent.append(.init(binding: binding, route: route, body: decoded))
            return try answer(route, decoded)
        }
        transport.onSnapshot = { [unowned self] host, session, snapshot in received.append((host, session, snapshot)) }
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
        defer { group.shutdown() }
        func settle() async { for _ in 0..<30 { await Task.yield() } }
        func push(_ snapshot: String) { transport.receive(hostID: "host-a", payload: json(Desktop.event(session, snapshot))) }

        await voice.start(hostID: "host-a", hostName: "Studio Mac", targetName: "Navi")
        await settle()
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
        await group.beginAdd()
        group.select("peer:laptop")
        await group.review()
        guard case .confirming(let consent) = group.sheet else { Issue.record("no consent sheet"); return }
        #expect(consent.upgradeOf == session)
        await group.addParticipant(consent: consent)
        await settle()
        // The desktop pushes the first snapshot (seq 1, a delta).
        current = Desktop.snapshot(session, seq: 1, participants: people, transcript: [("\(session)-t0", "hello")], delta: false)
        push(Desktop.snapshot(session, seq: 1, participants: people, transcript: [("\(session)-t0", "hello")], delta: true))
        await settle()
        #expect(group.snapshot?.seq == 1 && group.snapshot?.participants.count == 2)
        #expect(sent.map(\.0).prefix(3) == [.groupHosts(sessionID: session), .groupPrepareAdd, .groupAdd])

        // A delta adds an entry; a keepalive (same seq, empty transcript) keeps it.
        push(Desktop.snapshot(session, seq: 2, participants: people, transcript: [("g1", "nova, check")], delta: true))
        await settle()
        push(Desktop.snapshot(session, seq: 2, participants: people, delta: true))
        await settle()
        #expect(group.snapshot?.seq == 2)
        #expect(group.transcriptRows.compactMap { if case .entry(let e) = $0 { e.text } else { nil } }.suffix(2) == ["hello", "nova, check"])
        let pullsBefore = sent.filter { if case .groupSnapshot = $0.0 { true } else { false } }.count

        // A gap (seq 2 → 5) pulls the whole snapshot over the session's pairing.
        current = Desktop.snapshot(session, seq: 5, participants: people,
                                   transcript: [("\(session)-t0", "hello"), ("g1", "nova, check the calendar")], delta: false)
        push(Desktop.snapshot(session, seq: 5, participants: people, transcript: [("g1", "nova, check the calendar")], delta: true))
        await settle()
        let pulls = sent.filter { if case .groupSnapshot = $0.0 { true } else { false } }.count
        #expect(pulls == pullsBefore + 1)
        #expect(group.snapshot?.seq == 5)
        // An older push after that is ignored.
        push(Desktop.snapshot(session, seq: 4, state: "ended", participants: people, delta: true))
        await settle()
        #expect(group.snapshot?.seq == 5 && group.snapshot?.state == .active)

        // Controls go over the route in the desktop's shape.
        group.address("\(session)-2")
        await settle()
        let control = try #require(sent.last)
        #expect(control.0 == .groupControl(callID: session) && control.1 == json(#"{"action":"address","legId":"\#(session)-2"}"#))
    }
}

/// The paired event stream hands live `voice.group.snapshot` frames (and only those) to the group transport.
@Suite @MainActor struct CompanionVoiceGroupEventStreamTests {
    @Test func liveGroupSnapshotsGoToTheGroupAndReplaysDont() async throws {
        var group: [(String, AnnexJSON)] = []
        var voice: [CompanionVoiceEvent] = []
        let harness = try await LiveServiceHarness.start(prepare: { service in
            service.onVoiceGroupSnapshot = { host, payload in group.append((host, payload)) }
            service.onVoiceEvent = { _, event in voice.append(event) }
        })
        defer { harness.stop() }
        let payload = json(Desktop.event("s_1", Desktop.snapshot("s_1", seq: 1, delta: true)))
        await harness.transport.emit(.message(.init(type: "voice.group.snapshot", payload: payload, seq: 201, replayed: true)))
        await harness.transport.emit(.message(.init(type: "voice.group.snapshot", payload: payload, seq: 202)))
        await harness.transport.emit(.message(.init(type: "voice.ended", payload: json(#"{"type":"voice.ended","sessionId":"s_1","reason":"hangup"}"#), seq: 203)))
        try await harness.waitUntil { !voice.isEmpty }
        #expect(group.count == 1 && group.first?.0 == LiveServiceHarness.hostID && group.first?.1 == payload)
        #expect(voice.count == 1, "the group snapshot is not also a 1:1 voice event")
    }
}

/// The catalog's group block is kept per pairing: only an answer replaces it, and a new pairing forgets it.
@Suite @MainActor struct CompanionVoiceGroupCatalogTests {
    @Test func theGroupCapabilityFollowsTheCatalogAndThePairing() async {
        var pairing = CompanionVoicePairingBinding(hostID: "host-a", incarnation: UUID(), epoch: UUID())
        var next: Result<AnnexHTTPResponse, Error> = .success(reply(200, Desktop.catalog(version: 1, enabled: true)))
        let availability = CompanionVoiceAvailability(binding: { _ in pairing }, fetch: { _ in try next.get() }, log: { _ in })
        #expect(availability.groupCapability(hostID: "host-a") == nil)
        await availability.refresh(hostID: "host-a", enabledLocally: true, force: true)?.value
        #expect(availability.groupCapability(hostID: "host-a") == .init(version: 1, enabled: true))
        // A failed request keeps what was read.
        next = .failure(AnnexTransportError.disconnected)
        await availability.refresh(hostID: "host-a", enabledLocally: true, force: true)?.value
        #expect(availability.groupCapability(hostID: "host-a") == .init(version: 1, enabled: true))
        // An answer without the block (an older computer) clears it.
        next = .success(reply(200, #"{"providers":[],"availability":{"voice":{"enabled":true,"disclosureVersion":2}}}"#))
        await availability.refresh(hostID: "host-a", enabledLocally: true, force: true)?.value
        #expect(availability.groupCapability(hostID: "host-a") == nil)
        next = .success(reply(200, Desktop.catalog(version: 1, enabled: false, reasons: #""group_calls_off""#)))
        await availability.refresh(hostID: "host-a", enabledLocally: true, force: true)?.value
        #expect(availability.groupCapability(hostID: "host-a") == .init(version: 1, enabled: false))
        // A replaced pairing: what the old one said no longer counts.
        next = .success(reply(200, Desktop.catalog(version: 1, enabled: true)))
        await availability.refresh(hostID: "host-a", enabledLocally: true, force: true)?.value
        pairing = .init(hostID: "host-a", incarnation: UUID(), epoch: UUID())
        #expect(availability.groupCapability(hostID: "host-a") == nil)
    }
}
