import Foundation

/// Lossless integers keep sequence numbers out of Double's rounding range.
nonisolated public enum AnnexJSON: Codable, Sendable, Equatable {
    case string(String), integer(Int64), number(Double), bool(Bool)
    case object([String: AnnexJSON]), array([AnnexJSON]), null
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        // The commonest kinds come first, because every wrong guess throws and that is most of the cost of a frame.
        // Whole numbers have to come before Double, which would round them.
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([String: AnnexJSON].self) { self = .object(v) }
        else if let v = try? c.decode(Int64.self) { self = .integer(v) }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode([AnnexJSON].self) { self = .array(v) }
        else { self = .number(try c.decode(Double.self)) }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let v): try c.encode(v)
        case .integer(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
    public subscript(_ key: String) -> AnnexJSON? {
        if case .object(let values) = self { values[key] } else { nil }
    }
    public var string: String? { if case .string(let v) = self { v } else { nil } }
    public var integer: Int64? { if case .integer(let v) = self { v } else { nil } }
    /// A whole number from either JSON number form. Nil for anything that isn't one or doesn't fit, so an
    /// out-of-range value like `1e300` reads as missing instead of trapping in `Int(_:)`.
    public var int: Int? {
        switch self {
        case .integer(let v): Int(exactly: v)
        case .number(let v) where v.isFinite && abs(v) <= 9_007_199_254_740_991: Int(v.rounded())
        default: nil
        }
    }
    public func decode<T: Decodable>(_ type: T.Type) throws -> T {
        try JSONDecoder().decode(type, from: JSONEncoder().encode(self))
    }
}

/// Existing Annex envelopes remain unchanged. Replay control metadata is at the
/// top level on desktop; accepting nested metadata also supports older fixtures.
nonisolated public struct AnnexEnvelope: Codable, Sendable, Equatable {
    public let type: String
    public let payload: AnnexJSON?
    public let seq: Int64?
    public let replayed: Bool?
    public let oldestAvailable: Int64?
    public let lastSeq: Int64?
    public let fromSeq: Int64?
    public let toSeq: Int64?
    public let count: Int?
    public let epoch: String?
    /// Optional outer W3C traceparent. Kept JSON-typed so malformed diagnostic
    /// metadata is ignored without rejecting a valid application envelope.
    public let tc: AnnexJSON?
    /// Local authenticated socket binding only. Never decoded from or encoded to wire data.
    public internal(set) var diagnosticBinding: AnnexTelemetryHandshake? = nil
    /// Local socket negotiation, never supplied by wire JSON.
    public var iconReferencesEnabled: Bool? = nil
    /// Capabilities epoch bound to this authenticated socket, never supplied by wire JSON.
    public var controlEpoch: String? = nil
    #if canImport(Darwin)
    /// Local numeric performance receipt; never decoded from or encoded to the wire.
    public var performanceReceipt: AnnexPerformanceReceipt? = nil
    #endif
    private enum CodingKeys: String, CodingKey {
        case type, payload, seq, replayed, oldestAvailable, lastSeq, fromSeq, toSeq, count, epoch, tc
    }

    public init(type: String, payload: AnnexJSON? = nil, seq: Int64? = nil, replayed: Bool? = nil, oldestAvailable: Int64? = nil, lastSeq: Int64? = nil, fromSeq: Int64? = nil, toSeq: Int64? = nil, count: Int? = nil, epoch: String? = nil, tc: AnnexJSON? = nil) {
        self.type = type; self.payload = payload; self.seq = seq; self.replayed = replayed
        self.oldestAvailable = oldestAvailable; self.lastSeq = lastSeq; self.fromSeq = fromSeq
        self.toSeq = toSeq; self.count = count; self.epoch = epoch; self.tc = tc
    }
    /// What a connection's events count from: a whole snapshot, or the first of the two tiers sent in its place.
    public var isBaseline: Bool { type == "snapshot" || type == Self.tier1Type }
    /// The two-tier snapshot's frames (`progressiveSnapshot` v1). See AnnexSync.swift.
    public static let tier1Type = "snapshot:tier1", tier2Type = "snapshot:tier2"
    public var snapshotSequence: Int64? { lastSeq ?? payload?["lastSeq"]?.integer }
    public var snapshotTruncated: AnnexSnapshotTruncation? {
        guard type == "snapshot" || type == Self.tier2Type, let value = payload?["snapshotTruncated"] else { return nil }
        return try? value.decode(AnnexSnapshotTruncation.self)
    }
    public var replayUpperBound: Int64? { toSeq ?? payload?["toSeq"]?.integer }
}

/// Omitted snapshot fields are unknown, not empty. Bytes describes the original frame.
nonisolated public struct AnnexSnapshotTruncation: Decodable, Sendable, Equatable {
    public let version: Int
    public let reason: String
    public let omitted: [String]
    public let bytes: Int64
}

nonisolated public enum AnnexConnectionState: Sendable, Equatable {
    case disconnected, connecting, connected, suspended
    case reconnecting(attempt: Int, delaySeconds: Double)
    /// The host is reachable but its response needs to change. Do not rediscover it
    /// and bypass this wait; an explicit reconnect can still try immediately.
    case retrying(attempt: Int, delaySeconds: Double, error: AnnexTransportError)
    case failed(AnnexTransportError)
}
nonisolated public enum AnnexResyncReason: String, Sendable { case replayGap, serverRestart, consumerTooSlow, sequenceGap, reconnected }
nonisolated public enum AnnexTransportEvent: Sendable, Equatable {
    case connection(AnnexConnectionState)
    case message(AnnexEnvelope)
    case resyncRequired(AnnexResyncReason)
    /// The connection continued from an earlier one's last event, with everything missed since. No snapshot follows.
    case resumed(AnnexResumption)
}

nonisolated public enum AnnexReadRoute: Sendable {
    case identity, status, projects, capabilities, network
    case chatContent(agentID: String, mediaRef: String?, filePath: String?)
    /// What a chat link names on the desktop (`chatLinks` v1): `href` is the link as the agent wrote it.
    case chatLink(agentID: String, href: String)
    case chatStat(agentID: String, paths: [String])
    case chat(agentID: String)
    case chatSessions(agentID: String)
    case chatHistory(agentID: String, sessionID: String?, beforeSeq: Int64?, limit: Int)
    /// A chat's events after `afterSeq` (`chatDelta` v1), or its recent ones when the desktop can't continue from there.
    case chatTail(agentID: String, sessionID: String, afterSeq: Int64, limit: Int)
    case agents(projectID: String)
    /// Every agent's live state in one read (`agentState` v1), for catching up after a reconnect.
    case agentState
    case sessions(agentID: String)
    case transcript(agentID: String, sessionID: String, offset: Int, limit: Int)
    /// What the New agent form offers for one project.
    case createOptions(projectID: String)
    /// One durable agent's settings, each with when it can change.
    case agentSettings(agentID: String)
    case helperRouting(projectID: String? = nil, agentID: String? = nil)
    case usageSummary(days: Int, refreshQuota: Bool)
    /// Settings > Dispatcher (`dispatcher.settings` v1). 404 `dispatcher_off` while it is off.
    case dispatcherSettings
    case handoffs(agentID: String, cursor: String? = nil, epoch: String)
    case handoffTargets(agentID: String, id: String? = nil, epoch: String)
    case groupRoles(groupID: String, epoch: String)
    case groupRoleOutcome(groupID: String, operation: String, epoch: String)
    /// The project root's branch and uncommitted files (`git status --porcelain`).
    case gitStatus(projectID: String)
    /// One file's text at HEAD (or in the index when `staged`) and in the working tree, for a read-only diff.
    case gitDiff(projectID: String, filePath: String, staged: Bool)
    /// The computer's Actions, and one action's retained runs. Read-only: the phone has no route that changes either.
    case actionsCatalog
    case actionHistory(actionID: String)
    /// Repository import receipts and their progress. Read-only.
    case projectImports
}

/// The voice broker routes on the paired computer. Only SDP travels here; the provider key stays
/// on the computer and audio goes from the phone straight to the voice service. Bodies are opaque to the
/// transport (the Companion voice wire adapter owns their shape) and are never logged or traced.
nonisolated public enum AnnexVoiceRoute: Sendable, Equatable {
    /// `POST /api/v1/mobile/voice/session`
    case start
    /// `PUT /api/v1/mobile/voice/session/{id}/offer`, an ICE-restart re-offer.
    case reoffer(sessionID: String)
    /// `DELETE /api/v1/mobile/voice/session/{id}`
    case hangUp(sessionID: String)
    /// `GET /api/v1/mobile/voice/session/{id}/summary`
    case summary(sessionID: String)
    /// `GET /api/v1/mobile/voice/session/{id}/transcript?cursor=`
    case transcript(sessionID: String, cursor: String?)
    /// `GET /api/v1/mobile/voice/catalog`: whether this computer can take a call now (#1061).
    case catalog
    /// The catalog with `?capabilities=provider_reason,group_call`: the provider reason and `availability.group`.
    case catalogWithProviderReason
    /// Group calls (voice-group-v1 §6), on the phone's own 1:1 session with this computer.
    /// `GET /api/v1/mobile/voice/group/hosts?sessionId=`
    case groupHosts(sessionID: String)
    /// `POST /api/v1/mobile/voice/group/prepare-add` `{sessionId, hostId}`
    case groupPrepareAdd
    /// `POST /api/v1/mobile/voice/group/add` `{consentId, offerSdp}`
    case groupAdd
    /// `GET /api/v1/mobile/voice/group/{callId}/snapshot`: the whole call.
    case groupSnapshot(callID: String)
    /// `POST /api/v1/mobile/voice/group/{callId}/control` `{action, legId?}`
    case groupControl(callID: String)

    public static let maximumBodyBytes = 64 * 1024
    public static let maximumResponseBytes = 128 * 1024
    /// A group snapshot pull carries the whole transcript: the phone keeps the newest 200 entries, each up to the
    /// desktop's 4,000-character delta cap (4 bytes per character at most), plus the rest of the snapshot.
    public static let maximumGroupSnapshotBytes = 4 * 1024 * 1024

    var method: String {
        switch self {
        case .start, .groupPrepareAdd, .groupAdd, .groupControl: "POST"
        case .reoffer: "PUT"
        case .hangUp: "DELETE"
        case .summary, .transcript, .catalog, .catalogWithProviderReason, .groupHosts, .groupSnapshot: "GET"
        }
    }
    var path: [String]? {
        let root = ["api", "v1", "mobile", "voice"]
        let session = root + ["session"], group = root + ["group"]
        switch self {
        case .start: return session
        case .reoffer(let id): return Self.validSessionID(id) ? session + [id, "offer"] : nil
        case .hangUp(let id): return Self.validSessionID(id) ? session + [id] : nil
        case .summary(let id): return Self.validSessionID(id) ? session + [id, "summary"] : nil
        case .transcript(let id, let cursor):
            guard Self.validSessionID(id) else { return nil }
            if let cursor, !Self.validCursor(cursor) { return nil }
            return session + [id, "transcript"]
        case .catalog, .catalogWithProviderReason: return root + ["catalog"]
        case .groupHosts(let id): return Self.validSessionID(id) ? group + ["hosts"] : nil
        case .groupPrepareAdd: return group + ["prepare-add"]
        case .groupAdd: return group + ["add"]
        case .groupSnapshot(let id): return Self.validSessionID(id) ? group + [id, "snapshot"] : nil
        case .groupControl(let id): return Self.validSessionID(id) ? group + [id, "control"] : nil
        }
    }
    var query: [URLQueryItem] {
        switch self {
        case .transcript(_, let cursor?): [URLQueryItem(name: "cursor", value: cursor)]
        case .catalogWithProviderReason: [URLQueryItem(name: "capabilities", value: "provider_reason,group_call")]
        case .groupHosts(let id): [URLQueryItem(name: "sessionId", value: id)]
        default: []
        }
    }
    var maximumResponseBytes: Int {
        if case .groupSnapshot = self { return Self.maximumGroupSnapshotBytes }
        return Self.maximumResponseBytes
    }
    static func validSessionID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 256 && id.unicodeScalars.allSatisfy { $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0) || "-_.:".unicodeScalars.contains($0)) }
            && id != "." && id != ".."
    }
    static func validCursor(_ cursor: String) -> Bool {
        !cursor.isEmpty && cursor.utf8.count <= 1024 && cursor.utf8.allSatisfy { (33...126).contains($0) }
    }
}

/// A gateway can implement this interface later without weakening direct-host trust.
nonisolated public protocol AnnexTransporting: Sendable {
    func agentArtifact(_ request: AnnexAgentArtifact.Request) async throws -> AnnexAgentArtifact.Reply
    func events() async -> AsyncThrowingStream<AnnexTransportEvent, Error>
    func connect() async throws
    /// As `connect()`, continuing from the last event the caller applied when the desktop can (`wsResume` v1). Nil, a
    /// point from another desktop run and an older desktop all start from a snapshot, as `connect()` always does.
    func connect(resumingFrom point: AnnexResumePoint?) async throws
    func disconnect() async
    func read(_ route: AnnexReadRoute) async throws -> AnnexJSON
    /// One read sent with the ETag of an answer the caller still holds.
    func read(_ route: AnnexReadRoute, ifNoneMatch etag: String?) async throws -> AnnexConditionalRead
    /// Content-only response bound, enforced by production IO while streaming, before JSON decoding.
    func read(_ route: AnnexReadRoute, maximumBytes: Int) async throws -> AnnexJSON
    func fullEvent(agentID: String, sessionID: String, sequence: Int64) async throws -> AnnexFullEvent
    func agentBuffer(agentID: String) async throws -> AnnexAgentBuffer
    func icon(kind: String, id: String, version: String, ifNoneMatch: String?) async throws -> AnnexHTTPResponse
    func execute(_ command: AnnexCommand) async throws -> AnnexCommandReceipt
    /// Read the original disposition only. This entry point must never submit or replay a POST.
    func recoverCommandReceipt(_ command: AnnexCommand) async throws -> AnnexCommandReceipt
    /// One human Save only. Its acknowledgement proves no outcome; recover by the original operation GET.
    func submitGroupRole(_ change: AnnexGroupRoleChange, epoch: String) async throws
    func revokeSessionPairing() async throws
    /// The last negotiated capabilities. Does not refresh or grant control.
    func negotiatedCapabilities() async -> AnnexCapabilities?
    func uploadFile(agentID: String, data: Data, filename: String) async throws -> AnnexFileAttachmentUpload
    /// Uploads one image's raw bytes for a later `chat.send`. Not idempotent: each call returns a new id.
    func upload(agentID: String, data: Data, mimeType: String) async throws -> AnnexAttachmentUpload
    /// Answers a Dispatcher helper's permission request (`agentState.dispatcherHelpers` v1). Helpers have no chat
    /// session or command routes, so this is its own POST rather than `chat.permission`.
    func respondToHelperPermission(agentID: String, requestID: String, allow: Bool) async throws
    /// Terminal frames and connection changes, on their own stream so a busy shell can't overflow `events()`.
    func terminalEvents() async -> AsyncStream<AnnexTerminalEvent>
    /// Sends one terminal message over the WebSocket. `pty:input` longer than the desktop's cap is split.
    func sendTerminal(_ frame: AnnexTerminalFrame) async throws
    /// Whether the desktop keeps a shell through a dropped connection and takes `pty:reattach-shell`. Nil while the
    /// answer isn't known (not connected, or capabilities not read yet), which is not "no".
    func desktopClientInfo() async -> AnnexPeerClientInfo?
    func supportsShellReattach() async -> Bool?
    /// One voice broker request with an opaque JSON body. Returns the raw response, including 4xx, for the caller to map.
    func voice(_ route: AnnexVoiceRoute, body: Data?) async throws -> AnnexHTTPResponse
    /// One managed-hook review request with an opaque JSON body. Returns the raw response, including 4xx, for the caller
    /// to map. Sent once: a chunk or content proof can't be replayed.
    func managedHooks(projectID: String, agentID: String, body: Data) async throws -> AnnexHTTPResponse
    /// One `voice.heartbeat` for a live voice session, over the paired event WebSocket. The host never answers.
    func sendVoiceHeartbeat(sessionID: String, seq: Int, playbackDrained: Bool) async throws
    /// The capability document this connection read just before opening its WebSocket, handed out once per
    /// connection so the first catalog refresh needn't read it again. Nil once taken, after the connection
    /// changed, or when the desktop's control epoch has moved since; the caller then reads it itself.
    /// Accepted window: a capability change that keeps the epoch, made between that pre-socket read and the first
    /// refresh, is missed by that refresh and shows on the next pass.
    func takeConnectCapabilities() async -> AnnexJSON?
    /// Whether the open socket still answers, within `timeout`, even before its first snapshot. False when there is none
    /// or it doesn't answer; one that doesn't answer is closed first, so its reconnect starts at once.
    /// Silence before the first snapshot counts as alive: the answer may be waiting behind the snapshot's download.
    func probeLiveness(timeout: Duration) async -> Bool
    /// The phone's current network path. Offline pauses reconnecting; its return, or a move to another
    /// interface, acts at once instead of waiting for a retry delay or a missed heartbeat.
    func updateNetworkPath(_ path: AnnexNetworkPathSnapshot) async
    /// The app is leaving the screen: asks the desktop to hold this phone's events and keep its session for `duration`
    /// (the desktop's default when nil), even if the socket drops (`backgroundLease` v1). False when it wasn't asked.
    @discardableResult func beginBackgroundLease(_ duration: Duration?) async -> Bool
    /// The app is back and the socket may still be open: asks for the events held meanwhile, which arrive as `resumed`.
    /// False when there is no open connection to continue; its reconnect catches up instead.
    @discardableResult func resumeForeground() async -> Bool
}

nonisolated public extension AnnexTransporting {
    func agentArtifact(_ request: AnnexAgentArtifact.Request) async throws -> AnnexAgentArtifact.Reply {
        throw AnnexTransportError.unsupportedCapability("agentArtifacts")
    }
    /// Nil means the paired Desktop has no Usage Summary route.
    func readUsageSummary(days: Int, refreshQuota: Bool) async throws -> AnnexJSON? {
        guard days == 1 || days == 7 else { throw AnnexTransportError.invalidEndpoint }
        do { return try await read(.usageSummary(days: days, refreshQuota: refreshQuota)) }
        catch AnnexTransportError.rejected(404, _, _) { return nil }
    }
    func read(_ route: AnnexReadRoute, maximumBytes: Int) async throws -> AnnexJSON { throw AnnexTransportError.unsupportedCapability("bounded-content-read") }
    func submitGroupRole(_ change: AnnexGroupRoleChange, epoch: String) async throws { throw AnnexTransportError.unsupportedCapability("groupRoles") }
    func recoverCommandReceipt(_ command: AnnexCommand) async throws -> AnnexCommandReceipt { throw AnnexTransportError.commandOutcomeUnknown(commandID: command.commandID) }
    func desktopClientInfo() async -> AnnexPeerClientInfo? { nil }
    func takeConnectCapabilities() async -> AnnexJSON? { nil }
    /// Not known to be alive.
    func probeLiveness(timeout: Duration) async -> Bool { false }
    func updateNetworkPath(_ path: AnnexNetworkPathSnapshot) async {}
    func connect(resumingFrom point: AnnexResumePoint?) async throws { try await connect() }
    func read(_ route: AnnexReadRoute, ifNoneMatch etag: String?) async throws -> AnnexConditionalRead { .init(value: try await read(route), etag: nil) }
    func beginBackgroundLease(_ duration: Duration?) async -> Bool { false }
    func resumeForeground() async -> Bool { false }
    func fullEvent(agentID: String, sessionID: String, sequence: Int64) async throws -> AnnexFullEvent { throw AnnexTransportError.unsupportedCapability("fullEvents") }
    func agentBuffer(agentID: String) async throws -> AnnexAgentBuffer { throw AnnexTransportError.unsupportedCapability("agent-buffer") }
    func icon(kind: String, id: String, version: String, ifNoneMatch: String? = nil) async throws -> AnnexHTTPResponse { throw AnnexTransportError.unsupportedCapability("iconRefs") }
    func revokeSessionPairing() async throws { throw AnnexTransportError.unsupportedCapability("session-revocation") }
    func negotiatedCapabilities() async -> AnnexCapabilities? { nil }
    func uploadFile(agentID: String, data: Data, filename: String) async throws -> AnnexFileAttachmentUpload {
        throw AnnexTransportError.unsupportedCapability("fileAttachments")
    }
    func upload(agentID: String, data: Data, mimeType: String) async throws -> AnnexAttachmentUpload { throw AnnexTransportError.unsupportedCapability("attachments") }
    func respondToHelperPermission(agentID: String, requestID: String, allow: Bool) async throws { throw AnnexTransportError.unsupportedCapability("dispatcherHelpers") }
    func terminalEvents() async -> AsyncStream<AnnexTerminalEvent> { AsyncStream { $0.finish() } }
    func sendTerminal(_ frame: AnnexTerminalFrame) async throws { throw AnnexTransportError.unsupportedCapability("terminal") }
    func supportsShellReattach() async -> Bool? { false }
    func voice(_ route: AnnexVoiceRoute, body: Data?) async throws -> AnnexHTTPResponse { throw AnnexTransportError.unsupportedCapability("voice") }
    func managedHooks(projectID: String, agentID: String, body: Data) async throws -> AnnexHTTPResponse { throw AnnexTransportError.unsupportedCapability("managed-hooks") }
    func sendVoiceHeartbeat(sessionID: String, seq: Int, playbackDrained: Bool) async throws { throw AnnexTransportError.unsupportedCapability("voice") }
    func sendVoiceHeartbeat(sessionID: String, seq: Int) async throws { try await sendVoiceHeartbeat(sessionID: sessionID, seq: seq, playbackDrained: false) }
}

/// `{"type":"voice.heartbeat","payload":{"type":"voice.heartbeat","sessionId":…,"seq":…}}` (plus optional
/// `"playbackDrained":true` on the single post-goodbye drain beat; any other key makes the host ignore the frame).
/// Desktop contract voice-broker-v1 §7 + #1062.
nonisolated enum AnnexVoiceHeartbeat {
    static let type = "voice.heartbeat"
    /// The host's range for `seq`.
    static let seqRange = 1...2_147_483_647

    /// Nil for a value the host would not count: `seq` outside its range or a session id that isn't a plain token.
    static func frame(sessionID: String, seq: Int, playbackDrained: Bool = false) -> Data? {
        guard seqRange.contains(seq), (1...128).contains(sessionID.utf8.count),
              sessionID.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-") })
        else { return nil }
        var body: [String: AnnexJSON] = ["type": .string(type), "sessionId": .string(sessionID), "seq": .integer(Int64(seq))]
        if playbackDrained { body["playbackDrained"] = .bool(true) }
        return try? JSONEncoder().encode(AnnexJSON.object(["type": .string(type), "payload": .object(body)]))
    }
}

nonisolated extension AnnexReadRoute {
    /// Routes worth asking "has this changed?" about: read again on every reconnect or refresh, and small enough to keep.
    var isConditional: Bool {
        switch self {
        case .capabilities, .network, .projects, .agents, .helperRouting, .agentSettings: true
        default: false
        }
    }
    var workflowEpoch: String? {
        switch self {
        case .handoffs(_, _, let epoch), .handoffTargets(_, _, let epoch), .groupRoles(_, let epoch), .groupRoleOutcome(_, _, let epoch): epoch
        default: nil
        }
    }
    /// The path components for one action's history; the endpoint percent-encodes each, so an ID with `/`, `?` or `#`
    /// stays one component. The desktop accepts IDs of 1 to 200 characters.
    static func actionHistoryPath(_ actionID: String) throws -> [String] {
        guard !actionID.isEmpty, actionID.utf16.count <= 200 else { throw AnnexTransportError.invalidEndpoint }
        return ["api", "v1", "actions", "history", actionID]
    }
    var workflowResponseLimit: Int? {
        switch self {
        case .handoffs, .handoffTargets: 2_097_152
        case .groupRoles, .groupRoleOutcome: 262_144
        case .actionsCatalog, .actionHistory: 3_145_728
        default: nil
        }
    }
}
