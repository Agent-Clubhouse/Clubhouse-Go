import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

/// The only place that knows the group-call routes' JSON (voice-group-v1 §6; desktop src/shared/voice-group.ts and
/// src/shared/voice-broker.ts). Decoding is strict about what the contract requires and ignores keys it doesn't know.
/// Host text is bounded plain text; refusal text is never shown (every refusal maps to fixed local text).
/// Nothing here logs: SDP and transcript text never reach telemetry.
nonisolated enum CompanionVoiceGroupWire {
    static let snapshotEventName = "group.snapshot"

    // MARK: Requests

    static func prepareAddBody(sessionID: String, hostID: String) -> Data {
        encode(["sessionId": .string(sessionID), "hostId": .string(hostID)])
    }

    static func addBody(consentID: String, offerSDP: String) -> Data {
        encode(["consentId": .string(consentID), "offerSdp": .string(offerSDP)])
    }

    /// `{action}` or `{action, legId}`: exactly as the contract's control parser takes it.
    static func controlBody(_ control: CompanionGroupCallControl) -> Data {
        var body: [String: AnnexJSON] = ["action": .string(control.action)]
        if let legID = control.legID { body["legId"] = .string(legID) }
        return encode(body)
    }

    private static func encode(_ body: [String: AnnexJSON]) -> Data {
        (try? JSONEncoder().encode(AnnexJSON.object(body))) ?? Data()
    }

    // MARK: Catalog

    /// The catalog's `availability.group` (`?capabilities=group_call`), or nil when the host sent none (an older
    /// host) or it is malformed.
    static func capability(from response: AnnexHTTPResponse) -> CompanionGroupCallCapability? {
        guard response.status == 200, let body = try? JSONDecoder().decode(AnnexJSON.self, from: response.data),
              let group = body["availability"]?["group"], let version = group["version"]?.int,
              case .bool(let enabled)? = group["enabled"] else { return nil }
        return .init(version: Int(version), enabled: enabled)
    }

    // MARK: Responses

    /// A 2xx body, or the refusal it carries as a fixed local error.
    private static func body(_ response: AnnexHTTPResponse) throws -> AnnexJSON {
        guard (200...299).contains(response.status) else { throw failure(from: response) }
        guard let body = try? JSONDecoder().decode(AnnexJSON.self, from: response.data) else { throw CompanionGroupCallError.failed }
        return body
    }

    static func hosts(from response: AnnexHTTPResponse) throws -> CompanionGroupCallHosts {
        let body = try body(response)
        guard case .array(let eligible)? = body["eligible"], case .array(let unavailable)? = body["unavailable"] else {
            throw CompanionGroupCallError.failed
        }
        return .init(eligible: eligible.compactMap(candidate), unavailable: unavailable.compactMap(unavailableHost))
    }

    static func consent(from response: AnnexHTTPResponse) throws -> CompanionGroupCallConsentRequest {
        let body = try body(response)
        guard let id = identifier(body["id"]), case .array(let list)? = body["participants"], let cap = body["capS"]?.int else {
            throw CompanionGroupCallError.failed
        }
        let participants = list.compactMap(candidate)
        // Every destination must be shown: one that can't be read fails the whole listing.
        guard participants.count == list.count, !participants.isEmpty else { throw CompanionGroupCallError.failed }
        return .init(id: id, participants: participants, capSeconds: Int(cap), upgradeOf: identifier(body["upgradeOf"]))
    }

    static func started(from response: AnnexHTTPResponse) throws -> CompanionGroupCallStarted {
        let body = try body(response)
        guard let callID = identifier(body["callId"]), case .array(let list)? = body["legs"] else { throw CompanionGroupCallError.failed }
        let legs = list.compactMap { leg -> CompanionGroupCallStarted.Leg? in
            guard let id = identifier(leg["id"]), let host = identifier(leg["hostId"]) else { return nil }
            let answer = leg["answerSdp"]?.string.flatMap { $0.hasPrefix("v=0") ? $0 : nil }
            return .init(id: id, hostID: host, answerSDP: answer, failed: leg["failed"] == .bool(true), adopted: leg["adopted"] == .bool(true))
        }
        guard legs.count == list.count else { throw CompanionGroupCallError.failed }
        return .init(callID: callID, legs: legs)
    }

    static func controlAccepted(from response: AnnexHTTPResponse) throws {
        _ = try body(response)
    }

    static func snapshot(from response: AnnexHTTPResponse) throws -> CompanionGroupCallSnapshot {
        guard let snapshot = snapshot(try body(response)) else { throw CompanionGroupCallError.failed }
        return snapshot
    }

    /// A refusal: the group call's `{code, message}` or the voice layer's (`not_paired`, `session_gone`, …). The
    /// host's message is never shown. A route this computer doesn't have means it predates group calls.
    static func failure(from response: AnnexHTTPResponse) -> CompanionGroupCallError {
        let body = try? JSONDecoder().decode(AnnexJSON.self, from: response.data)
        let code = body?["code"]?.string ?? body?["error"]?.string ?? body?["error"]?["code"]?.string
        switch code {
        // The voice layer's refusals (VoiceBrokerRefusalCode) that have a group meaning; the rest fail generically.
        case "session_gone": return .notActive
        case "voice_off": return .voiceCallsOff
        case "key_missing": return .voiceNotConfigured
        // The server's own unknown-route answer (`404 {error: 'not_found'}`): a computer without the group routes.
        case "not_found": return response.status == 404 ? .hostOutdated : .failed
        case let code?: return CompanionGroupCallError(code: code)
        case nil: return [404, 405, 501].contains(response.status) ? .hostOutdated : .failed
        }
    }

    /// Before any reply: the pairing went away, or the request couldn't be sent.
    static func failure(from error: Error) -> CompanionGroupCallError {
        if let error = error as? CompanionGroupCallError { return error }
        if case .unsupportedCapability(_)? = error as? AnnexTransportError { return .hostOutdated }
        return .failed
    }

    // MARK: Events

    static func isSnapshotEvent(_ type: String) -> Bool {
        CompanionVoiceWire.eventName(type) == snapshotEventName
    }

    /// `voice.group.snapshot {type, sessionId, snapshot}`.
    static func snapshotEvent(payload: AnnexJSON) -> (sessionID: String, snapshot: CompanionGroupCallSnapshot)? {
        guard let session = identifier(payload["sessionId"]), let raw = payload["snapshot"], let snapshot = snapshot(raw) else { return nil }
        return (session, snapshot)
    }

    // MARK: Shapes

    static func snapshot(_ json: AnnexJSON) -> CompanionGroupCallSnapshot? {
        guard let callID = identifier(json["callId"]), let seq = json["seq"]?.int, seq >= 0,
              let state = json["state"]?.string.flatMap(CompanionGroupCallSnapshot.State.init(rawValue:)),
              case .array(let people)? = json["participants"], case .array(let words)? = json["transcript"] else { return nil }
        let participants = people.compactMap(participant)
        // A participant that can't be read could be one the mic must not reach: drop the whole snapshot.
        guard participants.count == people.count else { return nil }
        let notices: [CompanionGroupCallNotice]
        if case .array(let list)? = json["notices"] { notices = list.compactMap(notice) } else { notices = [] }
        return .init(callID: callID, seq: Int(seq), state: state,
                     endReason: json["endReason"]?.string.map(CompanionGroupCallEndReason.init(wire:)),
                     participants: participants,
                     addressedID: identifier(json["addressedId"]), audibleID: identifier(json["audibleId"]),
                     transcript: words.compactMap(entry), transcriptDelta: json["transcriptDelta"] == .bool(true),
                     notices: notices, remainingSeconds: Int(json["remainingS"]?.int ?? 0))
    }

    private static func participant(_ json: AnnexJSON) -> CompanionGroupParticipant? {
        guard let id = identifier(json["id"]), let host = identifier(json["hostId"]), let label = text(json["label"], 64) else { return nil }
        // An unknown status is present but never routed (mic and playback come only from hearsMic and audibleId).
        let status = json["status"]?.string.flatMap(CompanionGroupParticipantStatus.init(rawValue:)) ?? .paused
        let hearsMic: Bool? = if case .bool(let value)? = json["hearsMic"] { value } else { nil }
        return .init(id: id, hostID: host, label: label, providerLabel: text(json["providerLabel"], 64) ?? "",
                     voiceLabel: text(json["voiceLabel"], 64) ?? "", status: status, queued: Int(max(0, json["queued"]?.int ?? 0)),
                     isPrimary: json["primary"] == .bool(true), hearsMic: hearsMic)
    }

    private static func entry(_ json: AnnexJSON) -> CompanionGroupTranscriptEntry? {
        guard let id = identifier(json["id"]), let words = json["text"]?.string else { return nil }
        let participant: String?
        switch json["participantId"] {
        case nil, .null?: participant = nil
        case let value?: guard let id = identifier(value) else { return nil }; participant = id
        }
        return .init(id: id, participantID: participant, speaker: text(json["speaker"], 64) ?? "",
                     text: String(words.prefix(8_000)), isFinal: json["final"] == .bool(true))
    }

    private static func notice(_ json: AnnexJSON) -> CompanionGroupCallNotice? {
        guard let id = identifier(json["id"]), let kind = json["kind"]?.string.flatMap(CompanionGroupCallNotice.Kind.init(rawValue:)),
              let participant = identifier(json["participantId"]), let label = text(json["label"], 64) else { return nil }
        let at: Double = switch json["at"] { case .number(let value)?: value; case .integer(let value)?: Double(value); default: 0 }
        return .init(id: id, kind: kind, participantID: participant, label: label, at: at)
    }

    private static func candidate(_ json: AnnexJSON) -> CompanionGroupCallCandidate? {
        guard let host = identifier(json["hostId"]), let label = text(json["label"], 64),
              case .bool(let dataChannel)? = json["requiresDataChannel"], case .bool(let joinable)? = json["phoneJoinable"] else { return nil }
        let price: Double? = switch json["activePerMin"] { case .number(let value)?: value; case .integer(let value)?: Double(value); default: nil }
        return .init(hostID: host, label: label, providerID: text(json["providerId"], 64) ?? "",
                     providerLabel: text(json["providerLabel"], 64) ?? "", audioRecipient: text(json["audioRecipient"], 80) ?? "",
                     voice: text(json["voice"], 64) ?? "", voiceLabel: text(json["voiceLabel"], 64) ?? "",
                     activePerMinute: price.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil },
                     requiresDataChannel: dataChannel, phoneJoinable: joinable && !dataChannel)
    }

    private static func unavailableHost(_ json: AnnexJSON) -> CompanionGroupCallUnavailable? {
        guard let host = identifier(json["hostId"]), let label = text(json["label"], 64) else { return nil }
        return .init(hostID: host, label: label, reason: .init(wire: json["reason"]?.string ?? ""))
    }

    /// The contract's id alphabet (`VOICE_BROKER_GROUP_ID`, and the session ids): `[A-Za-z0-9._:-]{1,128}`.
    static func identifier(_ json: AnnexJSON?) -> String? {
        guard let value = json?.string, (1...128).contains(value.utf8.count),
              value.unicodeScalars.allSatisfy({ $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0) || "._:-".unicodeScalars.contains($0)) })
        else { return nil }
        return value
    }

    /// Host-written display text: control characters flattened, whitespace joined, bounded.
    private static func text(_ json: AnnexJSON?, _ limit: Int) -> String? {
        guard let raw = json?.string else { return nil }
        let flattened = raw.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : String($0) }.joined()
        let words = flattened.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !words.isEmpty else { return nil }
        return words.count > limit ? String(words.prefix(limit - 1)) + "…" : words
    }
}

/// The live group-call transport (voice-group-v1 §6): the phone's own 1:1 session's pairing, through the paired,
/// authenticated voice request path. No new auth: every request goes over the pairing that session started on.
/// Gated: it offers nothing (no capability, no request) unless group calls are on here and the host's catalog
/// advertised `availability.group.version ≥ 1` and enabled.
@MainActor final class CompanionLiveGroupCallTransport: CompanionGroupCallTransport {
    // ARC-only teardown: closures and value state only; see docs/isolated-deinit.md.
    nonisolated deinit {}

    var onSnapshot: (@MainActor (String, String, CompanionGroupCallSnapshot) -> Void)?
    private let binding: @MainActor (_ hostID: String, _ sessionID: String) -> CompanionVoicePairingBinding?
    private let send: @MainActor (CompanionVoicePairingBinding, AnnexVoiceRoute, Data?) async throws -> AnnexHTTPResponse
    private let catalog: @MainActor (_ hostID: String) -> CompanionGroupCallCapability?
    private let isEnabled: @MainActor () -> Bool
    /// The session each listed consent is for (its requests go over that session's pairing). At most one Add at a time.
    private var consentSessions: [String: String] = [:]
    /// The 1:1 session each group call upgraded (from its Add or its events): a call's pulls and controls go over
    /// that session's pairing. The call id is never used as a session id.
    private var callSessions: [String: String] = [:]

    /// `binding(hostID, sessionID)`: the pairing that 1:1 session started on (nil once replaced). `catalog(hostID)`:
    /// the host's last `availability.group`. `isEnabled()`: the experimental switch (and voice) on here.
    init(binding: @escaping @MainActor (String, String) -> CompanionVoicePairingBinding?,
         catalog: @escaping @MainActor (String) -> CompanionGroupCallCapability?,
         isEnabled: @escaping @MainActor () -> Bool,
         send: @escaping @MainActor (CompanionVoicePairingBinding, AnnexVoiceRoute, Data?) async throws -> AnnexHTTPResponse) {
        self.binding = binding; self.catalog = catalog; self.isEnabled = isEnabled; self.send = send
    }

    func capability(hostID: String) -> CompanionGroupCallCapability? {
        guard isEnabled(), let capability = catalog(hostID), capability.allowsAdd else { return nil }
        return capability
    }

    func hosts(primaryHostID: String, sessionID: String) async throws -> CompanionGroupCallHosts {
        try requireAdmitted(primaryHostID)
        return try CompanionVoiceGroupWire.hosts(from: try await request(primaryHostID, sessionID, .groupHosts(sessionID: sessionID), nil))
    }

    func prepareAdd(primaryHostID: String, sessionID: String, hostID: String) async throws -> CompanionGroupCallConsentRequest {
        try requireAdmitted(primaryHostID)
        let response = try await request(primaryHostID, sessionID, .groupPrepareAdd,
                                         CompanionVoiceGroupWire.prepareAddBody(sessionID: sessionID, hostID: hostID))
        let consent = try CompanionVoiceGroupWire.consent(from: response)
        consentSessions = [consent.id: sessionID]
        return consent
    }

    func add(primaryHostID: String, consentID: String, offerSDP: String) async throws -> CompanionGroupCallStarted {
        // Used once, whatever the outcome; only a consent this transport listed.
        guard let sessionID = consentSessions.removeValue(forKey: consentID) else { throw CompanionGroupCallError.noConsent }
        try requireAdmitted(primaryHostID)
        let response = try await request(primaryHostID, sessionID, .groupAdd,
                                         CompanionVoiceGroupWire.addBody(consentID: consentID, offerSDP: offerSDP))
        let started = try CompanionVoiceGroupWire.started(from: response)
        callSessions[started.callID] = sessionID
        return started
    }

    // After an upgrade the group is this call: pulls and controls go on whatever the switch or catalog say now,
    // so the call can always be resynced and ended.

    func snapshot(primaryHostID: String, callID: String) async throws -> CompanionGroupCallSnapshot {
        try CompanionVoiceGroupWire.snapshot(from: try await request(primaryHostID, try session(of: callID), .groupSnapshot(callID: callID), nil))
    }

    func control(primaryHostID: String, callID: String, _ control: CompanionGroupCallControl) async throws {
        let response = try await request(primaryHostID, try session(of: callID), .groupControl(callID: callID),
                                         CompanionVoiceGroupWire.controlBody(control))
        try CompanionVoiceGroupWire.controlAccepted(from: response)
    }

    /// A `voice.group.snapshot` event from this host's event stream (already known not to be a replay).
    func receive(hostID: String, payload: AnnexJSON) {
        guard let event = CompanionVoiceGroupWire.snapshotEvent(payload: payload) else { return }
        // Only a session this phone started (its pairing is known) can name the call's session.
        if binding(hostID, event.sessionID) != nil { callSessions[event.snapshot.callID] = event.sessionID }
        onSnapshot?(hostID, event.sessionID, event.snapshot)
    }

    private func session(of callID: String) throws -> String {
        guard let sessionID = callSessions[callID] else { throw CompanionGroupCallError.notActive }
        return sessionID
    }

    private func requireAdmitted(_ hostID: String) throws {
        guard capability(hostID: hostID) != nil else { throw CompanionGroupCallError.off }
    }

    private func request(_ hostID: String, _ sessionID: String, _ route: AnnexVoiceRoute, _ body: Data?) async throws -> AnnexHTTPResponse {
        guard let pairing = binding(hostID, sessionID) else { throw CompanionGroupCallError.notActive }
        do { return try await send(pairing, route, body) }
        catch { throw CompanionVoiceGroupWire.failure(from: error) }
    }
}
