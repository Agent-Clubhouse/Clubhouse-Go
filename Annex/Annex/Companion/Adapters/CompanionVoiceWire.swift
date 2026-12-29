import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

/// The only place that knows the voice broker's JSON and event names (#1024). The desktop contract may still
/// shift slightly, so decoding accepts a few spellings per field and ignores anything it doesn't know.
/// Nothing here logs: SDP, tokens and transcript text never reach telemetry, spans or Framebriar.
nonisolated enum CompanionVoiceWire {
    /// Seconds to wait after `rate_limited` without a Retry-After header.
    static let defaultRetryAfter = 60

    static let providerUnsupportedMessage = "This computer's voice provider can't take calls from other devices."
    // One result per host's current connection; a replacement connection opts in again.
    @MainActor private static var legacyConnections: [String: CompanionVoicePairingBinding] = [:]
    @MainActor private static var connectionGenerations: [String: UUID] = [:]
    private static let initialConnectionGeneration = UUID()
    @MainActor static func connectionChanged(hostID: String) {
        legacyConnections[hostID] = nil
        connectionGenerations[hostID] = UUID()
    }
    @MainActor static func negotiated(binding: CompanionVoicePairingBinding, request: CompanionVoiceStartRequest? = nil,
        send: (AnnexVoiceRoute, Data?) async throws -> AnnexHTTPResponse) async throws -> AnnexHTTPResponse {
        let generation = connectionGenerations[binding.hostID] ?? initialConnectionGeneration
        let optedIn = legacyConnections[binding.hostID] != binding
        let route: AnnexVoiceRoute = request == nil ? (optedIn ? .catalogWithProviderReason : .catalog) : .start
        let response = try await send(route, request.map { startBody($0, providerReason: optedIn) })
        let code = (try? JSONDecoder().decode(AnnexJSON.self, from: response.data))
        let badRequest = code?["code"]?.string == "bad_request" || code?["error"]?.string == "bad_request" || code?["error"]?["code"]?.string == "bad_request"
        if optedIn && ((request == nil && response.status == 404) || (request != nil && response.status == 400 && badRequest)) {
            if (connectionGenerations[binding.hostID] ?? initialConnectionGeneration) == generation {
                legacyConnections[binding.hostID] = binding
            }
            return try await send(request == nil ? .catalog : .start, request.map { startBody($0, providerReason: false) })
        }
        return response
    }

    // MARK: Requests

    static func startBody(_ request: CompanionVoiceStartRequest, providerReason: Bool = true) -> Data {
        var body: [String: AnnexJSON] = [
            "offerSdp": .string(request.offerSDP),
            "clientSessionId": .string(request.clientSessionID),
            "disclosureVersion": .integer(Int64(request.disclosureVersion))
        ]
        if providerReason {
            body["capabilities"] = .array(request.resumeOf == nil
                ? [.string("provider_reason"), .string("replace_own")]
                : [.string("provider_reason")])
        }
        if let resumeOf = request.resumeOf { body["resumeOf"] = .string(resumeOf) }
        // TODO(contract): `voiceId` is proposed, not agreed. request.voiceID is deliberately not sent.
        return (try? JSONEncoder().encode(AnnexJSON.object(body))) ?? Data()
    }

    static func reofferBody(offerSDP: String) -> Data {
        (try? JSONEncoder().encode(AnnexJSON.object(["offerSdp": .string(offerSDP)]))) ?? Data()
    }

    // MARK: Responses

    private static func decodedAnswer(from response: AnnexHTTPResponse) throws -> (body: AnnexJSON, answer: String) {
        guard (200...299).contains(response.status) else { throw failure(from: response) }
        guard let body = try? JSONDecoder().decode(AnnexJSON.self, from: response.data),
              let answer = first(body, ["answerSdp", "answerSDP", "answer_sdp", "answer", "sdp"]).flatMap(sdp), !answer.isEmpty else {
            throw CompanionVoiceFailure.unknown(code: "malformed_response")
        }
        return (body, answer)
    }

    static func session(from response: AnnexHTTPResponse) throws -> CompanionVoiceSession {
        let (body, answer) = try decodedAnswer(from: response)
        guard let id = first(body, ["sessionId", "sessionID", "session_id", "id"])?.string, !id.isEmpty, id.utf8.count <= 256 else {
            throw CompanionVoiceFailure.unknown(code: "malformed_response")
        }
        return .init(sessionID: id, answerSDP: answer, expiresAt: first(body, ["expiresAt", "expires_at", "expiry"]).flatMap(date))
    }

    static func answer(from response: AnnexHTTPResponse) throws -> String {
        try decodedAnswer(from: response).answer
    }

    /// `GET /api/v1/mobile/voice/session/{id}/summary` (`VoiceBrokerSummaryAnswer`).
    static func summary(from response: AnnexHTTPResponse) throws -> CompanionVoiceSummaryStatus {
        guard (200...299).contains(response.status) else { throw failure(from: response) }
        guard let body = try? JSONDecoder().decode(AnnexJSON.self, from: response.data),
              let status = body["status"]?.string else {
            throw CompanionVoiceFailure.unknown(code: "malformed_response")
        }
        switch status {
        case "pending": return .pending
        case "unavailable": return .unavailable
        case "written":
            guard let text = body["summary"]?.string, !text.isEmpty else {
                throw CompanionVoiceFailure.unknown(code: "malformed_response")
            }
            return .written(String(text.prefix(64_000)))
        default:
            throw CompanionVoiceFailure.unknown(code: "malformed_response")
        }
    }

    /// `GET /api/v1/mobile/voice/session/{id}/transcript?cursor=` (`VoiceBrokerTranscriptPage`).
    static func transcriptPage(from response: AnnexHTTPResponse) throws -> CompanionVoiceTranscriptPage {
        guard (200...299).contains(response.status) else { throw failure(from: response) }
        guard let body = try? JSONDecoder().decode(AnnexJSON.self, from: response.data),
              case .array(let rawTurns)? = body["turns"] else {
            throw CompanionVoiceFailure.unknown(code: "malformed_response")
        }
        let turns: [CompanionVoiceTranscriptTurn] = rawTurns.compactMap { entry in
            guard let who = first(entry, ["speaker", "role", "from"])?.string,
                  let speaker = speaker(who),
                  let text = entry["text"]?.string else { return nil }
            return .init(at: entry["at"].flatMap(date), speaker: speaker, text: String(text.prefix(8_000)))
        }
        let nextCursor = body["nextCursor"]?.string.flatMap { $0.isEmpty ? nil : $0 }
        return .init(turns: turns, nextCursor: nextCursor)
    }

    /// `GET voice/catalog` (#1061): callable only for HTTP 200 with `availability.voice.enabled === true`, this
    /// phone's disclosure version and no reasons. An explicit provider reason shows disabled Call; other refusals hide it. `providers[]` and
    /// `availability.voice.provider` are not read. Only fixed values leave this function, never host text.
    static func availability(from response: AnnexHTTPResponse, disclosureVersion: Int) -> CompanionVoiceProbeVerdict {
        guard response.status == 200 else {
            if failure(from: response) == .notPaired { return .hidden([.notPaired]) }
            return .hidden([response.status == 404 ? .unsupported : .httpError(response.status)])
        }
        guard let body = try? JSONDecoder().decode(AnnexJSON.self, from: response.data),
              let voice = body["availability"]?["voice"] else { return .hidden([.malformed]) }
        var hidden: [CompanionVoiceHiddenReason] = []
        switch voice["reasons"] {
        case nil, .null?: break
        case .array(let values)?: hidden = values.map { .init(wire: $0.string) }
        default: hidden = [.malformed]
        }
        if voice["enabled"] != .bool(true), hidden.isEmpty { hidden = [.notEnabled] }
        let version = voice["disclosureVersion"]
        if version != .integer(Int64(disclosureVersion)), version != .number(Double(disclosureVersion)) {
            hidden.append(.disclosureVersion)
        }
        // The desktop reports a set of advisory reasons, without a UI precedence contract.
        // Resolve actionable disclosure/settings refusals before the provider-only presentation.
        if hidden.contains(.disclosureVersion) || hidden.contains(.voiceOff) || hidden.contains(.dispatcherOff) {
            return .hidden(hidden)
        }
        if hidden.contains(.providerUnsupported) { return .providerUnsupported }
        return hidden.isEmpty ? .callable : .hidden(hidden)
    }

    /// 4xx/5xx with `{error}`. A 404 without a known voice code means the computer predates the voice routes.
    static func failure(from response: AnnexHTTPResponse) -> CompanionVoiceFailure {
        let body = try? JSONDecoder().decode(AnnexJSON.self, from: response.data)
        let raw = body?["error"]?.string ?? body?["error"]?["code"]?.string ?? body?["code"]?.string
        let code = raw.flatMap { $0.count <= 80 && $0.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == ".") }) ? $0 : nil }
        let message = boundedDisplayText(body?["message"]?.string ?? body?["error"]?["message"]?.string)
        if response.status == 409, code == "provider_unsupported_for_paired_calls" {
            return .hostRefusal(code: code, message: message ?? providerUnsupportedMessage)
        }
        if let known = code.flatMap({ failure(code: $0, retryAfter: response.retryAfter) }) { return known }
        if response.status == 409, code != nil, let message { return .hostRefusal(code: code, message: message) }
        switch response.status {
        case 404, 405, 501: return .updateDesktop
        case 429: return .rateLimited(retryAfterSeconds: retrySeconds(response.retryAfter))
        case 401: return .notPaired
        default: return .unknown(code: code ?? (response.status >= 500 ? "server_\(response.status)" : "http_\(response.status)"))
        }
    }

    /// Host wording is plain display text, never markup. Bound the text before it enters UI state.
    static func boundedDisplayText(_ raw: String?, limit: Int = 200) -> String? {
        guard let raw else { return nil }
        let flattened = raw.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : String($0) }.joined()
        let text = flattened.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !text.isEmpty else { return nil }
        return text.count > limit ? String(text.prefix(limit - 1)) + "…" : text
    }

    static func failure(code: String, retryAfter: Int?) -> CompanionVoiceFailure? {
        switch code {
        case "voice_off": .voiceOff
        case "key_missing": .keyMissing
        case "disclosure_required": .disclosureRequired
        case "busy": .busy
        case "rate_limited": .rateLimited(retryAfterSeconds: retrySeconds(retryAfter))
        // Not paired (any more) or not authorised as this pairing: the voice layer's `{code: not_paired}`, the
        // authorizer's `{error: unauthorized | peer_not_paired | needs_pairing}`, `{error: authorization_revoked}`
        // and `{error: client_certificate_required}`. Never retried.
        case "not_paired", "peer_not_paired", "unauthorized", "needs_pairing", "authorization_revoked", "client_certificate_required": .notPaired
        case "not_allowed", "peer_role_not_allowed": .notAllowed
        case "dispatcher_off": .dispatcherOff
        case "bad_request", "too_large": .requestRejected
        case "failed", "replayed": .startFailed
        case "not_found": .updateDesktop
        case "session_gone": .sessionGone
        case "cursor_expired": .cursorExpired
        case "renegotiate_unsupported": .renegotiateUnsupported
        // Any resume guard failure; its optional `reason` is for the computer's logs only and is not read here.
        case "resume_refused": .resumeRefused
        default: nil
        }
    }

    /// Transport errors before any broker reply.
    static func failure(from error: Error) -> CompanionVoiceFailure {
        if let failure = error as? CompanionVoiceFailure { return failure }
        guard let transport = error as? AnnexTransportError else { return .network }
        switch transport {
        case .unsupportedCapability: return .updateDesktop
        case .commandTooLarge: return .requestRejected
        case .credentialMissing, .unauthorized, .trustRequired, .identityMismatch: return .notPaired
        case .rejected(let status, let code, _):
            return code.flatMap { failure(code: $0, retryAfter: nil) } ?? (status == 404 ? .updateDesktop : .unknown(code: code))
        case .rateLimited(let code, let seconds):
            return code.flatMap { failure(code: $0, retryAfter: seconds) } ?? .rateLimited(retryAfterSeconds: retrySeconds(seconds))
        default: return .network
        }
    }

    private static func retrySeconds(_ value: Int?) -> Int {
        min(3600, max(1, value ?? defaultRetryAfter))
    }

    // MARK: Events

    /// `voice.transcript`, `voice:transcript` and `voice_transcript` are the same event.
    static func eventName(_ type: String) -> String? {
        let lower = type.lowercased()
        for prefix in ["voice.", "voice:", "voice_"] where lower.hasPrefix(prefix) {
            return String(lower.dropFirst(prefix.count))
        }
        return nil
    }

    static func event(type: String, payload: AnnexJSON) -> CompanionVoiceEvent? {
        guard let name = eventName(type) else { return nil }
        let session = first(payload, ["sessionId", "sessionID", "session_id", "voiceSessionId"])?.string
        switch name {
        case "transcript":
            guard let who = first(payload, ["speaker", "role", "from", "who", "source"])?.string,
                  let speaker = speaker(who),
                  let text = first(payload, ["delta", "text", "transcript", "content"])?.string else { return nil }
            let isFinal = bool(first(payload, ["final", "isFinal", "done", "complete"])) ?? false
            let item = first(payload, ["itemId", "itemID", "item_id", "id", "turnId"])?.string
            return .transcript(speaker: speaker, text: String(text.prefix(8_000)), itemID: item, isFinal: isFinal, sessionID: session)
        case "mode":
            guard let mode = first(payload, ["mode", "state"])?.string?.lowercased() else { return nil }
            switch mode {
            case "active", "listening", "live": return .mode(standby: false, sessionID: session)
            case "standby", "idle", "paused": return .mode(standby: true, sessionID: session)
            default: return nil
            }
        case "ending":
            guard let session, !session.isEmpty else { return nil }
            return .ending(sessionID: session)
        case "ended", "end":
            let reason = first(payload, ["reason", "code"])?.string ?? "hangup"
            return .ended(endReason(reason), sessionID: session)
        case "attention":
            let kind = first(payload, ["kind", "type"])?.string?.lowercased() ?? "approval"
            if kind == "cleared" { return .attentionCleared(sessionID: session) }
            guard kind == "approval" || kind == "permission",
                  let agent = first(payload, ["agentId", "agentID", "agent_id", "agent"])?.string, !agent.isEmpty, agent.utf8.count <= 256 else { return nil }
            return .attention(agentID: agent, sessionID: session)
        case "summary_ready":
            guard let session, !session.isEmpty else { return nil }
            return .summaryReady(sessionID: session, messageID: first(payload, ["messageId", "messageID", "message_id"])?.string)
        default: return nil
        }
    }

    static func endReason(_ raw: String) -> CompanionVoiceEndReason {
        switch raw.lowercased() {
        case "hangup", "hang_up", "user": .hangup
        case "lifetime_cap", "lifetimecap", "expired", "timeout": .lifetimeCap
        case "revoked", "voice_off", "disabled": .revoked
        case "provider_error", "error": .providerError
        case "replaced": .replaced
        default: .other(String(raw.prefix(40)))
        }
    }

    private static func speaker(_ raw: String) -> CompanionVoiceSpeaker? {
        switch raw.lowercased() {
        case "person", "user", "human", "you", "input", "caller": .person
        case "voice", "assistant", "agent", "dispatcher", "ai", "output", "model": .voice
        default: nil
        }
    }

    private static func first(_ json: AnnexJSON, _ keys: [String]) -> AnnexJSON? {
        for key in keys { if let value = json[key], value != .null { return value } }
        return nil
    }
    private static func sdp(_ json: AnnexJSON) -> String? {
        // Some brokers nest `{type:"answer", sdp:"..."}`.
        json.string ?? json["sdp"]?.string
    }
    private static func bool(_ json: AnnexJSON?) -> Bool? {
        if case .bool(let value)? = json { return value }
        if let text = json?.string { return text == "true" }
        return nil
    }
    private static func date(_ json: AnnexJSON) -> Date? {
        if let text = json.string {
            let parser = ISO8601DateFormatter()
            parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return parser.date(from: text) ?? ISO8601DateFormatter().date(from: text)
        }
        // Epoch milliseconds or seconds.
        guard let number = json.int else { return nil }
        return Date(timeIntervalSince1970: number > 10_000_000_000 ? TimeInterval(number) / 1000 : TimeInterval(number))
    }
}

/// The live broker: the paired computer's authenticated request path, mapped through the wire adapter.
/// The local pairing incarnation a voice session started on. In memory only: never sent, persisted or logged,
/// and never derived from a credential.
nonisolated struct CompanionVoicePairingBinding: Hashable, Sendable {
    let hostID: String
    let incarnation: UUID
    /// The host's voice epoch: rotated when voice's binding is retired without a new registration installed.
    let epoch: UUID
}

@MainActor final class CompanionLiveVoiceBroker: CompanionVoiceBroker {
    nonisolated deinit {}
    private let binding: @MainActor (String) -> CompanionVoicePairingBinding?
    private let send: @MainActor (CompanionVoicePairingBinding, AnnexVoiceRoute, Data?) async throws -> AnnexHTTPResponse
    private let sendHeartbeat: (@MainActor (CompanionVoicePairingBinding, String, Int, Bool) async throws -> Void)?
    private nonisolated struct SessionKey: Hashable, Sendable { let hostID: String; let sessionID: String }
    /// The pairing each known session started on, newest last. Only that pairing may PUT, resume or DELETE it.
    private var sessions: [(key: SessionKey, binding: CompanionVoicePairingBinding)] = []
    /// Bounded pairing memory for ended sessions' after-call summary/transcript reads (only valid while that exact pairing stays current).
    private var afterCallSessions: [(key: SessionKey, binding: CompanionVoicePairingBinding)] = []
    /// Unacknowledged DELETEs, oldest first. Value-only and bounded, just like known sessions.
    private var pendingHangUps: [(key: SessionKey, binding: CompanionVoicePairingBinding)] = []
    private var startGeneration: [String: UInt64] = [:]
    private let clock: AnnexClock
    static let maximumSessions = 32
    static let pendingHangUpFlushBudget: Duration = .seconds(2)

    /// `binding(hostID)` is the pairing a new session would start on now. `send(binding, route, body)` goes
    /// through that pairing's own `AnnexTransport` and refuses at send time if the pairing was replaced.
    /// `heartbeat(binding, sessionID, seq, playbackDrained)` sends one `voice.heartbeat` on that pairing's event socket.
    init(binding: @escaping @MainActor (String) -> CompanionVoicePairingBinding?,
         clock: AnnexClock = .live,
         heartbeat: (@MainActor (CompanionVoicePairingBinding, String, Int, Bool) async throws -> Void)? = nil,
         send: @escaping @MainActor (CompanionVoicePairingBinding, AnnexVoiceRoute, Data?) async throws -> AnnexHTTPResponse) {
        self.binding = binding; self.clock = clock; self.send = send; self.sendHeartbeat = heartbeat
    }

    private func bound(_ hostID: String, _ sessionID: String) -> CompanionVoicePairingBinding? {
        sessions.last { $0.key == SessionKey(hostID: hostID, sessionID: sessionID) }?.binding
    }

    /// Group calls (#5189): the pairing a session this broker started is bound to. Its group routes go only over
    /// that pairing (the send checks it is still current).
    func pairing(hostID: String, sessionID: String) -> CompanionVoicePairingBinding? { bound(hostID, sessionID) }

    /// After-call records belong only to the pairing that started the session, while that exact pairing is still current.
    func afterCallPairing(hostID: String, sessionID: String) -> CompanionVoicePairingBinding? {
        let key = SessionKey(hostID: hostID, sessionID: sessionID)
        guard let recorded = afterCallSessions.last(where: { $0.key == key })?.binding,
              binding(hostID) == recorded else { return nil }
        return recorded
    }

    func invalidatePendingStarts(hostID: String) { startGeneration[hostID, default: 0] &+= 1 }

    func start(hostID: String, _ request: CompanionVoiceStartRequest) async throws -> CompanionVoiceSession {
        invalidatePendingStarts(hostID: hostID)
        let generation = startGeneration[hostID, default: 0]
        // Captured before sending: the session belongs to the pairing it was requested on, even if that
        // pairing is replaced while the answer is in flight. A resume must stay on its session's pairing.
        let current = binding(hostID)
        pendingHangUps.removeAll { $0.key.hostID == hostID && $0.binding != current }
        guard let current else { throw CompanionVoiceFailure.notPaired }
        if let previous = request.resumeOf, bound(hostID, previous) != current { throw CompanionVoiceFailure.notPaired }
        if request.resumeOf == nil {
            let pending = pendingHangUps.filter { $0.key.hostID == hostID && $0.binding == current }
            if !pending.isEmpty {
                // Structured cancellation joins both children: URLSession's cancellable DELETE cannot outlive
                // the flush or remove an unacknowledged entry after the budget has expired.
                await withTaskGroup(of: Void.self) { group in
                    group.addTask {
                        await self.flushHangUps(pending, hostID: hostID, pairing: current, generation: generation)
                    }
                    group.addTask { [clock] in try? await clock.sleep(Self.pendingHangUpFlushBudget) }
                    await group.next()
                    group.cancelAll()
                }
            }
            guard startGeneration[hostID] == generation, !Task.isCancelled else { throw CompanionVoiceFailure.network }
            guard binding(hostID) == current else { throw CompanionVoiceFailure.notPaired }
        }
        let response: AnnexHTTPResponse
        do { response = try await CompanionVoiceWire.negotiated(binding: current, request: request) { route, body in
            try await send(current, route, body)
        } }
        catch { throw CompanionVoiceWire.failure(from: error) }
        let session = try CompanionVoiceWire.session(from: response)
        if let previous = request.resumeOf { forget(hostID, previous) }
        let key = SessionKey(hostID: hostID, sessionID: session.sessionID)
        sessions.append((key, current))
        if sessions.count > Self.maximumSessions { sessions.removeFirst(sessions.count - Self.maximumSessions) }
        afterCallSessions.removeAll { $0.key == key }
        afterCallSessions.append((key, current))
        if afterCallSessions.count > Self.maximumSessions { afterCallSessions.removeFirst(afterCallSessions.count - Self.maximumSessions) }
        return session
    }

    private func flushHangUps(_ pending: [(key: SessionKey, binding: CompanionVoicePairingBinding)],
                              hostID: String, pairing: CompanionVoicePairingBinding, generation: UInt64) async {
        for item in pending {
            guard !Task.isCancelled, startGeneration[hostID] == generation else { return }
            if await sendHangUp(item.key, pairing: pairing) { return }
        }
    }

    func reoffer(hostID: String, sessionID: String, offerSDP: String) async throws -> String {
        guard let pairing = bound(hostID, sessionID) else { throw CompanionVoiceFailure.notPaired }
        let response: AnnexHTTPResponse
        do { response = try await send(pairing, .reoffer(sessionID: sessionID), CompanionVoiceWire.reofferBody(offerSDP: offerSDP)) }
        catch { throw CompanionVoiceWire.failure(from: error) }
        return try CompanionVoiceWire.answer(from: response)
    }

    /// Best effort and never retried, only for a session this broker started and only over its own pairing.
    func heartbeat(hostID: String, sessionID: String, seq: Int, playbackDrained: Bool) async {
        guard let pairing = bound(hostID, sessionID), let sendHeartbeat else { return }
        try? await sendHeartbeat(pairing, sessionID, seq, playbackDrained)
    }

    /// Best effort, and only over the pairing the session started on. A fresh start flushes transient
    /// failures on that same pairing; after a re-pair the computer's session lease ends the old call.
    func hangUp(hostID: String, sessionID: String) async {
        guard let pairing = bound(hostID, sessionID) else { return }
        forget(hostID, sessionID)
        let key = SessionKey(hostID: hostID, sessionID: sessionID)
        // Record before awaiting: a reconnect may start while this socket's DELETE is still stalled.
        pendingHangUps.append((key, pairing))
        if pendingHangUps.count > Self.maximumSessions { pendingHangUps.removeFirst(pendingHangUps.count - Self.maximumSessions) }
        await sendHangUp(key, pairing: pairing)
    }

    /// Returns true for a transient/unacknowledged attempt so pre-start cleanup fails fast.
    @discardableResult private func sendHangUp(_ key: SessionKey, pairing: CompanionVoicePairingBinding) async -> Bool {
        guard !Task.isCancelled else { return true }
        var retry = false
        if binding(key.hostID) == pairing {
            do {
                let response = try await send(pairing, .hangUp(sessionID: key.sessionID), nil)
                retry = response.status >= 500 || Task.isCancelled
            } catch {
                switch CompanionVoiceWire.failure(from: error) {
                case .notPaired, .requestRejected, .updateDesktop: break
                case .network: retry = true
                default:
                    if case AnnexTransportError.rejected(let status, _, _) = error { retry = status >= 500 }
                }
            }
        }
        if !retry || binding(key.hostID) != pairing {
            pendingHangUps.removeAll { $0.key == key && $0.binding == pairing }
            return false
        }
        return true
    }

    private func forget(_ hostID: String, _ sessionID: String) {
        sessions.removeAll { $0.key == SessionKey(hostID: hostID, sessionID: sessionID) }
    }
}

/// Live after-call summary and transcript reader over the paired host's `/api/v1/mobile/voice/session/{id}/summary`
/// and `/transcript` routes. Enforces pairing binding: a replacement pairing or unknown session fails closed with `.sessionGone`.
@MainActor final class CompanionLiveVoiceSummarySource: CompanionVoiceSummarySource {
    nonisolated deinit {}
    var isAvailable: Bool { true }
    private let pairing: @MainActor (String, String) -> CompanionVoicePairingBinding?
    private let send: @MainActor (CompanionVoicePairingBinding, AnnexVoiceRoute) async throws -> AnnexHTTPResponse

    init(pairing: @escaping @MainActor (String, String) -> CompanionVoicePairingBinding?,
         send: @escaping @MainActor (CompanionVoicePairingBinding, AnnexVoiceRoute) async throws -> AnnexHTTPResponse) {
        self.pairing = pairing
        self.send = send
    }

    func summary(hostID: String, sessionID: String) async throws -> CompanionVoiceSummaryStatus {
        guard let bound = pairing(hostID, sessionID) else { throw CompanionVoiceFailure.sessionGone }
        let response: AnnexHTTPResponse
        do { response = try await send(bound, .summary(sessionID: sessionID)) }
        catch {
            guard pairing(hostID, sessionID) == bound else { throw CompanionVoiceFailure.sessionGone }
            throw CompanionVoiceWire.failure(from: error)
        }
        guard pairing(hostID, sessionID) == bound else { throw CompanionVoiceFailure.sessionGone }
        return try CompanionVoiceWire.summary(from: response)
    }

    func transcript(hostID: String, sessionID: String, cursor: String?) async throws -> CompanionVoiceTranscriptPage {
        guard let bound = pairing(hostID, sessionID) else { throw CompanionVoiceFailure.sessionGone }
        let response: AnnexHTTPResponse
        do { response = try await send(bound, .transcript(sessionID: sessionID, cursor: cursor)) }
        catch {
            guard pairing(hostID, sessionID) == bound else { throw CompanionVoiceFailure.sessionGone }
            throw CompanionVoiceWire.failure(from: error)
        }
        guard pairing(hostID, sessionID) == bound else { throw CompanionVoiceFailure.sessionGone }
        return try CompanionVoiceWire.transcriptPage(from: response)
    }
}
