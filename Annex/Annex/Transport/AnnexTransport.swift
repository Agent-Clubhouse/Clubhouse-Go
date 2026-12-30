import Foundation

/// One actor per verified host. No offline mutation queue and no automatic
/// mutation retries: a disconnected response may have already changed the host.
public actor AnnexTransport: AnnexTransporting {
    public nonisolated let host: TrustedAnnexHost
    private let io: any AnnexIO
    private let telemetry: AnnexTelemetry
    private let credentials: any AnnexCredentialStore
    private let backoff: AnnexBackoff
    private let eventCapacity: Int
    private let clock: AnnexClock
    private let commandCapacity: Int
    private var subscribers: [UUID: AsyncThrowingStream<AnnexTransportEvent, Error>.Continuation] = [:]
    private var terminalSubscribers: [UUID: AsyncStream<AnnexTerminalEvent>.Continuation] = [:]
    private var loop: Task<Void, Never>?
    private var connectionDiagnostic: AnnexDiagnosticSpan?
    private var telemetryBinding: AnnexTelemetryHandshake?
    private var telemetryHello: (request: AnnexTelemetryHandshake.Request, span: AnnexDiagnosticSpan)?
    private var telemetryDeadline: Task<Void, Never>?
    private var socket: (any AnnexWebSocket)?
    private var socketControlEpoch: String?
    private var generation = UUID()
    private var state: AnnexConnectionState = .disconnected
    private var serverClient: AnnexPeerClientInfo?
    public func desktopClientInfo() async -> AnnexPeerClientInfo? { capabilities?.client ?? serverClient }
    private var capabilities: AnnexCapabilities?
    /// The capability document `run` read for the connection of `generation`; see `takeConnectCapabilities`.
    private var connectCapabilities: (generation: UUID, epoch: String, value: AnnexJSON)?
    private var fullEventReviews: [String: FullEventReview] = [:]
    private struct FullEventReview { let agent: String; let session: String; let request: String; let epoch: String; let generation: UUID }
    private var cursor = AnnexReplayCursor()
    private var socketUsesIconRefs = false
    private var awaitingFirstSnapshot = false
    /// Tells one opened socket from the next; the retry loop replaces them without a new `generation`.
    private var socketOpens = 0
    private var connectedSince: Date?
    private var snapshotFailureDeadline: Task<Void, Never>?
    private var droppedBeforeSnapshot = false
    private var awaitingInitialReplay = false
    private var initialReplayDeadline: Task<Void, Never>?
    private var terminalInputBatches: [String: UUID] = [:]
    /// One command is on the wire per computer. Later ones wait their turn in arrival order (#858).
    private var commandBusy = false
    private var commandQueue: [(id: UUID, turn: CheckedContinuation<Void, any Error>)] = []
    var waitingCommandCount: Int { commandQueue.count }
    private struct CommandRecord {
        let digest: String
        let admittedAt: Date
        let expiresAt: Date
        var receipt: AnnexCommandReceipt?
        /// A reply from another epoch retires this command's recovery lifetime too.
        var recoveryAllowed = true
    }
    private struct CommandKey: Hashable { let epoch: String; let id: String }
    private var commands: [CommandKey: CommandRecord] = [:]
    private var networkPath: AnnexNetworkPathSnapshot?
    /// Failed attempts since the last healthy connection, for the current `loop`.
    private var retryAttempt = 0
    /// What the retry loop is waiting on: its delay, or a usable network. Ending either wakes it.
    private var retryDelay: Task<Void, Never>?
    private var pathReturn: AsyncStream<Void>.Continuation?
    /// This host's identity document was checked over its pinned certificate. The pin is enforced on every TLS
    /// handshake, and this transport's host and pin never change, so a reconnect needn't read it again.
    private var verifiedPinnedIdentity = false
    private struct CachedDocument { let etag: String; let value: AnnexJSON }
    /// The last answer for each conditional route, sent back as `If-None-Match`. In memory only.
    private var documents: [[String]: CachedDocument] = [:]
    private static let documentCapacity = 64
    private static let capabilitiesPath = ["api", "v1", "mobile", "capabilities"]
    /// Names this phone's session to the desktop, so a new socket finds the lease an earlier one left. One per
    /// transport, so a new pairing never shares it.
    private let syncSessionID = "go-" + UUID().uuidString.lowercased()
    /// What a new socket needs to continue from `cursor` instead of a snapshot: the desktop run it was talking to, as
    /// that run described itself. Set only once a connection has its baseline, and dropped when anything about it is in doubt.
    private struct ResumeBase { var capabilities: AnnexCapabilities; var document: AnnexJSON; var etag: String? }
    private var resumeBase: ResumeBase?
    /// The answer that produced `capabilities`.
    private var capabilitiesDocument: AnnexJSON?
    private var resumeExchange: AnnexResumeExchange?
    private var resumeDeadline: Task<Void, Never>?
    /// Ends the current socket with a named failure rather than the cancellation that closing it would report.
    private var connectionFailure: AsyncThrowingStream<Void, Error>.Continuation?
    /// A resume that ends in a snapshot still has to tell the consumer it reconnected.
    private var announcesReconnect = false
    /// The desktop said which run it is on this socket, but not yet what it supports: take the epoch of the next
    /// capability document as this socket's own.
    private var adoptsControlEpoch = false
    /// The last sequences sent out on `events()` and as terminal output, which a resume must neither skip nor repeat.
    private var deliveredSequence: Int64?
    private var terminalSequence: Int64?
    /// This socket asked for a cold snapshot in two tiers. Without it their frames mean nothing here.
    private var socketIsProgressive = false
    /// The Tier 1 this socket's events count from, until its Tier 2 completes it. Meanwhile there is no `resumeBase`:
    /// continuing from an event would skip Tier 2 for good, so a socket lost in between starts from both again.
    private var awaitedTier2: String?
    /// Heartbeat intervals and pong timeouts (#1425). Foreground steady-state uses a shorter cadence
    /// so a silent dead socket is detected in ~10–15 s; background and mid-catchup keep the 20 s / 10 s
    /// timings so neither background wakeups nor slow snapshots/replays are perturbed.
    public static let foregroundHeartbeatInterval: Duration = .seconds(10)
    public static let foregroundPingTimeout: Duration = .seconds(5)
    public static let backgroundHeartbeatInterval: Duration = .seconds(20)
    public static let backgroundPingTimeout: Duration = .seconds(10)

    /// `client:backgrounding` went out on this socket and `client:foreground` hasn't.
    private var isParked = false
    private var leaseIsAcknowledged = false
    /// Whether the app is currently backgrounded (grace window), independent of desktop `backgroundLease` support.
    private var isInBackground = false
    private var heartbeatSleep: Task<Void, Error>?
    private var heartbeatSleepID: UUID?

    public init(host: TrustedAnnexHost, credentials: any AnnexCredentialStore, clientIdentity: AnnexClientIdentity? = nil,
                io: (any AnnexIO)? = nil, eventCapacity: Int = 256, commandCapacity: Int = 256, backoff: AnnexBackoff = AnnexBackoff(), telemetry: AnnexTelemetry = .shared, clock: AnnexClock = .live) {
        self.telemetry = telemetry; self.clock = clock
        self.host = host; self.credentials = credentials; self.io = io ?? PinnedAnnexIO(host: host, clientIdentity: clientIdentity, telemetry: telemetry, clock: clock)
        self.eventCapacity = max(1, eventCapacity); self.commandCapacity = max(1, commandCapacity); self.backoff = backoff
    }

    public func events() -> AsyncThrowingStream<AnnexTransportEvent, Error> {
        let id = UUID()
        let (stream, continuation) = AsyncThrowingStream<AnnexTransportEvent, Error>.makeStream(bufferingPolicy: .bufferingOldest(eventCapacity))
        guard subscribers.count < 16 else {
            continuation.finish(throwing: AnnexTransportError.queueOverflow)
            return stream
        }
        subscribers[id] = continuation
        continuation.yield(.connection(state))
        continuation.onTermination = { [weak self] _ in Task { await self?.removeSubscriber(id) } }
        return stream
    }
    private func removeSubscriber(_ id: UUID) { subscribers.removeValue(forKey: id) }
    private func emit(_ event: AnnexTransportEvent) {
        for (id, continuation) in subscribers {
            switch continuation.yield(event) {
            case .dropped:
                telemetry.record(.replay, event: .overflow)
                // No silent loss of permissions/tool deltas. Consumer must resnapshot.
                continuation.finish(throwing: AnnexTransportError.queueOverflow)
                subscribers.removeValue(forKey: id)
            case .terminated: subscribers.removeValue(forKey: id)
            case .enqueued: break
            @unknown default: break
            }
        }
    }
    private func transition(_ state: AnnexConnectionState) { self.state = state; emit(.connection(state)); emitTerminal(.connection(state)) }

    /// Shell output can arrive far faster than chat, so terminals get their own, deeper stream. A terminal that
    /// falls behind is finished rather than shown with gaps; it opens again from a fresh spawn or snapshot.
    public func terminalEvents() async -> AsyncStream<AnnexTerminalEvent> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<AnnexTerminalEvent>.makeStream(bufferingPolicy: .bufferingOldest(4096))
        terminalSubscribers[id] = continuation
        continuation.yield(.connection(state))
        continuation.onTermination = { [weak self] _ in Task { await self?.removeTerminalSubscriber(id) } }
        return stream
    }
    private func removeTerminalSubscriber(_ id: UUID) { terminalSubscribers.removeValue(forKey: id) }
    private func emitTerminal(_ event: AnnexTerminalEvent) {
        for (id, continuation) in terminalSubscribers {
            switch continuation.yield(event) {
            case .dropped:
                continuation.finish()
                terminalSubscribers.removeValue(forKey: id)
            case .terminated: terminalSubscribers.removeValue(forKey: id)
            case .enqueued: break
            @unknown default: break
            }
        }
    }
    /// `pty:*` messages and the errors that answer them.
    static func isTerminalFrame(_ envelope: AnnexEnvelope) -> Bool {
        envelope.type.hasPrefix("pty:") || (envelope.type == "error" && envelope.payload?["op"]?.string?.hasPrefix("pty:") == true)
    }

    public func takeConnectCapabilities() async -> AnnexJSON? {
        defer { connectCapabilities = nil }
        guard let taken = connectCapabilities, taken.generation == generation, socket != nil,
              capabilities?.epoch == taken.epoch else { return nil }
        return taken.value
    }
    public func supportsShellReattach() async -> Bool? {
        guard state == .connected, let capabilities else { return nil }
        return capabilities.supportsShellReattach
    }

    /// Terminal messages are mTLS-only on the desktop, like commands, and need its `terminal` capability.
    public func sendTerminal(_ frame: AnnexTerminalFrame) async throws {
        guard let capabilities, capabilities.supportsTerminal, let terminal = capabilities.terminal else {
            throw AnnexTransportError.unsupportedCapability("terminal")
        }
        if case .reattachShell = frame, !capabilities.supportsShellReattach { throw AnnexTransportError.unsupportedCapability("shellReattach") }
        guard state == .connected, let socket else { throw AnnexTransportError.disconnected }
        if case .input(let id, let data) = frame {
            // Include the id, envelope, quotes and JSON escaping in the 64 KiB wire budget.
            let overhead = try AnnexTerminalFrame.input(id: id, data: "").encoded().count - 2
            guard overhead + 8 <= 65_536 else {
                throw AnnexTransportError.rejected(status: 413, code: "terminal_input_too_large")
            }
            let batch = UUID(), connection = generation
            terminalInputBatches[id] = batch
            defer { if terminalInputBatches[id] == batch { terminalInputBatches.removeValue(forKey: id) } }
            for chunk in AnnexTerminalInput.chunks(data, maxLength: terminal.maxInputLength, maxEncodedBytes: 65_536 - overhead) {
                try Task.checkCancellation()
                guard generation == connection, state == .connected else { throw AnnexTransportError.disconnected }
                guard terminalInputBatches[id] == batch else {
                    throw AnnexTransportError.rejected(status: 400, code: "terminal_input_rejected")
                }
                try await socket.send(AnnexTerminalFrame.input(id: id, data: chunk).encoded())
            }
        } else {
            try await socket.send(frame.encoded())
        }
    }

    public func connect() async throws { try await connect(resumingFrom: nil) }
    public func connect(resumingFrom point: AnnexResumePoint?) async throws {
        return try await telemetry.measure(.connection) {
            guard loop == nil else { return }
            let requestedGeneration = generation
            guard try await credentials.credential(for: host.hostID) != nil else { throw AnnexTransportError.credentialMissing }
            guard loop == nil, generation == requestedGeneration else { return }
            try Task.checkCancellation()
            if let point, point.sequence >= 0, point.epoch == resumeBase?.capabilities.epoch,
               let last = cursor.lastSequence, point.sequence <= last {
                cursor.rewind(to: point.sequence)
            } else { resumeBase = nil }
            beginConnection()

        }
    }
    private func beginConnection() {
        generation = UUID()
        retryAttempt = 0
        isInBackground = false
        let current = generation
        transition(.connecting)
        loop = Task { [weak self] in await self?.run(generation: current) }
    }
    public func disconnect() async {
        #if DEBUG
        telemetry.record(.disconnect, event: .disconnectStarted)
        defer { telemetry.record(.disconnect, event: .disconnectCompleted) }
        #endif
        let oldSocket = stopConnection()
        await oldSocket?.close()
    }
    private func stopConnection() -> (any AnnexWebSocket)? {
        telemetry.record(.disconnect)
        endTelemetryHello(.cancelled)
        telemetryBinding = nil
        connectionDiagnostic?.fail(.cancelled); connectionDiagnostic?.end(); connectionDiagnostic = nil
        generation = UUID()
        // Commands still waiting were never sent, and must not follow a later connection.
        let waiting = commandQueue; commandQueue.removeAll()
        for command in waiting { command.turn.resume(throwing: AnnexTransportError.commandNotSent) }
        loop?.cancel(); loop = nil
        retryDelay = nil; pathReturn = nil // Cancelling the loop ended both waits.
        forgetDocuments(keepingCapabilities: true)
        let oldSocket = socket; socket = nil
        socketControlEpoch = nil
        endResumeExchange(); isParked = false; awaitedTier2 = nil
        isInBackground = false
        heartbeatSleep?.cancel(); heartbeatSleep = nil; heartbeatSleepID = nil
        fullEventReviews.removeAll()
        serverClient = nil
        capabilities = nil
        awaitingFirstSnapshot = false
        connectedSince = nil
        snapshotFailureDeadline?.cancel(); snapshotFailureDeadline = nil
        initialReplayDeadline?.cancel(); initialReplayDeadline = nil
        droppedBeforeSnapshot = false; awaitingInitialReplay = false
        transition(.disconnected)
        return oldSocket
    }

    private func authorizedRequest(path: [String], query: [URLQueryItem] = [], encodedQuery: String? = nil, webSocket: Bool = false) async throws -> URLRequest {
        guard let credential = try await credentials.credential(for: host.hostID) else { throw AnnexTransportError.credentialMissing }
        var request = URLRequest(url: try host.endpoint.url(path: path, query: query, encodedQuery: encodedQuery, webSocket: webSocket))
        request.setValue(AnnexClientInfo.currentHeader(), forHTTPHeaderField: AnnexClientInfo.headerName)
        request.setValue(AnnexClientInfo.approvalFeatures, forHTTPHeaderField: AnnexClientInfo.approvalFeaturesHeaderName)
        request.setValue("Bearer \(credential.bearerToken)", forHTTPHeaderField: "Authorization")
        if telemetry.isEnabled, let telemetryBinding {
            telemetryBinding.annotate(AnnexTelemetry.current)
        }
        return request
    }
    /// One pinned request. No retry or command replay for worksheet writes or comments.
    public func agentArtifact(_ operation: AnnexAgentArtifact.Request) async throws -> AnnexAgentArtifact.Reply {
        func supports(_ capabilities: AnnexCapabilities?) -> Bool {
            (operation.usesComments ? capabilities?.supportsAgentArtifactComments : capabilities?.supportsAgentArtifacts) == true
        }
        guard let witness = capabilities, supports(witness) else {
            throw AnnexTransportError.unsupportedCapability(operation.usesComments ? "agentArtifactComments" : "agentArtifacts")
        }
        let current = generation
        let route = try operation.route()
        var request = try await authorizedRequest(path: route.path, query: route.query)
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let etag = route.etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        if let body = route.body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        func checkAuthority() throws {
            try Task.checkCancellation()
            guard generation == current, capabilities?.epoch == witness.epoch,
                  supports(capabilities) else { throw AnnexTransportError.disconnected }
        }
        try checkAuthority()
        let response = try await route.asset
            ? io.performArtifactAsset(request, maximumBytes: route.maximumBytes)
            : io.perform(request, maximumBytes: route.maximumBytes)
        try checkAuthority()
        guard response.data.count <= route.maximumBytes else { throw AnnexTransportError.responseTooLarge }
        return try operation.decode(response)
    }

    /// Icon reads have their own smaller streaming budget; REST/WS defaults remain unchanged.
    public func icon(kind: String, id: String, version: String, ifNoneMatch: String? = nil) async throws -> AnnexHTTPResponse {
        guard socketUsesIconRefs, ["agent", "project"].contains(kind), !id.isEmpty,
              version.count == 64, version.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw AnnexTransportError.unsupportedCapability("iconRefs") }
        var request = try await authorizedRequest(path: ["api", "v1", "icons", kind, id], query: [.init(name: "v", value: version)])
        if let ifNoneMatch { request.setValue(ifNoneMatch, forHTTPHeaderField: "If-None-Match") }
        return try await io.perform(request, maximumBytes: 72 * 1024)
    }

    public func agentBuffer(agentID: String) async throws -> AnnexAgentBuffer {
        guard !agentID.isEmpty else { throw AnnexTransportError.invalidEndpoint }
        let current = generation
        var request = try await authorizedRequest(path: ["api", "v1", "agents", agentID, "buffer"])
        request.timeoutInterval = 10
        let response = try await io.perform(request, maximumBytes: AnnexAgentBuffer.maximumBytes)
        try Task.checkCancellation()
        guard generation == current else { throw AnnexTransportError.disconnected }
        return try AnnexAgentBuffer(response: response)
    }

    public func fullEvent(agentID: String, sessionID: String, sequence: Int64) async throws -> AnnexFullEvent {
        guard let capabilities, capabilities.controlAvailable == true, capabilities.supportsFullEvents,
              let feature = capabilities.fullEvents else { throw AnnexTransportError.unsupportedCapability("fullEvents") }
        guard !agentID.isEmpty, !sessionID.isEmpty, sessionID.utf16.count <= 256, sequence > 0 else { throw AnnexTransportError.invalidEndpoint }
        let current = generation
        let request = try await authorizedRequest(path: ["api", "v1", "mobile", "agents", agentID, "chat", "events", String(sequence)],
                                                  query: [.init(name: "sessionId", value: sessionID)])
        guard current == generation else { throw AnnexTransportError.disconnected }
        let response = try await io.performFullEvent(request, maximumBytes: feature.maximumBytes)
        guard current == generation, self.capabilities?.epoch == capabilities.epoch else { throw AnnexTransportError.disconnected }
        guard (200...299).contains(response.status) else { throw AnnexHTTPValidation.error(response) }
        guard response.data.count <= min(feature.maximumBytes, AnnexFullEvent.maximumBytes) else { throw AnnexTransportError.responseTooLarge }
        let full = try AnnexFullEvent(data: response.data, agentID: agentID, sessionID: sessionID, sequence: sequence)
        if full.event["type"]?.string == "permission_request", let id = full.event["data"]?["requestId"]?.string {
            // Bounded, device-local and never persisted or shared across transport registrations.
            if fullEventReviews.count >= 128 { fullEventReviews.removeAll() }
            fullEventReviews[full.digest] = .init(agent: agentID, session: sessionID, request: id, epoch: capabilities.epoch, generation: current)
        }
        return full
    }

    public func read(_ route: AnnexReadRoute) async throws -> AnnexJSON {
        try await readResponse(route, maximumBytes: nil).document
    }
    public func read(_ route: AnnexReadRoute, ifNoneMatch etag: String?) async throws -> AnnexConditionalRead {
        try await readResponse(route, maximumBytes: nil, validator: etag)
    }
    /// A read the connection itself waits on. A dead route gives up well before the general 30 s request timeout.
    private func connectRead(_ route: AnnexReadRoute) async throws -> AnnexJSON {
        try await readResponse(route, maximumBytes: nil, timeout: networkPath?.isConstrained == true ? 15 : 8).document
    }
    public func read(_ route: AnnexReadRoute, maximumBytes: Int) async throws -> AnnexJSON {
        guard case .chatContent = route, maximumBytes > 0 else { throw AnnexTransportError.invalidEndpoint }
        return try await readResponse(route, maximumBytes: maximumBytes).document
    }
    private func readResponse(_ route: AnnexReadRoute, maximumBytes: Int?, timeout: TimeInterval? = nil, validator: String? = nil) async throws -> AnnexConditionalRead {
        let scope = AnnexDetailedPerformanceAdmission.beginNetwork(route.localPerformanceEndpoint)
        do {
            let value = try await readResponseMeasured(route, maximumBytes: maximumBytes, timeout: timeout, validator: validator)
            AnnexDetailedPerformanceAdmission.finishNetwork(scope, phase: .completed)
            return value
        } catch {
            AnnexDetailedPerformanceAdmission.finishNetwork(scope, phase: error is CancellationError ? .cancelled : .failed)
            throw error
        }
    }
    private func readResponseMeasured(_ route: AnnexReadRoute, maximumBytes: Int?, timeout: TimeInterval?, validator: String?) async throws -> AnnexConditionalRead {
        return try await telemetry.measure(route.diagnosticOperation) {
            let requestedGeneration = generation
            let path: [String]; var query: [URLQueryItem] = []; var encodedQuery: String?
            switch route {
            case .identity: path = ["api", "v1", "identity"]
            case .status: path = ["api", "v1", "status"]
            case .projects: path = ["api", "v1", "projects"]
            case .network: path = ["api", "v1", "mobile", "network"]
            case .capabilities: path = Self.capabilitiesPath
            case .chatContent(let agent, let reference, let file):
                guard (reference != nil) != (file != nil) else { throw AnnexTransportError.invalidEndpoint }
                path = ["api", "v1", "mobile", "agents", agent, "content"]
                if let reference { query = [.init(name: "mediaRef", value: reference)] }
                if let file { query = [.init(name: "path", value: file)] }
            case .chatStat(let agent, let paths):
                guard !paths.isEmpty, paths.count <= 200, paths.allSatisfy({ !$0.isEmpty && $0.utf16.count <= 1024 }) else { throw AnnexTransportError.invalidEndpoint }
                path = ["api", "v1", "mobile", "agents", agent, "stat"]
                query = paths.map { URLQueryItem(name: "path", value: $0) }
            case .chatLink(let agent, let href):
                guard !href.isEmpty else { throw AnnexTransportError.invalidEndpoint }
                path = ["api", "v1", "mobile", "agents", agent, "link"]
                encodedQuery = "href=" + AnnexEndpoint.uriComponent(href)
            case .chat(let agent): path = ["api", "v1", "mobile", "agents", agent, "chat"]
            case .chatSessions(let agent): path = ["api", "v1", "mobile", "agents", agent, "chat", "sessions"]
            case .chatHistory(let agent, let session, let before, let limit):
                path = ["api", "v1", "mobile", "agents", agent, "chat"]
                query = [URLQueryItem(name: "limit", value: String(min(2000, max(1, limit))))]
                if let session { query.append(URLQueryItem(name: "sessionId", value: session)) }
                if let before { query.append(URLQueryItem(name: "beforeSeq", value: String(max(1, before)))) }
            case .chatTail(let agent, let session, let after, let limit):
                guard !session.isEmpty, after >= 0 else { throw AnnexTransportError.invalidEndpoint }
                path = ["api", "v1", "mobile", "agents", agent, "chat"]
                query = [.init(name: "sessionId", value: session), .init(name: "afterSeq", value: String(after)),
                         .init(name: "limit", value: String(min(2000, max(1, limit))))]
            case .agents(let project): path = ["api", "v1", "projects", project, "agents"]
            case .agentState: path = ["api", "v1", "mobile", "agents", "state"]
            case .sessions(let agent): path = ["api", "v1", "agents", agent, "sessions"]
            case .transcript(let agent, let session, let offset, let limit):
                path = ["api", "v1", "agents", agent, "sessions", session, "transcript"]
                query = [URLQueryItem(name: "offset", value: String(max(0, offset))), URLQueryItem(name: "limit", value: String(min(500, max(1, limit))))]
            case .createOptions(let project): path = ["api", "v1", "mobile", "projects", project, "create-options"]
            case .agentSettings(let agent): path = ["api", "v1", "mobile", "agents", agent, "settings"]
            case .helperRouting(let project, let agent):
                path = ["api", "v1", "mobile", "helper-routing"]
                if let project { query.append(.init(name: "projectId", value: project)) }
                if let agent { query.append(.init(name: "agentId", value: agent)) }
            case .usageSummary(let days, let refreshQuota):
                guard days == 1 || days == 7 else { throw AnnexTransportError.invalidEndpoint }
                path = ["api", "v1", "app", "usage-summary"]
                query = [.init(name: "days", value: String(days))]
                if refreshQuota { query.append(.init(name: "refreshQuota", value: "true")) }
            case .dispatcherSettings: path = ["api", "v1", "mobile", "dispatcher", "settings"]
            case .handoffs(let agent, let cursor, let epoch):
                guard capabilities?.controlAvailable == true, capabilities?.epoch == epoch else { throw AnnexTransportError.unsupportedCapability("handoffs") }
                path = ["api", "v1", "mobile", "agents", agent, "handoffs"]
                if let cursor {
                    guard !cursor.isEmpty, cursor.utf16.count <= 4096 else { throw AnnexTransportError.invalidEndpoint }
                    query = [.init(name: "cursor", value: cursor)]
                }
            case .handoffTargets(let agent, let id, let epoch):
                guard capabilities?.controlAvailable == true, capabilities?.epoch == epoch else { throw AnnexTransportError.unsupportedCapability("handoffs") }
                path = ["api", "v1", "mobile", "agents", agent, "handoff-targets"]
                if let id {
                    guard AnnexHandoffIntent.validID(id) else { throw AnnexTransportError.invalidEndpoint }
                    query = [.init(name: "id", value: id)]
                }
            case .groupRoles(let group, let epoch):
                guard capabilities?.controlAvailable == true, capabilities?.epoch == epoch else { throw AnnexTransportError.unsupportedCapability("groupRoles") }
                path = ["api", "v1", "group-projects", group, "roles"]
            case .groupRoleOutcome(let group, let operation, let epoch):
                guard capabilities?.controlAvailable == true, capabilities?.epoch == epoch else { throw AnnexTransportError.unsupportedCapability("groupRoles") }
                guard AnnexGroupRoleChange.validOperationID(operation) else { throw AnnexTransportError.invalidEndpoint }
                path = ["api", "v1", "group-projects", group, "roles", "operations", operation]
            case .gitStatus(let project): path = ["api", "v1", "projects", project, "git", "info"]
            case .gitDiff(let project, let file, let staged):
                path = ["api", "v1", "projects", project, "git", "diff"]
                query = [.init(name: "file", value: file), .init(name: "staged", value: staged ? "true" : "false")]
            case .actionsCatalog: path = ["api", "v1", "actions", "catalog"]
            case .actionHistory(let action): path = try AnnexReadRoute.actionHistoryPath(action)
            case .projectImports: path = ["api", "v1", "mobile", "projects", "imports"]
            }
            var request = try await authorizedRequest(path: path, query: query, encodedQuery: encodedQuery)
            guard generation == requestedGeneration else { throw AnnexTransportError.disconnected }
            try Task.checkCancellation()
            if let timeout { request.timeoutInterval = timeout }
            let documentEpoch = capabilities?.epoch
            // An ETag only means something to the desktop run that issued it. Between connections that run is
            // unknown, so only the capability document, which names its own run, is conditional then.
            let isConditional = route.isConditional && (documentEpoch != nil || path == Self.capabilitiesPath)
            let documentKey = isConditional ? path + query.map { "\($0.name)=\($0.value ?? "")" } : nil
            let cached = documentKey.flatMap { documents[$0] }
            if let etag = cached?.etag ?? validator { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
            if let epoch = route.workflowEpoch, capabilities?.epoch != epoch { throw AnnexTransportError.disconnected }
            let response: AnnexHTTPResponse
            if let maximumBytes { response = try await io.performContent(request, maximumBytes: maximumBytes) }
            else { response = try await io.perform(request) }
            if let maximumBytes, response.data.count > maximumBytes { throw AnnexTransportError.responseTooLarge }
            guard generation == requestedGeneration else { throw AnnexTransportError.disconnected }
            if let epoch = route.workflowEpoch, capabilities?.epoch != epoch { throw AnnexTransportError.disconnected }
            if let limit = route.workflowResponseLimit {
                guard response.data.count <= limit else { throw AnnexTransportError.responseTooLarge }
                guard response.status == 200 else { throw AnnexHTTPValidation.error(response) }
            }
            try Task.checkCancellation()
            if let client = response.serverClient { serverClient = client }
            if case .capabilities = route {
                // Any refused capability document withdraws command authority; never keep a stale epoch.
                do {
                    let (value, decoded) = try Self.validatedCapabilities(response, cached: cached?.value)
                    if let documentKey { remember(value, from: response, at: documentKey) }
                    commands = commands.filter { $0.key.epoch == decoded.epoch }
                    if let previous = capabilities?.epoch, previous != decoded.epoch { serverClient = response.serverClient }
                    if capabilities?.epoch != decoded.epoch { forgetDocuments(keepingCapabilities: true) }
                    capabilities = decoded
                    capabilitiesDocument = value
                    if resumeBase != nil { rememberResumeBase() }
                    if adoptsControlEpoch { socketControlEpoch = decoded.epoch }
                    if (socket != nil || socketControlEpoch != nil), socketControlEpoch != decoded.epoch {
                        // Buffered frames still belong to the old binding, even if an epochless snapshot looks current.
                        let oldSocket = stopConnection()
                        emit(.resyncRequired(.serverRestart))
                        // The disconnect may cancel the caller's refresh task. Start its replacement before yielding.
                        beginConnection()
                        await oldSocket?.close()
                    }
                    return .init(value: value, etag: response.etag)
                } catch {
                    capabilities = nil; resumeBase = nil
                    // The oldest desktops don't have this route at all. Later ones before 0.43 answer without a version.
                    if case AnnexTransportError.rejected(status: 404, code: _, message: _) = error { throw AnnexTransportError.desktopTooOld }
                    throw error
                }
            }
            let sameEpoch = capabilities?.epoch == documentEpoch
            if response.status == 304, cached != nil, !sameEpoch { throw AnnexTransportError.disconnected }
            if response.status == 304, cached == nil, let validator { return .init(value: nil, etag: response.etag ?? validator) }
            let value = try Self.document(response, cached: cached?.value)
            if let documentKey, sameEpoch { remember(value, from: response, at: documentKey) }
            return .init(value: value, etag: response.etag)

        }
    }

    /// The body, or the cached answer the desktop says still stands.
    private static func document(_ response: AnnexHTTPResponse, cached: AnnexJSON?) throws -> AnnexJSON {
        if response.status == 304, let cached { return cached }
        guard (200...299).contains(response.status) else { throw AnnexHTTPValidation.error(response) }
        guard let value = try? JSONDecoder().decode(AnnexJSON.self, from: response.data) else { throw AnnexTransportError.malformedResponse }
        return value
    }
    private func remember(_ value: AnnexJSON, from response: AnnexHTTPResponse, at key: [String]) {
        guard response.status != 304 else { return }
        guard let etag = response.etag, !etag.isEmpty, etag.utf8.count <= 256 else { documents.removeValue(forKey: key); return }
        if documents[key] == nil, documents.count >= Self.documentCapacity { forgetDocuments(keepingCapabilities: true) }
        documents[key] = CachedDocument(etag: etag, value: value)
    }
    private func forgetDocuments(keepingCapabilities: Bool) {
        documents = keepingCapabilities ? documents.filter { $0.key == Self.capabilitiesPath } : [:]
    }

    private static func validatedCapabilities(_ response: AnnexHTTPResponse, cached: AnnexJSON?) throws -> (AnnexJSON, AnnexCapabilities) {
        let value = try document(response, cached: cached)
        let decoded = try value.decode(AnnexCapabilities.self)
        guard decoded.version == 1, !decoded.epoch.isEmpty, decoded.controlAuth == "mtls-pinned-client" else {
            throw AnnexTransportError.unsupportedCapability("mobile-control-v1")
        }
        guard decoded.client?.isDesktopTooOld == false else { throw AnnexTransportError.desktopTooOld }
        return (value, decoded)
    }

    public func submitGroupRole(_ change: AnnexGroupRoleChange, epoch: String) async throws {
        try await telemetry.measure(.command) {
            let requestedGeneration = generation
            guard capabilities?.controlAvailable == true, capabilities?.epoch == epoch else { throw AnnexTransportError.unsupportedCapability("groupRoles") }
            let data = try JSONEncoder().encode(change.json)
            guard data.count <= 4096 else { throw AnnexTransportError.commandTooLarge }
            var request = try await authorizedRequest(path: ["api", "v1", "group-projects", change.groupID, "roles"])
            guard generation == requestedGeneration, capabilities?.epoch == epoch, capabilities?.controlAvailable == true else { throw AnnexTransportError.disconnected }
            try Task.checkCancellation()
            request.httpMethod = "POST"; request.httpBody = data
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let response: AnnexHTTPResponse
            do { response = try await io.perform(request) }
            catch let failure as URLError where [.cannotFindHost, .cannotConnectToHost, .notConnectedToInternet].contains(failure.code) {
                // Same proven pre-connection failures as mobile commands; other errors remain ambiguous.
                throw AnnexTransportError.commandNotSent
            }
            guard generation == requestedGeneration, capabilities?.epoch == epoch else { throw AnnexTransportError.disconnected }
            guard response.status == 202 else { throw AnnexHTTPValidation.error(response) }
            guard response.data.count <= 262_144, let ack = try? JSONDecoder().decode(AnnexJSON.self, from: response.data),
                  case .object(let fields) = ack, Set(fields.keys) == ["version", "operation", "state"],
                  ack["version"] == .integer(1), ack["operation"] == .string(change.operation), ack["state"] == .string("submitted") else {
                throw AnnexTransportError.malformedResponse
            }
        }
    }

    public func execute(_ command: AnnexCommand) async throws -> AnnexCommandReceipt {
        return try await telemetry.measure(command.diagnosticOperation) {
            let data = try command.encoded()
            // The desktop caps the whole JSON body at 1 MiB of UTF-8, including keys and escaping.
            // Check the exact bytes that will be sent, before reserving a command or doing any IO.
            guard data.count <= 1_048_576 else { throw AnnexTransportError.commandTooLarge }
            let key = CommandKey(epoch: command.epoch, id: command.commandID)
            // Everything below is checked after the wait, against the connection that will carry the command.
            do { try await waitForCommandTurn() }
            catch {
                // An earlier attempt may have reached the computer, even though this one did not.
                guard commands[key] == nil else { throw AnnexTransportError.commandOutcomeUnknown(commandID: command.commandID) }
                throw error
            }
            defer { finishCommandTurn() }
            let now = clock.now()
            if let capabilities, capabilities.epoch != command.epoch {
                throw AnnexTransportError.commandOutcomeUnknown(commandID: command.commandID)
            }
            let ttl = min(3600, max(1, Double(capabilities?.idempotency.ttlMs ?? 3600000) / 1000))
            guard now.timeIntervalSince(command.createdAt) < ttl else {
                throw AnnexTransportError.commandOutcomeUnknown(commandID: command.commandID)
            }
            commands = commands.filter { $0.value.expiresAt > now }
            let digest = AnnexCertificatePin.digest(data)
            if let recorded = commands[key] {
                guard recorded.digest == digest else { throw AnnexTransportError.duplicateCommandConflict }
                if let receipt = recorded.receipt { return receipt }
                guard recorded.recoveryAllowed else { throw AnnexTransportError.commandOutcomeUnknown(commandID: command.commandID) }
                return try await lookupCommandReceipt(command)
            }
            guard let capabilities, capabilities.controlAvailable == true, capabilities.epoch == command.epoch, capabilities.commands.contains(command.type) else {
                throw AnnexTransportError.unsupportedCapability(command.type)
            }
            switch command.kind {
            case .groupCreate:
                guard capabilities.supportsCommandReceipts else { throw AnnexTransportError.unsupportedCapability("commandReceipts") }
            case .providerPreviewV2, .providerChangeV2:
                guard capabilities.supportsProviderApplyV2 else { throw AnnexTransportError.unsupportedCapability("providerControlV2") }
            case .providerStartV2:
                guard capabilities.supportsProviderStartV2 else { throw AnnexTransportError.unsupportedCapability("providerStartV2") }
            case .update(let update) where update.sandbox != nil || update.approvalPolicy != nil:
                guard capabilities.supportsCommandReceipts else { throw AnnexTransportError.unsupportedCapability("commandReceipts") }
            default: break
            }
            if case .permission(let agent, let session, let request, _, let digest?) = command.kind {
                guard capabilities.supportsFullEvents, let review = fullEventReviews[digest], review.agent == agent, review.session == session,
                      review.request == request, review.epoch == command.epoch, review.generation == generation else {
                    throw AnnexTransportError.rejected(status: 409, code: "incomplete_representation", message: "Fetch and review this pending request again on this device before allowing it.")
                }
            }
            let requestedGeneration = generation
            let receiptProtocol = capabilities.supportsCommandReceipts
            var request = try await authorizedRequest(path: ["api", "v1", "mobile", "commands"],
                query: receiptProtocol ? [.init(name: "receiptVersion", value: "1")] : [])
            guard generation == requestedGeneration, self.capabilities?.epoch == command.epoch,
                  self.capabilities?.controlAvailable == true else { throw AnnexTransportError.disconnected }
            try Task.checkCancellation()
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = data
            guard makeCommandRoom() else { throw AnnexTransportError.queueOverflow }
            commands[key] = CommandRecord(digest: digest, admittedAt: clock.now(), expiresAt: command.createdAt.addingTimeInterval(ttl), receipt: nil)
            do {
                let response = try await io.perform(request)
                // A valid receipt wins even if cancellation races after dispatch.
                guard let receipt = definitiveReceipt(response, command: command, lookup: false) else {
                    if let body = try? JSONDecoder().decode(AnnexJSON.self, from: response.data),
                       let observedEpoch = body["epoch"]?.string, observedEpoch != command.epoch {
                        // Never query the old command after the POST reveals a replacement host epoch.
                        commands[key]?.recoveryAllowed = false
                    }
                    throw AnnexTransportError.commandOutcomeUnknown(commandID: command.commandID)
                }
                if receipt.status != .completed { AnnexTelemetry.current?.fail(receipt.status == .failed ? .server : .rejected) }
                commands[key]?.receipt = receipt
                return receipt
            } catch {
                if let failure = error as? URLError,
                   [.cannotFindHost, .cannotConnectToHost, .notConnectedToInternet].contains(failure.code) {
                    // No connection was established. Retire the reservation so a person's
                    // next attempt may send the identical command instead of querying a receipt.
                    commands.removeValue(forKey: key)
                    throw AnnexTransportError.commandNotSent
                }
                // Cancellation after dispatch cannot prove the server did not execute.
                guard receiptProtocol, !Task.isCancelled, commands[key]?.recoveryAllowed == true else {
                    throw AnnexTransportError.commandOutcomeUnknown(commandID: command.commandID)
                }
                return try await lookupCommandReceipt(command)
            }

        }
    }

    /// Queries only the original command. A missing local record can never turn this into a POST.
    public func recoverCommandReceipt(_ command: AnnexCommand) async throws -> AnnexCommandReceipt {
        let data = try command.encoded()
        do { try await waitForCommandTurn() }
        catch { throw AnnexTransportError.commandOutcomeUnknown(commandID: command.commandID) }
        defer { finishCommandTurn() }
        guard data.count <= 1_048_576, let capabilities, capabilities.supportsCommandReceipts,
              capabilities.controlAvailable == true, capabilities.epoch == command.epoch else {
            throw AnnexTransportError.commandOutcomeUnknown(commandID: command.commandID)
        }
        let ttl = min(3600, max(1, Double(capabilities.idempotency.ttlMs) / 1000))
        let now = clock.now()
        guard now.timeIntervalSince(command.createdAt) < ttl else {
            throw AnnexTransportError.commandOutcomeUnknown(commandID: command.commandID)
        }
        commands = commands.filter { $0.value.expiresAt > now }
        let key = CommandKey(epoch: command.epoch, id: command.commandID)
        let digest = AnnexCertificatePin.digest(data)
        if let recorded = commands[key] {
            guard recorded.digest == digest else { throw AnnexTransportError.duplicateCommandConflict }
            if let receipt = recorded.receipt { return receipt }
            guard recorded.recoveryAllowed else { throw AnnexTransportError.commandOutcomeUnknown(commandID: command.commandID) }
        } else {
            guard makeCommandRoom() else { throw AnnexTransportError.commandOutcomeUnknown(commandID: command.commandID) }
            commands[key] = CommandRecord(digest: digest, admittedAt: now, expiresAt: command.createdAt.addingTimeInterval(ttl), receipt: nil)
        }
        return try await lookupCommandReceipt(command)
    }

    /// Takes the command turn, waiting behind earlier commands. Cancellation or a disconnect leaves the queue unsent.
    private func waitForCommandTurn() async throws {
        try Task.checkCancellation()
        guard commandBusy else { commandBusy = true; return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (turn: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled { turn.resume(throwing: CancellationError()) }
                else { commandQueue.append((id, turn)) }
            }
        } onCancel: { Task { await self.leaveCommandQueue(id) } }
    }

    private func leaveCommandQueue(_ id: UUID) {
        guard let index = commandQueue.firstIndex(where: { $0.id == id }) else { return }
        commandQueue.remove(at: index).turn.resume(throwing: CancellationError())
    }

    private func finishCommandTurn() {
        if commandQueue.isEmpty { commandBusy = false }
        else { commandQueue.removeFirst().turn.resume() }
    }

    /// Final receipts are a cache. Unresolved commands retain their original digest and recovery lifetime.
    private func makeCommandRoom() -> Bool {
        if commands.count < commandCapacity { return true }
        guard let oldest = commands.lazy.filter({ $0.value.receipt != nil }).min(by: {
            if $0.value.admittedAt == $1.value.admittedAt { return $0.key.id < $1.key.id }
            return $0.value.admittedAt < $1.value.admittedAt
        }) else { return false }
        commands.removeValue(forKey: oldest.key)
        return true
    }

    private func definitiveReceipt(_ response: AnnexHTTPResponse, command: AnnexCommand, lookup: Bool) -> AnnexCommandReceipt? {
        guard let receipt = try? JSONDecoder().decode(AnnexCommandReceipt.self, from: response.data), receipt.version == 1 else { return nil }
        if !lookup, case .groupCreate = command.kind, receipt.status != .rejected { return nil }
        if lookup {
            guard response.status == 200, receipt.commandId == command.commandID, receipt.epoch == command.epoch else { return nil }
            return receipt
        }
        // Keep the direct POST's existing, narrow pre-parse size refusal and epoch-mismatch rules.
        let unparsedSizeRefusal = response.status == 413 && receipt.status == .rejected
            && receipt.error?.code == "too_large" && receipt.commandId == nil
        guard (receipt.commandId == command.commandID || (receipt.commandId == nil && receipt.status == .rejected)),
              (receipt.epoch == command.epoch || (receipt.status == .rejected && receipt.error?.code == "epoch_mismatch") || unparsedSizeRefusal),
              ((receipt.status == .completed && (200...299).contains(response.status))
               || (receipt.status == .rejected && (400...499).contains(response.status))
               || (receipt.status == .failed && (400...599).contains(response.status))) else { return nil }
        return receipt
    }

    private func lookupCommandReceipt(_ command: AnnexCommand) async throws -> AnnexCommandReceipt {
        let key = CommandKey(epoch: command.epoch, id: command.commandID)
        do {
            // Bound automatic waiting; an explicit later check uses this GET-only path again.
            for attempt in 0..<5 {
                try Task.checkCancellation()
                guard commands[key]?.recoveryAllowed != false,
                      let capabilities, capabilities.supportsCommandReceipts, capabilities.controlAvailable == true,
                      capabilities.epoch == command.epoch else { throw AnnexTransportError.commandOutcomeUnknown(commandID: command.commandID) }
                let ttl = min(3600, max(1, Double(capabilities.idempotency.ttlMs) / 1000))
                guard clock.now().timeIntervalSince(command.createdAt) < ttl else { throw AnnexTransportError.commandOutcomeUnknown(commandID: command.commandID) }
                var request = try await authorizedRequest(path: ["api", "v1", "mobile", "command-receipt"], query: [
                    .init(name: "epoch", value: command.epoch), .init(name: "commandId", value: command.commandID)
                ])
                request.httpMethod = "GET"
                guard self.capabilities?.epoch == command.epoch, self.capabilities?.controlAvailable == true else {
                    throw AnnexTransportError.commandOutcomeUnknown(commandID: command.commandID)
                }
                let response = try await io.perform(request)
                guard self.capabilities?.epoch == command.epoch else { throw AnnexTransportError.commandOutcomeUnknown(commandID: command.commandID) }
                if let receipt = definitiveReceipt(response, command: command, lookup: true) {
                    if receipt.status != .completed { AnnexTelemetry.current?.fail(receipt.status == .failed ? .server : .rejected) }
                    commands[key]?.receipt = receipt
                    return receipt
                }
                guard response.status == 202,
                      let pending = try? JSONDecoder().decode(AnnexJSON.self, from: response.data),
                      pending["version"] == .integer(1), pending["status"] == .string("pending"),
                      pending["commandId"] == .string(command.commandID), pending["epoch"] == .string(command.epoch) else {
                    throw AnnexTransportError.commandOutcomeUnknown(commandID: command.commandID)
                }
                if attempt < 4 { try await clock.sleep(.seconds(1)) }
            }
        } catch {
            throw AnnexTransportError.commandOutcomeUnknown(commandID: command.commandID)
        }
        throw AnnexTransportError.commandOutcomeUnknown(commandID: command.commandID)
    }

    public func negotiatedCapabilities() async -> AnnexCapabilities? { capabilities }

    public func uploadFile(agentID: String, data: Data, filename: String) async throws -> AnnexFileAttachmentUpload {
        try await telemetry.measure(.upload) {
            guard let capabilities, capabilities.controlAvailable == true, capabilities.commands.contains("chat.send"),
                  let limits = capabilities.fileAttachments, limits.isUsable else {
                throw AnnexTransportError.unsupportedCapability("fileAttachments")
            }
            guard data.count <= limits.byteLimit else { throw AnnexTransportError.rejected(status: 413, code: "too_large") }
            let current = generation
            var request = try await authorizedRequest(path: ["api", "v1", "mobile", "agents", agentID, "file-attachments"])
            guard generation == current, self.capabilities?.epoch == capabilities.epoch,
                  self.capabilities?.fileAttachments == limits, self.capabilities?.controlAvailable == true,
                  self.capabilities?.commands.contains("chat.send") == true else { throw AnnexTransportError.disconnected }
            try Task.checkCancellation()
            request.httpMethod = "POST"
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            request.setValue(AnnexAttachmentFilename.header(filename), forHTTPHeaderField: "x-clubhouse-attachment-name")
            request.httpBody = data
            request.timeoutInterval = 60
            let response = try await io.perform(request)
            guard generation == current, self.capabilities?.epoch == capabilities.epoch else { throw AnnexTransportError.disconnected }
            if response.status == 404 { throw AnnexTransportError.unsupportedCapability("fileAttachments") }
            guard response.status == 200 else { throw AnnexHTTPValidation.error(response) }
            return try AnnexFileAttachmentUpload.validated(response.data, byteCount: data.count)
        }
    }

    /// Raw bytes over the pinned client certificate, like commands. Never retried here: an upload whose reply
    /// is lost only leaves an unused id on the desktop, and the caller decides whether to upload again.
    public func upload(agentID: String, data: Data, mimeType: String) async throws -> AnnexAttachmentUpload {
        return try await telemetry.measure(.upload) {
            guard let capabilities, capabilities.controlAvailable == true, let limits = capabilities.attachments, limits.isUsable,
                  capabilities.commands.contains("chat.send") else { throw AnnexTransportError.unsupportedCapability("attachments") }
            guard limits.imageTypes.contains(mimeType), !data.isEmpty else { throw AnnexTransportError.rejected(status: 415, code: "unsupported_media_type") }
            guard data.count <= limits.maxImageBytes else { throw AnnexTransportError.rejected(status: 413, code: "too_large") }
            let requestedGeneration = generation
            let epoch = capabilities.epoch
            var request = try await authorizedRequest(path: ["api", "v1", "mobile", "agents", agentID, "attachments"])
            guard generation == requestedGeneration, self.capabilities?.epoch == epoch else { throw AnnexTransportError.disconnected }
            try Task.checkCancellation()
            request.httpMethod = "POST"
            request.setValue(mimeType, forHTTPHeaderField: "Content-Type")
            request.httpBody = data
            // A few megabytes over a slow route can take longer than a command; the session caps it at 60 s.
            request.timeoutInterval = 60
            let response = try await io.perform(request)
            guard (200...299).contains(response.status) else { throw AnnexHTTPValidation.error(response) }
            guard let receipt = try? JSONDecoder().decode(AnnexAttachmentUpload.self, from: response.data), receipt.version == 1,
                  !receipt.attachmentId.isEmpty, receipt.attachmentId.count <= 128 else { throw AnnexTransportError.malformedResponse }
            return receipt

        }
    }

    /// Voice broker requests over the same pinned, authenticated request path as commands. Never retried here:
    /// a lost reply may already have started a session, and the voice controller owns retry and resume.
    /// The SDP body is not recorded: the HTTP span keeps only status and byte counts.
    /// Voice heartbeats go on the connected event socket, like terminal frames. Nothing is queued or retried: a
    /// beat that can't go now is dropped and the next one follows (the host counts any higher `seq`). Old hosts
    /// ignore unknown messages.
    public func sendVoiceHeartbeat(sessionID: String, seq: Int, playbackDrained: Bool = false) async throws {
        guard let frame = AnnexVoiceHeartbeat.frame(sessionID: sessionID, seq: seq, playbackDrained: playbackDrained) else {
            throw AnnexTransportError.commandNotSent
        }
        guard state == .connected, let socket else { throw AnnexTransportError.disconnected }
        try await socket.send(frame)
    }

    public func voice(_ route: AnnexVoiceRoute, body: Data?) async throws -> AnnexHTTPResponse {
        guard let path = route.path else { throw AnnexTransportError.invalidEndpoint }
        guard (body?.count ?? 0) <= AnnexVoiceRoute.maximumBodyBytes else { throw AnnexTransportError.commandTooLarge }
        let requestedGeneration = generation
        var request = try await authorizedRequest(path: path, query: route.query)
        guard generation == requestedGeneration else { throw AnnexTransportError.disconnected }
        try Task.checkCancellation()
        request.httpMethod = route.method
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        request.timeoutInterval = 20
        return try await io.perform(request, maximumBytes: route.maximumResponseBytes)
    }

    /// `POST /api/v1/projects/:projectId/agents/:agentId/managed-hooks`. The body and reply have the computer's own limits.
    public func managedHooks(projectID: String, agentID: String, body: Data) async throws -> AnnexHTTPResponse {
        try await telemetry.measure(.command) {
            guard body.count <= 4096 else { throw AnnexTransportError.commandTooLarge }
            let requestedGeneration = generation
            var request = try await authorizedRequest(path: ["api", "v1", "projects", projectID, "agents", agentID, "managed-hooks"])
            guard generation == requestedGeneration else { throw AnnexTransportError.commandNotSent }
            try Task.checkCancellation()
            request.httpMethod = "POST"; request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let response: AnnexHTTPResponse
            do { response = try await io.perform(request, maximumBytes: 128 * 1024) }
            catch let failure as URLError where [.cannotFindHost, .cannotConnectToHost, .notConnectedToInternet].contains(failure.code) {
                throw AnnexTransportError.commandNotSent
            }
            guard generation == requestedGeneration else { throw AnnexTransportError.disconnected }
            return response
        }
    }

    /// `POST /api/v1/agents/:agentId/permission-response` with `{requestId, decision}`. Refusals keep their codes:
    /// 404 `request_not_found`, 409 `incomplete_representation`; 403 reads as `forbidden`.
    public func respondToHelperPermission(agentID: String, requestID: String, allow: Bool) async throws {
        try await telemetry.measure(.permission) {
            guard let capabilities, capabilities.controlAvailable == true else {
                throw AnnexTransportError.unsupportedCapability("dispatcherHelpers")
            }
            guard !agentID.isEmpty, !requestID.isEmpty, requestID.utf16.count <= 256 else { throw AnnexTransportError.invalidEndpoint }
            let requestedGeneration = generation
            let epoch = capabilities.epoch
            let body: AnnexJSON = .object(["requestId": .string(requestID), "decision": .string(allow ? "allow" : "deny")])
            let data = try JSONEncoder().encode(body)
            var request = try await authorizedRequest(path: ["api", "v1", "agents", agentID, "permission-response"])
            guard generation == requestedGeneration, self.capabilities?.epoch == epoch else { throw AnnexTransportError.disconnected }
            try Task.checkCancellation()
            request.httpMethod = "POST"; request.httpBody = data
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let response: AnnexHTTPResponse
            do { response = try await io.perform(request) }
            catch let failure as URLError where [.cannotFindHost, .cannotConnectToHost, .notConnectedToInternet].contains(failure.code) {
                // Same proven pre-connection failures as mobile commands; other errors remain ambiguous.
                throw AnnexTransportError.commandNotSent
            }
            guard (200...299).contains(response.status) else { throw AnnexHTTPValidation.error(response) }
        }
    }

    /// Explicit self-revocation only; no caller-selected path or target identity.
    /// Unknown outcomes retain local credentials so the UI can explain recovery.
    public func revokeSessionPairing() async throws {
        return try await telemetry.measure(.revoke) {
            _ = try await read(.capabilities)
            guard let capabilities, capabilities.controlAvailable == true,
                  capabilities.pairing?.sessionRevokePath == "/api/v1/mobile/pairing" else {
                throw AnnexTransportError.unsupportedCapability("session-revocation")
            }
            let requestedGeneration = generation
            var request = try await authorizedRequest(path: ["api", "v1", "mobile", "pairing"])
            guard generation == requestedGeneration else { throw AnnexTransportError.disconnected }
            try Task.checkCancellation()
            request.httpMethod = "DELETE"
            let response: AnnexHTTPResponse
            do { response = try await io.perform(request) }
            catch { throw AnnexTransportError.pairingRevocationOutcomeUnknown }
            guard (200...299).contains(response.status) else { throw AnnexHTTPValidation.error(response) }
            guard let receipt = try? JSONDecoder().decode(AnnexJSON.self, from: response.data),
                  receipt["version"] == .integer(1), receipt["epoch"] == .string(capabilities.epoch),
                  receipt["revoked"] == .bool(true), receipt["pairingMode"] == .string("session") else {
                throw AnnexTransportError.pairingRevocationOutcomeUnknown
            }
            await disconnect()

        }
    }

    private func run(generation current: UUID) async {
        var hasConnected = false
        while !Task.isCancelled && current == generation {
            connectedSince = nil
            let diagnostic = telemetry.begin(hasConnected ? .reconnect : .connection, parent: nil)
            connectionDiagnostic = diagnostic
            endTelemetryHello(.cancelled)
            telemetryBinding = nil
            let attemptID = UUID()
            diagnostic.identifier(.connectionAttemptID, attemptID)
            defer { diagnostic.end() }
            do {
                try await AnnexTelemetry.$current.withValue(diagnostic) {
                // Bind the stored host identity to the pinned endpoint once. Every later connection is held to
                // the same certificate, and each snapshot that names its machine must name this one.
                if !verifiedPinnedIdentity {
                    let identity = try await connectRead(.identity)
                    guard let publicKey = identity["publicKey"]?.string,
                          try AnnexPairingIdentity.fingerprint(publicKeyBase64: publicKey) == host.hostID,
                          identity["fingerprint"]?.string?.lowercased() == host.hostID else { throw AnnexTransportError.identityMismatch }
                    verifiedPinnedIdentity = true
                }
                connectCapabilities = nil
                // Continuing needs one round trip: the desktop checks the run and position named in the socket request.
                // Until it agrees, `capabilities` stays nil and nothing can be commanded.
                let offer = resumeBase.flatMap { base in cursor.lastSequence.map { (base: base, since: $0) } }
                if offer == nil {
                    let document = try await connectRead(.capabilities)
                    if let epoch = capabilities?.epoch { connectCapabilities = (current, epoch, document) }
                }
                let connectingAs = offer?.base.capabilities ?? capabilities
                let controlEpoch = connectingAs?.epoch
                socketControlEpoch = controlEpoch
                socketUsesIconRefs = (connectingAs?.iconRefs?.version ?? 0) >= 1
                var query = [URLQueryItem(name: "client", value: "mobile"),
                             URLQueryItem(name: AnnexClientInfo.approvalFeaturesQueryName, value: AnnexClientInfo.approvalFeatures)]
                if socketUsesIconRefs { query.append(URLQueryItem(name: "iconRefs", value: "1")) }
                socketIsProgressive = connectingAs?.supportsProgressiveSnapshot == true
                if socketIsProgressive { query.append(URLQueryItem(name: "progressive", value: "1")) }
                if connectingAs?.supportsSocketResume == true || connectingAs?.supportsBackgroundLease == true {
                    query.append(URLQueryItem(name: "sessionId", value: syncSessionID))
                }
                if let offer {
                    query.append(URLQueryItem(name: "sinceSeq", value: String(offer.since)))
                    query.append(URLQueryItem(name: "epoch", value: offer.base.capabilities.epoch))
                    if let etag = offer.base.etag { query.append(URLQueryItem(name: "capsHash", value: Self.opaqueTag(etag))) }
                }
                let request = try await authorizedRequest(path: ["ws"], query: query, webSocket: true)
                guard current == generation && !Task.isCancelled else { return }
                let newSocket = try await io.openWebSocket(request)
                guard current == generation && !Task.isCancelled else { await newSocket.close(); return }
                guard socketControlEpoch == controlEpoch, controlEpoch == capabilities?.epoch || (offer != nil && capabilities == nil) else {
                    await newSocket.close()
                    throw AnnexTransportError.disconnected
                }
                socket = newSocket; socketOpens += 1
                isParked = false; leaseIsAcknowledged = false; awaitedTier2 = nil
                try await sendTelemetryHello(on: newSocket, attemptID: attemptID, controlAvailable: connectingAs?.controlAvailable == true, generation: current)
                cursor.beginConnection()
                awaitingFirstSnapshot = true
                droppedBeforeSnapshot = false; awaitingInitialReplay = false
                if let offer {
                    resumeExchange = .init(epoch: offer.base.capabilities.epoch, sessionID: syncSessionID, cursor: cursor,
                                           sinceSequence: offer.since, socketSurvived: false)
                    announcesReconnect = hasConnected
                } else if hasConnected { emit(.resyncRequired(.reconnected)) }
                hasConnected = true
                try await consume(newSocket, generation: current)
                }
            } catch {
                diagnostic.fail(error); diagnostic.end()
                if current == generation { endTelemetryHello(AnnexDiagnosticFailure.classify(error)) }
                guard current == generation && !Task.isCancelled else { return }
                // Only time after an accepted initial snapshot can reset retry history.
                let healthySeconds = connectedSince.map { clock.now().timeIntervalSince($0) } ?? 0
                connectedSince = nil
                fullEventReviews.removeAll()
                capabilities = nil
                forgetDocuments(keepingCapabilities: true)
                socketControlEpoch = nil
                endResumeExchange(); isParked = false; awaitedTier2 = nil
                let oldSocket = socket; socket = nil; await oldSocket?.close()
                guard current == generation && !Task.isCancelled else { return }
                if let terminal = terminalError(error) {
                    // Trust nothing learned before a refusal: the next connect checks the identity again.
                    verifiedPinnedIdentity = false; forgetDocuments(keepingCapabilities: false); resumeBase = nil
                    transition(.failed(terminal)); loop = nil; return
                }
                if healthySeconds >= 30 { retryAttempt = 0 }
                retryAttempt += 1
                let attempt = retryAttempt
                let mustChange = (error as? AnnexTransportError).flatMap { [.responseTooLarge, .desktopTooOld].contains($0) ? $0 : nil }
                let delay = mustChange == nil ? backoff.delay(attempt: attempt) : backoff.delayUntilDesktopChanges()
                let diagnostic = telemetry.begin(.backoff)
                diagnostic.fail(error); diagnostic.number(.attempt, Double(attempt)); diagnostic.number(.backoffMs, delay * 1000)
                diagnostic.end()
                transition(mustChange.map { .retrying(attempt: attempt, delaySeconds: delay, error: $0) }
                           ?? .reconnecting(attempt: attempt, delaySeconds: delay))
                await waitToRetry(after: delay, answersNetworkReturn: mustChange == nil)
            }
        }
    }

    /// Waits out the retry delay, or an offline phone: no attempt can succeed then, so no timer runs either.
    /// A returning or different network ends the wait, except when the desktop has to change first, which no network change fixes.
    private func waitToRetry(after delay: Double, answersNetworkReturn: Bool) async {
        if !answersNetworkReturn { try? await clock.sleep(.seconds(delay)) }
        else if networkPath?.isSatisfied != false {
            let wait = Task { [clock] in _ = try? await clock.sleep(.seconds(delay)) }
            retryDelay = wait
            await withTaskCancellationHandler { await wait.value } onCancel: { wait.cancel() }
        }
        while !Task.isCancelled, networkPath?.isSatisfied == false {
            let (returned, continuation) = AsyncStream<Void>.makeStream()
            pathReturn = continuation
            for await _ in returned {} // Ends on `finish` or cancellation.
        }
    }

    public func updateNetworkPath(_ path: AnnexNetworkPathSnapshot) async {
        let previous = networkPath
        networkPath = path
        guard let previous else {
            if !path.isSatisfied { retryDelay?.cancel(); retryDelay = nil }
            return
        }
        let returned = path.isSatisfied && !previous.isSatisfied
        // Another usable network: earlier failures say nothing about it.
        let moved = path.isSatisfied && (returned || path.interfaceSignature != previous.interfaceSignature)
        if moved { retryAttempt = 0 }
        if moved || (previous.isSatisfied && !path.isSatisfied) {
            // Offline moves the loop from its delay to waiting for a network; a new network tries at once.
            retryDelay?.cancel(); retryDelay = nil
        }
        if returned { pathReturn?.finish(); pathReturn = nil }
        // The socket may be half-open on an interface that is gone. Ask now, not at the next heartbeat.
        if moved, state == .connected {
            Task { [weak self] in _ = await self?.probeLiveness(timeout: .seconds(2)) }
        }
    }

    public func probeLiveness(timeout: Duration) async -> Bool {
        // Any open socket: one still waiting for its first snapshot is healthy too, and may be mid-download.
        guard let socket else { return false }
        let current = generation, opened = socketOpens
        // Unset until the first snapshot, and again once the connection ends. Most of a two-tier one comes after that.
        let loading = connectedSince == nil || awaitedTier2 != nil, resuming = resumeExchange != nil
        // Not the caller's task: a caller that stops caring about the answer must not cost a healthy connection.
        let ping = Task { try await socket.ping(timeout: timeout) }
        do { try await ping.value }
        catch let error as URLError where error.code == .timedOut && (loading || isCatchingUp(sinceResuming: resuming)) {
            // The desktop's pong waits behind the snapshot or replay it is sending, and a message can't be seen until
            // all of it has arrived. A slow download looks silent, so only the heartbeat may give up on this socket.
        } catch {
            // The receive loop fails with it and starts the reconnect.
            await socket.close()
            return false
        }
        return current == generation && opened == socketOpens && self.socket != nil
    }

    /// Whether a surviving socket is being sent, or was while it was asked, what `client:foreground` called for. One
    /// that hasn't answered that either is as silent as any other.
    private func isCatchingUp(sinceResuming resuming: Bool) -> Bool {
        awaitingFirstSnapshot || awaitedTier2 != nil || resumeExchange.map(\.isAnswered) ?? resuming
    }

    /// Hello/ack is itself capability negotiation. Old hosts ignore unknown
    /// messages; normal snapshots/chat never wait for this optional ack.
    private func sendTelemetryHello(on socket: any AnnexWebSocket, attemptID: UUID, controlAvailable: Bool, generation current: UUID) async throws {
        guard telemetry.isEnabled, controlAvailable else { return }
        let span = telemetry.begin(.handshake)
        let request = AnnexTelemetryHandshake.Request(instanceID: telemetry.instanceID, attemptID: attemptID)
        let payload = try JSONDecoder().decode(AnnexJSON.self, from: JSONEncoder().encode(request))
        var message: [String: AnnexJSON] = ["type": .string("telemetry:hello"), "payload": payload]
        if let tc = telemetry.traceparent(for: span) { message["tc"] = .string(tc) }
        telemetryHello = (request, span)
        do { try await socket.send(JSONEncoder().encode(AnnexJSON.object(message))) }
        catch {
            if current == generation { endTelemetryHello(AnnexDiagnosticFailure.classify(error)) }
            throw error
        }
        // A delayed old send must never clear a newer connection's pending hello.
        guard current == generation else { return }
        telemetryDeadline = Task { [weak self, clock] in
            do { try await clock.sleep(.seconds(5)) } catch { return }
            await self?.expireTelemetryHello(generation: current)
        }
    }
    private func expireTelemetryHello(generation current: UUID) {
        guard current == generation else { return }
        telemetryHello?.span.event(.unsupported)
        endTelemetryHello(.timeout)
    }
    private func endTelemetryHello(_ failure: AnnexDiagnosticFailure) {
        telemetryDeadline?.cancel(); telemetryDeadline = nil
        telemetryHello?.span.fail(failure); telemetryHello?.span.end(); telemetryHello = nil
    }
    private func acceptTelemetryAck(_ payload: AnnexJSON?) {
        guard let pending = telemetryHello, telemetry.isEnabled,
              telemetry.traceparent(for: pending.span) != nil else { return }
        do {
            guard let payload else { throw AnnexTransportError.malformedResponse }
            let binding = try AnnexTelemetryHandshake.validate(JSONEncoder().encode(payload), request: pending.request)
            telemetryBinding = binding
            binding.annotate(pending.span); binding.annotate(connectionDiagnostic)
            endTelemetryHello(.none)
        } catch {
            pending.span.event(.rejected)
            // A later valid ack may still arrive; never replace identities from bad data.
        }
    }

    private func terminalError(_ error: Error) -> AnnexTransportError? {
        if let error = error as? AnnexTransportError {
            switch error {
            case .rejected(status: 401, code: "peer_not_paired", message: _): return error
            case .identityMismatch, .trustRequired, .unauthorized, .forbidden, .credentialMissing, .malformedResponse: return error
            default: return nil
            }
        }
        if let error = error as? URLError {
            // Pinned IO normalizes ambiguous TLS/cancellation errors only when
            // this request's delegate accepted the pin and a network cause is known.
            // Anything still ambiguous here must remain terminal.
            switch error.code {
            case .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
                 .serverCertificateNotYetValid, .clientCertificateRejected, .clientCertificateRequired,
                 .secureConnectionFailed, .userCancelledAuthentication, .cancelled: return .trustRequired
            default: return nil
            }
        }
        return nil
    }

    private enum HeartbeatWait { case elapsed, rescheduled, stopped }

    private func setBackgrounded(_ backgrounded: Bool) {
        guard isInBackground != backgrounded else { return }
        isInBackground = backgrounded
        heartbeatSleep?.cancel()
        heartbeatSleep = nil
        heartbeatSleepID = nil
    }

    private func heartbeatPingTimeout() -> Duration {
        if isInBackground { return Self.backgroundPingTimeout }
        // Keep a 10 s pong budget while a large initial snapshot, Tier 2, or resume replay may sit
        // ahead of the pong on the wire.
        if awaitingFirstSnapshot || awaitedTier2 != nil || resumeExchange != nil {
            return Self.backgroundPingTimeout
        }
        return Self.foregroundPingTimeout
    }

    /// Waits out the active heartbeat interval, re-sleeping if the foreground/background cadence changes mid-wait.
    private func sleepForNextHeartbeat(generation current: UUID) async -> HeartbeatWait {
        guard current == generation, !Task.isCancelled else { return .stopped }
        let interval = isInBackground ? Self.backgroundHeartbeatInterval : Self.foregroundHeartbeatInterval
        let sleepID = UUID()
        let sleepTask = Task { [clock] in
            try Task.checkCancellation()
            try await clock.sleep(interval)
        }
        heartbeatSleep?.cancel()
        heartbeatSleep = sleepTask
        heartbeatSleepID = sleepID
        defer {
            if heartbeatSleepID == sleepID {
                heartbeatSleep = nil
                heartbeatSleepID = nil
            }
        }
        do {
            try await withTaskCancellationHandler {
                try await sleepTask.value
            } onCancel: {
                sleepTask.cancel()
            }
            guard current == generation, !Task.isCancelled else { return .stopped }
            return heartbeatSleepID == sleepID ? .elapsed : .rescheduled
        } catch {
            guard current == generation, !Task.isCancelled else { return .stopped }
            return heartbeatSleepID == sleepID ? .stopped : .rescheduled
        }
    }

    private func consume(_ socket: any AnnexWebSocket, generation current: UUID) async throws {
        let (failureTimeout, timeout) = AsyncThrowingStream<Void, Error>.makeStream()
        defer {
            if current == generation {
                heartbeatSleep?.cancel(); heartbeatSleep = nil; heartbeatSleepID = nil
                snapshotFailureDeadline?.cancel(); snapshotFailureDeadline = nil
                initialReplayDeadline?.cancel(); initialReplayDeadline = nil
                resumeDeadline?.cancel(); resumeDeadline = nil
                connectionFailure = nil
            }
            timeout.finish()
        }
        connectionFailure = timeout
        if resumeExchange != nil { expectResume(within: .seconds(10), generation: current) }
        // Structured lifetime: ping, receive and the explicit-failure signal stop together.
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { for try await _ in failureTimeout {} }
            group.addTask { [weak self] in
                do {
                    while !Task.isCancelled {
                        guard let self else { return }
                        switch await self.sleepForNextHeartbeat(generation: current) {
                        case .elapsed:
                            let timeout = await self.heartbeatPingTimeout()
                            try await socket.ping(timeout: timeout)
                        case .rescheduled:
                            continue
                        case .stopped:
                            return
                        }
                    }
                } catch { await socket.close(); throw error }
            }
            group.addTask { [weak self] in
                do {
                    while !Task.isCancelled {
                        let data = try await socket.receive()
                        guard let self else { return }
                        try await self.receive(data, socket: socket, generation: current, snapshotFailure: timeout)
                    }
                } catch { await socket.close(); throw error }
            }
            defer { group.cancelAll() }
            do {
                while try await group.next() != nil {}
            } catch {
                group.cancelAll()
                // Unblock a pending receive before the structured group waits for its children.
                // Keep the original failure, rather than the cancellation produced by closing the socket.
                await socket.close()
                throw error
            }
        }
    }

    /// A snapshot says which machine it's from (`agentAddress` v1). It must be the identity this transport pinned:
    /// another machine's agents under this host would route commands and addresses to the wrong desktop.
    private func checkSnapshotMachine(_ value: AnnexJSON?) throws {
        guard let value, value != .null else {
            if capabilities?.supportsAgentAddress == true { throw AnnexTransportError.malformedResponse }
            return
        }
        guard let machine = try? value.decode(AnnexMachine.self), AnnexAgentAddress.isMachineFingerprint(machine.fingerprint) else {
            throw AnnexTransportError.malformedResponse
        }
        guard machine.fingerprint.lowercased() == host.hostID.lowercased() else {
            throw AnnexTransportError.identityMismatch
        }
    }

    // MARK: Continuing without a snapshot (`wsResume`, `backgroundLease`)

    /// An ETag's own characters, as the desktop compares them.
    private static func opaqueTag(_ etag: String) -> String {
        let quoted = etag.hasPrefix("W/") ? String(etag.dropFirst(2)) : etag
        return quoted.count >= 2 && quoted.hasPrefix("\"") && quoted.hasSuffix("\"") ? String(quoted.dropFirst().dropLast()) : quoted
    }
    /// The current connection has its baseline and is bound to the run its capabilities describe.
    private func rememberResumeBase() {
        guard let capabilities, capabilities.supportsSocketResume, let capabilitiesDocument,
              socketControlEpoch == nil || socketControlEpoch == capabilities.epoch else { resumeBase = nil; return }
        resumeBase = .init(capabilities: capabilities, document: capabilitiesDocument, etag: documents[Self.capabilitiesPath]?.etag)
    }
    private func endResumeExchange() {
        resumeExchange = nil
        resumeDeadline?.cancel(); resumeDeadline = nil
    }
    private func expectResume(within limit: Duration, generation current: UUID) {
        resumeDeadline?.cancel()
        resumeDeadline = Task { [weak self, clock] in
            do { try await clock.sleep(limit) } catch { return }
            await self?.expireResume(generation: current)
        }
    }
    private func expireResume(generation current: UUID) {
        guard current == generation, !Task.isCancelled, let exchange = resumeExchange else { return }
        endResumeExchange()
        // A desktop that never granted the lease ignores `client:foreground` and never stopped sending.
        if exchange.socketSurvived, !exchange.isAnswered, !leaseIsAcknowledged { return }
        // A surviving socket that went quiet still leaves a good position; a new socket's offer doesn't get a second try.
        if !exchange.socketSurvived { resumeBase = nil }
        connectionFailure?.finish(throwing: URLError(.timedOut))
    }

    /// Takes a frame that belongs to the open exchange. False when it is still to be handled as usual, which includes
    /// the snapshot that replaces a refused resume.
    private func advanceResume(with envelope: AnnexEnvelope, bytes: Int, generation current: UUID) async throws -> Bool {
        guard var exchange = resumeExchange else { return false }
        let step: AnnexResumeExchange.Step
        do { step = try exchange.accept(envelope, bytes: bytes, live: cursor) }
        catch {
            endResumeExchange(); resumeBase = nil
            telemetry.record(.replay, event: .gap)
            emit(.resyncRequired(.replayGap))
            throw AnnexTransportError.disconnected
        }
        switch step {
        case .unrelated: return false
        case .consumed:
            let wasAnswered = resumeExchange?.isAnswered == true
            resumeExchange = exchange
            // Answered: a long replay over a slow network gets longer than the answer did.
            if exchange.isAnswered, !wasAnswered { expectResume(within: .seconds(30), generation: current) }
            return true
        case .finished(let resumption):
            endResumeExchange()
            // A capability read refused meanwhile withdrew the run this continues.
            guard exchange.socketSurvived || resumeBase?.capabilities.epoch == resumption.epoch else { throw AnnexTransportError.disconnected }
            finishResume(resumption, cursor: exchange.cursor, generation: current)
            return true
        case .snapshotFollows(let epoch):
            endResumeExchange()
            try await awaitSnapshotInstead(epoch: epoch, socketSurvived: exchange.socketSurvived, generation: current)
            return !envelope.isBaseline
        }
    }

    private func finishResume(_ resumption: AnnexResumption, cursor agreed: AnnexReplayCursor, generation current: UUID) {
        cursor = agreed
        telemetry.record(.replay)
        if !resumption.socketSurvived, let base = resumeBase {
            capabilities = base.capabilities
            capabilitiesDocument = base.document
            connectCapabilities = (current, base.capabilities.epoch, base.document)
            awaitingFirstSnapshot = false; droppedBeforeSnapshot = false
            snapshotFailureDeadline?.cancel(); snapshotFailureDeadline = nil
            connectedSince = clock.now()
            connectionDiagnostic?.event(.connected); connectionDiagnostic?.end(); connectionDiagnostic = nil
            state = .connected
        }
        // Going back to what the consumer applied can go back past terminal output already shown.
        let terminal = resumption.events.filter { Self.isTerminalFrame($0) && ($0.seq ?? .max) > (terminalSequence ?? -1) }
        let events = resumption.events.filter { !Self.isTerminalFrame($0) }
        emit(.resumed(.init(epoch: resumption.epoch, sinceSequence: resumption.sinceSequence, lastSequence: resumption.lastSequence,
                            capabilitiesMatched: resumption.capabilitiesMatched, socketSurvived: resumption.socketSurvived, events: events,
                            deliveredSequence: deliveredSequence, skippedEvents: resumption.skippedEvents)))
        deliveredSequence = resumption.lastSequence
        if !resumption.socketSurvived { transition(.connected) }
        for frame in terminal { emitTerminal(.frame(frame)) }
        terminalSequence = max(terminalSequence ?? -1, resumption.lastSequence)
    }

    /// The desktop can't continue, so this same socket starts from a snapshot, exactly as a new connection does.
    private func awaitSnapshotInstead(epoch: String?, socketSurvived: Bool, generation current: UUID) async throws {
        telemetry.record(.replay, event: .gap)
        cursor.beginConnection()
        awaitingFirstSnapshot = true
        awaitedTier2 = nil
        if socketSurvived {
            guard epoch == nil || epoch == socketControlEpoch else { throw AnnexTransportError.disconnected }
            emit(.resyncRequired(.replayGap))
            return
        }
        if let base = resumeBase, epoch == base.capabilities.epoch {
            // The same run, so commands may name it again. Its features may have moved on: the first refresh reads them.
            capabilities = base.capabilities
            capabilitiesDocument = base.document
        } else {
            // Another run of the desktop, perhaps another version. Nothing held from the old one applies.
            resumeBase = nil; capabilities = nil; capabilitiesDocument = nil
            forgetDocuments(keepingCapabilities: true)
            adoptsControlEpoch = true
            defer { adoptsControlEpoch = false }
            let document = try await connectRead(.capabilities)
            guard current == generation, let found = capabilities?.epoch else { throw AnnexTransportError.disconnected }
            guard epoch == nil || epoch == found else { throw AnnexTransportError.disconnected }
            connectCapabilities = (current, found, document)
            socketUsesIconRefs = socketUsesIconRefs && (capabilities?.iconRefs?.version ?? 0) >= 1
        }
        if announcesReconnect { announcesReconnect = false; emit(.resyncRequired(.reconnected)) }
    }

    public func beginBackgroundLease(_ duration: Duration?) async -> Bool {
        setBackgrounded(true)
        guard state == .connected, resumeExchange == nil, !awaitingFirstSnapshot, let socket,
              let capabilities, capabilities.supportsBackgroundLease, let lease = capabilities.backgroundLease,
              let frame = try? AnnexLeaseFrame.backgrounding(sessionID: syncSessionID, leaseMs: AnnexLeaseFrame.milliseconds(duration, lease: lease)) else { return false }
        let current = generation
        isParked = true; leaseIsAcknowledged = false
        do { try await socket.send(frame) } catch {
            if current == generation { isParked = false }
            return false
        }
        return current == generation && state == .connected
    }

    public func resumeForeground() async -> Bool {
        setBackgrounded(false)
        guard state == .connected, let socket else { return false }
        guard isParked, let epoch = socketControlEpoch, let since = cursor.lastSequence, resumeExchange == nil,
              let frame = try? AnnexLeaseFrame.foreground(sessionID: syncSessionID, sinceSequence: since) else { return true }
        let current = generation
        isParked = false
        // Before sending: the answer can beat the send's own completion.
        resumeExchange = .init(epoch: epoch, sessionID: syncSessionID, cursor: cursor, sinceSequence: since, socketSurvived: true)
        expectResume(within: .seconds(10), generation: current)
        do { try await socket.send(frame) } catch {
            if current == generation { connectionFailure?.finish(throwing: URLError(.networkConnectionLost)) }
            return false
        }
        return current == generation && state == .connected
    }

    private func isAwaitingFirstSnapshot(generation current: UUID) -> Bool {
        current == generation && awaitingFirstSnapshot
    }

    private func isAwaitingInitialReplay(generation current: UUID) -> Bool {
        current == generation && awaitingInitialReplay
    }

    private func receive(_ data: Data, socket: any AnnexWebSocket, generation current: UUID,
                         snapshotFailure: AsyncThrowingStream<Void, Error>.Continuation) async throws {
        guard current == generation else { throw CancellationError() }
        guard data.count <= 16 * 1024 * 1024 else {
            let diagnostic = telemetry.begin(.websocket)
            diagnostic.number(.transportFrameLimitBytes, Double(16 * 1024 * 1024))
            diagnostic.number(.responseBytes, Double(data.count))
            diagnostic.fail(.tooLarge); diagnostic.end()
            throw AnnexTransportError.responseTooLarge
        }
        let performanceDecodeStart = DispatchTime.now().uptimeNanoseconds
        guard var envelope = try? JSONDecoder().decode(AnnexEnvelope.self, from: data) else {
            throw AnnexTransportError.malformedResponse
        }
        let performanceDecodeEnd = DispatchTime.now().uptimeNanoseconds
        envelope.performanceReceipt = AnnexDetailedPerformanceAdmission.receipt(bytes: data.count, receivedNanoseconds: performanceDecodeStart, decodedNanoseconds: performanceDecodeEnd)
        if envelope.isBaseline || envelope.type == AnnexEnvelope.tier2Type {
            AnnexPerformanceIngress.shared.snapshotDecoded(bytes: data.count, nanoseconds: performanceDecodeEnd - performanceDecodeStart)
        }
        if envelope.type == "telemetry:hello:ack" {
            acceptTelemetryAck(envelope.payload)
            return
        }
        if envelope.type == "lease:ack" {
            if isParked, envelope.payload?["sessionId"]?.string == syncSessionID { leaseIsAcknowledged = true }
            return
        }
        if resumeExchange != nil, try await advanceResume(with: envelope, bytes: data.count, generation: current) { return }
        if !socketIsProgressive, envelope.type == AnnexEnvelope.tier1Type || envelope.type == AnnexEnvelope.tier2Type { return }
        if envelope.type == AnnexEnvelope.tier2Type {
            // It completes one Tier 1 and has no place among the events, which kept coming since. Any other is an old one.
            guard let awaited = awaitedTier2, envelope.payload?["snapshotId"]?.string == awaited else { return }
            awaitedTier2 = nil
            rememberResumeBase()
            envelope.iconReferencesEnabled = socketUsesIconRefs
            envelope.controlEpoch = socketControlEpoch
            if telemetry.isEnabled { envelope.diagnosticBinding = telemetryBinding }
            emit(.message(envelope))
            return
        }
        // The socket is authenticated and REST commands still work. Give a later broadcast time to
        // supply the missing snapshot before reconnecting; repeated errors do not extend the grace.
        if awaitingFirstSnapshot, envelope.type == "error", !Self.isTerminalFrame(envelope),
           envelope.payload?["message"]?.string == "snapshot_failed", snapshotFailureDeadline == nil {
            snapshotFailureDeadline = Task { [weak self, clock] in
                do { try await clock.sleep(.seconds(30)) } catch { return }
                guard await self?.isAwaitingFirstSnapshot(generation: current) == true else { return }
                snapshotFailure.finish(throwing: URLError(.timedOut))
            }
        }
        if envelope.isBaseline {
            let diagnostic = telemetry.begin(.websocket)
            diagnostic.event(.snapshot); diagnostic.number(.snapshotBytes, Double(data.count)); diagnostic.end()
            guard let seq = envelope.snapshotSequence, seq >= 0,
                  envelope.epoch == nil || envelope.epoch == capabilities?.epoch else {
                throw AnnexTransportError.malformedResponse
            }
            if envelope.type == AnnexEnvelope.tier1Type {
                guard envelope.payload?["snapshotId"]?.string?.isEmpty == false else { throw AnnexTransportError.malformedResponse }
                // It names the desktop run it is from, which must be the one this socket is bound to.
                guard envelope.payload?["epoch"]?.string == socketControlEpoch else { throw AnnexTransportError.disconnected }
            }
            try checkSnapshotMachine(envelope.payload?["machine"])
        }
        // A live suffix may already be queued ahead of the replay reply. If we
        // dropped pre-snapshot frames, only the ordered replay can fill that
        // interval. Unsequenced replies and terminal output keep flowing.
        if awaitingInitialReplay {
            if envelope.type == "replay:start" {
                awaitingInitialReplay = false
                initialReplayDeadline?.cancel(); initialReplayDeadline = nil
            } else if envelope.seq != nil { return }
        }
        var requestSnapshotReplay = awaitingFirstSnapshot
        switch cursor.accept(envelope) {
        case .awaitSnapshot:
            droppedBeforeSnapshot = true
            return
        case .duplicate:
            telemetry.record(.replay, event: .duplicate)
            return
        case .resync(let reason):
            requestSnapshotReplay = true
            telemetry.record(.replay, event: .gap)
            emit(.resyncRequired(reason))
            if !envelope.isBaseline { throw AnnexTransportError.disconnected }
        case .deliver: break
        }
        if envelope.isBaseline {
            if awaitingFirstSnapshot && droppedBeforeSnapshot {
                awaitingInitialReplay = true
                // Bound only replay startup after a valid snapshot. A slow first
                // snapshot retains #207's explicit-failure grace, and replay:end
                // is never required to release live events.
                initialReplayDeadline = Task { [weak self, clock] in
                    do { try await clock.sleep(.seconds(30)) } catch { return }
                    guard await self?.isAwaitingInitialReplay(generation: current) == true else { return }
                    snapshotFailure.finish(throwing: URLError(.timedOut))
                }
            }
            if awaitingFirstSnapshot { connectedSince = clock.now() }
            awaitingFirstSnapshot = false
            awaitedTier2 = envelope.type == AnnexEnvelope.tier1Type ? envelope.payload?["snapshotId"]?.string : nil
            if awaitedTier2 == nil { rememberResumeBase() } else { resumeBase = nil }
            snapshotFailureDeadline?.cancel(); snapshotFailureDeadline = nil
            connectionDiagnostic?.event(.connected); connectionDiagnostic?.end(); connectionDiagnostic = nil
            transition(.connected)
        }
        if Self.isTerminalFrame(envelope) {
            if envelope.type == "error", envelope.payload?["op"]?.string == "pty:input",
               let id = AnnexTerminalFrame.id(of: envelope) {
                // There is no positive input ack: cancel only the chunks not yet sent when refusal arrives.
                terminalInputBatches.removeValue(forKey: id)
            }
            if let seq = envelope.seq { terminalSequence = seq }
            emitTerminal(.frame(envelope)); return
        }
        if envelope.isBaseline {
            envelope.iconReferencesEnabled = socketUsesIconRefs
            envelope.controlEpoch = socketControlEpoch
        }
        if telemetry.isEnabled { envelope.diagnosticBinding = telemetryBinding }
        if envelope.isBaseline {
            deliveredSequence = cursor.lastSequence
            // A new baseline: another desktop run numbers its events from the start.
            terminalSequence = cursor.lastSequence
        } else if let seq = envelope.seq { deliveredSequence = seq }
        emit(.message(envelope))
        if envelope.isBaseline, requestSnapshotReplay, let seq = cursor.lastSequence, let epoch = capabilities?.epoch {
            let replay: [String: AnnexJSON] = ["type": .string("mobile:replay"), "since": .integer(seq), "epoch": .string(epoch)]
            telemetry.record(.replay, event: .replayRequested)
            try await socket.send(JSONEncoder().encode(AnnexJSON.object(replay)))
        }
    }
}
