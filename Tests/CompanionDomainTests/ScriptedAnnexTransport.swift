import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

/// A scriptable `AnnexTransporting` fake for behaviour tests of `CompanionLiveService`: capability documents
/// can be downgraded, reads can fail per route, and each command's outcome is queued ahead of time.
actor ScriptedAnnexTransport: AnnexTransporting {
    /// How the next executed command ends.
    enum Outcome: Sendable {
        case completed(AnnexJSON? = nil)
        case heldCompleted(AnnexJSON)
        case receipt(AnnexCommandReceipt)
        case heldReceipt(AnnexCommandReceipt)
        case rejected(code: String, message: String)
        case failed(message: String?)
        case thrown(AnnexTransportError)
    }

    private var continuation: AsyncThrowingStream<AnnexTransportEvent, Error>.Continuation?
    private(set) var subscriptionCount = 0
    private(set) var connectCount = 0
    private(set) var disconnectCount = 0
    private var connectErrors: [AnnexTransportError] = []
    private var nextGroupRolePostError: AnnexTransportError?
    private(set) var groupRolePosts: [(change: AnnexGroupRoleChange, epoch: String)] = []
    func failNextGroupRolePost(_ error: AnnexTransportError) { nextGroupRolePostError = error }
    func submitGroupRole(_ change: AnnexGroupRoleChange, epoch: String) async throws {
        groupRolePosts.append((change, epoch))
        if let error = nextGroupRolePostError { nextGroupRolePostError = nil; throw error }
    }

    /// One `permission-response` POST for a Dispatcher helper.
    struct HelperPermissionPost: Sendable, Equatable { var agentID: String; var requestID: String; var allow: Bool }
    private(set) var helperPermissionPosts: [HelperPermissionPost] = []
    private var nextHelperPermissionError: AnnexTransportError?
    func failNextHelperPermissionPost(_ error: AnnexTransportError) { nextHelperPermissionError = error }
    func respondToHelperPermission(agentID: String, requestID: String, allow: Bool) async throws {
        helperPermissionPosts.append(.init(agentID: agentID, requestID: requestID, allow: allow))
        if let error = nextHelperPermissionError { nextHelperPermissionError = nil; throw error }
    }

    // An async actor initializer avoids the coverage compiler rejecting a synchronous
    // initializer as implicitly nonisolated when used by the resume-preemption fixtures.
    init() async {}

    // Capabilities.
    private var epoch = "epoch"
    private var controlAvailable = true
    private var commands: [String] = ["chat.send", "agent.start", "chat.interrupt", "chat.permission", "chat.question", "chat.queue.remove"]
    private var features: [String: AnnexJSON] = [:]
    private var extraCapabilities: [String: AnnexJSON] = [:]

    // Catalog.
    private var projects: AnnexJSON = .array([.object(["id": .string("project"), "name": .string("Project")])])
    private var agents: AnnexJSON = .array([.object(["id": .string("agent"), "name": .string("Agent"), "status": .string("idle")])])
    private var projectsError: AnnexTransportError?

    // Other reads, keyed by route name (see `key(_:)`).
    private var reads: [String: Result<AnnexJSON, AnnexTransportError>] = [:]
    private var nextReadErrors: [String: AnnexTransportError] = [:]
    func failNextRead(_ route: String, _ error: AnnexTransportError) { nextReadErrors[route] = error }
    private var pauseNext: Set<String> = []
    private var paused: [String: CheckedContinuation<Void, Never>] = [:]
    func pauseNextRead(_ route: String) { pauseNext.insert(route) }
    func isReadPaused(_ route: String) -> Bool { paused[route] != nil }
    func resumeRead(_ route: String) { paused.removeValue(forKey: route)?.resume() }
    private(set) var readRoutes: [AnnexReadRouteRecord] = []
    /// A fixed latency for every read, to model round trips.
    private var readDelay: Duration = .zero
    func setReadDelay(_ value: Duration) { readDelay = value }
    /// The agent each `/chat` read addressed, in order.
    private(set) var chatReads: [String] = []
    /// Holds the next read of `route` and answers it, when resumed, with `value` rather than the route's current answer.
    private var heldValues: [String: AnnexJSON] = [:]
    func holdNextRead(_ route: String, returning value: AnnexJSON) { pauseNext.insert(route); heldValues[route] = value }
    // Per-project agents reads: their own lists, latencies and failures, and the most reads in flight at once.
    private var projectAgents: [String: AnnexJSON] = [:]
    private var projectAgentsDelay: [String: Duration] = [:]
    private var projectAgentsError: [String: AnnexTransportError] = [:]
    private var agentsInFlight = 0
    private(set) var maxAgentsInFlight = 0
    private(set) var agentsReadOrder: [String] = []
    func setAgents(_ value: AnnexJSON, forProject id: String) { projectAgents[id] = value }
    func setAgentsDelay(_ value: Duration, forProject id: String) { projectAgentsDelay[id] = value }
    func failAgents(_ error: AnnexTransportError?, forProject id: String) { projectAgentsError[id] = error }

    // Commands.
    private var outcomes: [Outcome] = []
    private var heldCommands: [String: (AnnexCommandReceipt, CheckedContinuation<AnnexCommandReceipt, Never>)] = [:]
    func releaseCommand() {
        let held = heldCommands
        heldCommands.removeAll()
        for (receipt, continuation) in held.values { continuation.resume(returning: receipt) }
    }
    /// Independently release overlapping writers; the other command stays genuinely suspended.
    func releaseCommand(commandID: String) {
        guard let (receipt, continuation) = heldCommands.removeValue(forKey: commandID) else { return }
        continuation.resume(returning: receipt)
    }
    private(set) var executed: [AnnexCommand] = []
    private(set) var bufferReads: [String] = []
    func agentBuffer(agentID: String) throws -> AnnexAgentBuffer {
        bufferReads.append(agentID)
        if let error = nextReadErrors.removeValue(forKey: "agentBuffer") { throw error }
        var response = AnnexHTTPResponse(status: 200, data: Data("Sample Antigravity terminal\r\n".utf8), contentType: "text/plain")
        response.outputSequence = 7; response.ptyColumns = 80; response.ptyRows = 24
        return try AnnexAgentBuffer(response: response)
    }
    private var recoveryOutcomes: [Outcome] = []
    private(set) var recovered: [AnnexCommand] = []
    func enqueueRecovery(_ outcome: Outcome) { recoveryOutcomes.append(outcome) }
    func isCommandHeld(_ id: String) -> Bool { heldCommands[id] != nil }

    func setEpoch(_ value: String) { epoch = value }
    func setControlAvailable(_ value: Bool) { controlAvailable = value }
    func setCommands(_ value: [String]) { commands = value }
    func addCommands(_ value: [String]) { commands += value }
    /// A versioned feature block such as `projectState` or `finishedQuickAgents`.
    func setFeature(_ name: String, _ value: AnnexJSON) { features[name] = value }
    /// Any other top-level capability field, such as `richContent` or `routes`.
    func setCapability(_ name: String, _ value: AnnexJSON) { extraCapabilities[name] = value }

    /// Answers artifact requests with raw HTTP responses, through the same decoder as live traffic.
    private var artifactHandler: (@Sendable (AnnexAgentArtifact.Request) throws -> AnnexHTTPResponse)?
    private(set) var artifactRequests: [AnnexAgentArtifact.Request] = []
    func onArtifact(_ handler: @escaping @Sendable (AnnexAgentArtifact.Request) throws -> AnnexHTTPResponse) { artifactHandler = handler }
    func agentArtifact(_ request: AnnexAgentArtifact.Request) async throws -> AnnexAgentArtifact.Reply {
        artifactRequests.append(request)
        _ = try request.route()
        guard let artifactHandler else { throw AnnexTransportError.unsupportedCapability("agentArtifacts") }
        return try request.decode(try artifactHandler(request))
    }
    func setProjects(_ value: AnnexJSON) { projects = value }
    func setAgents(_ value: AnnexJSON) { agents = value }
    func failProjects(_ error: AnnexTransportError?) { projectsError = error }
    func failNextConnect(_ error: AnnexTransportError) { connectErrors.append(error) }
    func setRead(_ route: String, _ value: AnnexJSON) { reads[route] = .success(value) }
    func failRead(_ route: String, _ error: AnnexTransportError) { reads[route] = .failure(error) }
    func enqueue(_ outcome: Outcome) { outcomes.append(outcome) }

    // MARK: Events

    func events() async -> AsyncThrowingStream<AnnexTransportEvent, Error> {
        subscriptionCount += 1
        let pair = AsyncThrowingStream<AnnexTransportEvent, Error>.makeStream(bufferingPolicy: .bufferingOldest(64))
        continuation = pair.continuation
        return pair.stream
    }
    private var snapshotOnConnect: (@Sendable () -> AnnexEnvelope)?
    private var provideConnectCapabilities = false
    private var pendingConnectCaps: AnnexJSON?
    func setSnapshotOnConnect(_ make: (@Sendable () -> AnnexEnvelope)?) { snapshotOnConnect = make }
    func setProvideConnectCapabilities(_ enabled: Bool) { provideConnectCapabilities = enabled }
    func takeConnectCapabilities() async -> AnnexJSON? {
        defer { pendingConnectCaps = nil }
        return pendingConnectCaps
    }
    /// Later connects start but report nothing, as at a computer that never answers; the test emits what happens.
    private var connectsSilently = false
    func setConnectSilently(_ silent: Bool = true) { connectsSilently = silent }
    /// Holds the next `connect` or `disconnect` until `resumeRead` with the same name. Like the real transport, a held
    /// connect whose caller was cancelled meanwhile throws instead of starting.
    private func holdStep(_ name: String) async {
        guard pauseNext.remove(name) != nil else { return }
        await withCheckedContinuation { paused[name] = $0 }
    }
    func connect() async throws {
        connectCount += 1
        if pauseNext.contains("connect") { await holdStep("connect"); try Task.checkCancellation() }
        if !connectErrors.isEmpty { throw connectErrors.removeFirst() }
        if provideConnectCapabilities { pendingConnectCaps = capabilitiesDocument }
        if connectsSilently { return }
        emit(.connection(.connected))
        if let make = snapshotOnConnect { emit(.message(make())) }
    }
    // Resume and lease.
    private(set) var resumePoints: [AnnexResumePoint?] = []
    /// What the next connect that names a point answers with, instead of a snapshot.
    private var resumptions: [AnnexResumption] = []
    func resumeNextConnect(_ resumption: AnnexResumption) { resumptions.append(resumption) }
    func connect(resumingFrom point: AnnexResumePoint?) async throws {
        resumePoints.append(point)
        guard point != nil, !resumptions.isEmpty else { return try await connect() }
        connectCount += 1
        if provideConnectCapabilities { pendingConnectCaps = capabilitiesDocument }
        emit(.connection(.connecting))
        emit(.resumed(resumptions.removeFirst()))
        emit(.connection(.connected))
    }
    private(set) var leases: [Duration?] = []
    private(set) var foregrounds = 0
    private var answersProbes = false
    func setAnswersProbes(_ value: Bool) { answersProbes = value }
    func probeLiveness(timeout: Duration) async -> Bool { answersProbes }
    func beginBackgroundLease(_ duration: Duration?) async -> Bool { leases.append(duration); await holdStep("lease"); return true }
    func resumeForeground() async -> Bool { foregrounds += 1; return true }

    /// Conditional reads: answers queued per route come first, then the route's plain answer with no ETag.
    private var conditional: [String: [AnnexConditionalRead]] = [:]
    private(set) var validators: [String?] = []
    func enqueueRead(_ route: String, _ value: AnnexJSON?, etag: String? = nil) { conditional[route, default: []].append(.init(value: value, etag: etag)) }
    func discardReads(_ route: String) { conditional[route] = nil }
    func read(_ route: AnnexReadRoute, ifNoneMatch etag: String?) async throws -> AnnexConditionalRead {
        let name = Self.key(route)
        validators.append(etag)
        guard conditional[name]?.isEmpty == false else { return .init(value: try await read(route), etag: nil) }
        readRoutes.append(.init(route))
        let answer = conditional[name]!.removeFirst()
        if pauseNext.remove(name) != nil { await withCheckedContinuation { paused[name] = $0 } }
        return answer
    }

    func disconnect() async { disconnectCount += 1; emit(.connection(.disconnected)); await holdStep("disconnect") }
    func emit(_ event: AnnexTransportEvent) { continuation?.yield(event) }

    // MARK: Voice

    /// Every voice request this transport (one pairing at one route) received, in order.
    private(set) var voiceRoutes: [AnnexVoiceRoute] = []
    private var voiceTag = "scripted"
    private var voiceScript: [AnnexHTTPResponse] = []
    private var voiceHoldAt: Int?
    private var heldVoice: CheckedContinuation<Void, Never>?
    var isVoiceHeld: Bool { heldVoice != nil }
    /// Session ids and answer SDPs from this transport carry the tag, so tests can tell pairings and routes apart.
    func setVoiceTag(_ tag: String) { voiceTag = tag }
    /// Responses used before the defaults, in order.
    func scriptVoice(_ responses: [AnnexHTTPResponse]) { voiceScript += responses }
    /// Holds the n-th voice request (1-based) after it is recorded, until `releaseVoice`.
    func holdVoiceRequest(number: Int) { voiceHoldAt = number }
    func releaseVoice() { heldVoice?.resume(); heldVoice = nil }
    func voice(_ route: AnnexVoiceRoute, body: Data?) async throws -> AnnexHTTPResponse {
        voiceRoutes.append(route)
        let number = voiceRoutes.count
        if voiceHoldAt == number { voiceHoldAt = nil; await withCheckedContinuation { heldVoice = $0 } }
        if !voiceScript.isEmpty { return voiceScript.removeFirst() }
        switch route {
        case .start: return .init(status: 200, data: Data(#"{"sessionId":"\#(voiceTag)-\#(number)","answerSdp":"v=0 \#(voiceTag)-answer-\#(number)"}"#.utf8))
        case .reoffer: return .init(status: 200, data: Data(#"{"answerSdp":"v=0 \#(voiceTag)-reanswer-\#(number)"}"#.utf8))
        case .hangUp: return .init(status: 204, data: Data())
        case .summary, .transcript, .catalog, .catalogWithProviderReason, .groupHosts, .groupPrepareAdd, .groupAdd, .groupSnapshot, .groupControl:
            return .init(status: 404, data: Data())
        }
    }
    /// `voice.heartbeat` frames this transport was asked to send (session id, seq, playbackDrained).
    private(set) var voiceHeartbeats: [(sessionID: String, seq: Int, playbackDrained: Bool)] = []
    func sendVoiceHeartbeat(sessionID: String, seq: Int, playbackDrained: Bool) async throws {
        voiceHeartbeats.append((sessionID, seq, playbackDrained))
    }
    /// Ends the event stream, as when the socket closes underneath the subscription.
    func finishEvents(throwing error: Error? = nil) {
        if let error { continuation?.finish(throwing: error) } else { continuation?.finish() }
    }

    // MARK: Reads

    func fullEvent(agentID: String, sessionID: String, sequence: Int64) async throws -> AnnexFullEvent {
        guard let result = reads["fullEvent"] else { throw AnnexTransportError.disconnected }
        let body = try result.get()
        return try AnnexFullEvent(data: JSONEncoder().encode(body), agentID: agentID, sessionID: sessionID, sequence: sequence)
    }

    static func key(_ route: AnnexReadRoute) -> String {
        switch route {
        case .capabilities: "capabilities"
        case .network: "network"
        case .projects: "projects"
        case .agents: "agents"
        case .agentState: "agentState"
        case .chat: "chat"
        case .chatSessions: "chatSessions"
        case .chatContent: "chatContent"
        case .chatLink: "chatLink"
        case .chatHistory: "chatHistory"
        case .chatTail: "chatTail"
        case .createOptions: "createOptions"
        case .agentSettings: "agentSettings"
        case .helperRouting: "helperRouting"
        case .dispatcherSettings: "dispatcherSettings"
        case .handoffs: "handoffs"
        case .handoffTargets: "handoffTargets"
        case .groupRoles: "groupRoles"
        case .groupRoleOutcome: "groupRoleOutcome"
        case .gitStatus: "gitStatus"
        case .gitDiff: "gitDiff"
        default: "other"
        }
    }

    private var capabilitiesDocument: AnnexJSON {
        var caps: [String: AnnexJSON] = [
            "version": .integer(1), "epoch": .string(epoch), "controlAuth": .string("mtls-pinned-client"), "client": .object(["version": .string("0.43.0")]),
            "controlAvailable": .bool(controlAvailable),
            "idempotency": .object(["scope": .string("client"), "maxEntries": .integer(256), "ttlMs": .integer(60000)]),
            "commands": .array(commands.map(AnnexJSON.string)),
        ]
        caps.merge(features) { _, new in new }
        caps.merge(extraCapabilities) { _, new in new }
        return .object(caps)
    }

    private(set) var contentReadLimits: [Int] = []
    func read(_ route: AnnexReadRoute, maximumBytes: Int) async throws -> AnnexJSON {
        contentReadLimits.append(maximumBytes)
        let value = try await read(route)
        guard try JSONEncoder().encode(value).count <= maximumBytes else { throw AnnexTransportError.responseTooLarge }
        return value
    }
    func read(_ route: AnnexReadRoute) async throws -> AnnexJSON {
        readRoutes.append(.init(route))
        if case .chat(let agent) = route { chatReads.append(agent) }
        if readDelay > .zero { try? await Task.sleep(for: readDelay) }
        if case .agents(let id) = route, projectAgentsDelay[id] != nil || projectAgents[id] != nil || projectAgentsError[id] != nil {
            agentsReadOrder.append(id)
            agentsInFlight += 1
            maxAgentsInFlight = max(maxAgentsInFlight, agentsInFlight)
            defer { agentsInFlight -= 1 }
            if let delay = projectAgentsDelay[id] { try? await Task.sleep(for: delay) }
            if let error = projectAgentsError[id] { throw error }
            return projectAgents[id] ?? agents
        }
        let name = Self.key(route)
        if let error = nextReadErrors.removeValue(forKey: name) { throw error }
        if pauseNext.remove(name) != nil {
            await withCheckedContinuation { paused[name] = $0 }
            if let held = heldValues.removeValue(forKey: name) { return held }
        }
        if let result = reads[Self.key(route)] { return try result.get() }
        switch route {
        case .capabilities: return capabilitiesDocument
        case .projects:
            if let projectsError { throw projectsError }
            return projects
        case .agents: return agents
        default:
            switch reads[Self.key(route)] {
            case .success(let value)?: return value
            case .failure(let error)?: throw error
            case nil: throw AnnexTransportError.unsupportedCapability("fixture")
            }
        }
    }

    /// Icon bytes by id, served as the desktop does: a matching `If-None-Match` gets a 304 without them.
    private var icons: [String: Data] = [:]
    private(set) var iconValidators: [String?] = []
    func setIcon(_ data: Data, id: String) { icons[id] = data }
    func icon(kind: String, id: String, version: String, ifNoneMatch: String?) async throws -> AnnexHTTPResponse {
        iconValidators.append(ifNoneMatch)
        guard let data = icons[id] else { return .init(status: 404, data: Data()) }
        let etag = "\"\(version)\""
        guard ifNoneMatch != etag else { return .init(status: 304, data: Data(), etag: etag) }
        return .init(status: 200, data: data, contentType: "image/png", etag: etag)
    }

    // MARK: Commands

    func execute(_ command: AnnexCommand) async throws -> AnnexCommandReceipt {
        executed.append(command)
        let outcome = outcomes.isEmpty ? .completed(nil) : outcomes.removeFirst()
        return try await receipt(for: command, outcome: outcome)
    }

    func recoverCommandReceipt(_ command: AnnexCommand) async throws -> AnnexCommandReceipt {
        recovered.append(command)
        guard !recoveryOutcomes.isEmpty else { throw AnnexTransportError.commandOutcomeUnknown(commandID: command.commandID) }
        return try await receipt(for: command, outcome: recoveryOutcomes.removeFirst())
    }

    private func receipt(for command: AnnexCommand, outcome: Outcome) async throws -> AnnexCommandReceipt {
        let status: String, error: AnnexJSON, result: AnnexJSON
        switch outcome {
        case .receipt(let receipt): return receipt
        case .heldReceipt(let receipt):
            return await withCheckedContinuation { heldCommands[command.commandID] = (receipt, $0) }
        case .completed(let value): status = "completed"; error = .null; result = value ?? .null
        case .heldCompleted(let value): status = "completed"; error = .null; result = value
        case .rejected(let code, let message):
            status = "rejected"; error = .object(["code": .string(code), "message": .string(message)]); result = .null
        case .failed(let message):
            status = "failed"; result = .null
            error = message.map { .object(["code": .string("failed"), "message": .string($0)]) } ?? .null
        case .thrown(let thrown): throw thrown
        }
        let receipt = try AnnexJSON.object(["version": .integer(1), "epoch": .string(epoch), "commandId": .string(command.commandID),
                                     "status": .string(status), "error": error, "result": result]).decode(AnnexCommandReceipt.self)
        if case .heldCompleted = outcome {
            return await withCheckedContinuation { heldCommands[command.commandID] = (receipt, $0) }
        }
        return receipt
    }
}

/// A read the fake answered, kept as plain values for assertions.
struct AnnexReadRouteRecord: Sendable, Equatable {
    var name: String
    var mediaRef: String?
    var filePath: String?
    var href: String?
    var sessionID: String?
    var projectID: String?
    var agentID: String?
    var limit: Int?
    var afterSeq: Int64?
    var cursor: String?
    var beforeSeq: Int64?
    init(_ route: AnnexReadRoute) {
        name = ScriptedAnnexTransport.key(route)
        switch route {
        case .handoffs(let agent, let cursor, _): agentID = agent; self.cursor = cursor
        case .handoffTargets(let agent, _, _): agentID = agent
        case .chatContent(_, let ref, let path): mediaRef = ref; filePath = path
        case .chatLink(_, let link): href = link
        case .chatHistory(_, let session, let before, let limit): sessionID = session; beforeSeq = before; self.limit = limit
        case .chatTail(_, let session, let after, let limit): sessionID = session; afterSeq = after; self.limit = limit
        case .helperRouting(let project, let agent): projectID = project; agentID = agent
        default: break
        }
    }
}

/// One live service with a store observing it, registered with a scripted desktop.
@MainActor struct LiveServiceHarness {
    static let hostID = "01:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef"
    let target = CompanionTarget(hostID: hostID, projectID: "project", agentID: "agent")
    var project: CompanionProjectTarget { .init(hostID: Self.hostID, projectID: "project") }
    let transport: ScriptedAnnexTransport
    let service: CompanionLiveService
    let store: CompanionStore

    /// `configure` runs before the host is registered, so the first catalog refresh already sees it.
    static func start(alias: String = "Fixture", waitForConnection: Bool = true, iconStore: CompanionIconStore? = nil,
                      configure: (ScriptedAnnexTransport) async -> Void = { _ in },
                      prepare: (CompanionLiveService) -> Void = { _ in }) async throws -> LiveServiceHarness {
        let transport = await ScriptedAnnexTransport()
        await configure(transport)
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/harness-icons/\(UUID().uuidString)")
        let service = CompanionLiveService(iconStore: iconStore ?? CompanionIconStore(directory: root))
        prepare(service)
        let store = CompanionStore(service: service)
        store.start()
        let harness = LiveServiceHarness(transport: transport, service: service, store: store)
        await service.register(.init(host: try trustedHost(), alias: alias, transport: transport))
        if waitForConnection { try await harness.waitUntil { harness.host?.connection == .connected } }
        return harness
    }

    static func trustedHost() throws -> TrustedAnnexHost {
        try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "127.0.0.1", port: 8443), verifiedHostID: hostID,
                             verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "01", count: 32)))
    }

    var host: CompanionHost? { store.hosts.first { $0.id == Self.hostID } }

    func stop() {
        store.stop()
        service.remove(hostID: Self.hostID)
    }


    func waitUntil(_ condition: () async -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await CompanionDomainTests.waitUntil(sourceLocation: sourceLocation, condition)
    }

    /// Emits a resync and waits for the catalog refresh it schedules, so new capabilities apply.
    /// It follows the service's own events, subscribed before the resync: the host goes synchronizing, then
    /// connected once the refresh has applied everything. Then it waits for the store to show that same host.
    /// Read counts or the store's view alone can't say this: the store may still show the connection from before.
    func refreshCatalog(allowingFailure: Bool = false, timeout: Duration = .seconds(45), sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let events = service.events()
        await transport.emit(.resyncRequired(.reconnected))
        enum Outcome { case refreshed(CompanionHost), failed(String), timedOut }
        let watcher = Task { @MainActor () -> Outcome in
            var synchronizing = false
            for await event in events {
                guard case .hosts(let hosts) = event, let host = hosts.first(where: { $0.id == Self.hostID }) else { continue }
                if host.connection == .synchronizing { synchronizing = true }
                else if synchronizing {
                    if host.connection == .connected { return .refreshed(host) }
                    if case .failed(let message) = host.connection {
                        return allowingFailure ? .refreshed(host) : .failed(message)
                    }
                }
            }
            return .timedOut
        }
        let timer = Task { try await Task.sleep(for: timeout); watcher.cancel() }
        let outcome = await watcher.value
        timer.cancel()
        switch outcome {
        case .refreshed(let refreshed):
            if host != refreshed { await Task.yield() }
            try await waitUntil({ host == refreshed }, sourceLocation: sourceLocation)
        case .failed(let message):
            Issue.record("Catalog refresh failed unexpectedly: \(message)", sourceLocation: sourceLocation)
            throw AnnexTransportError.disconnected
        case .timedOut:
            Issue.record("Timed out waiting for the catalog refresh", sourceLocation: sourceLocation)
            throw AnnexTransportError.disconnected
        }
    }

    /// A chat snapshot for `session` with one assistant message, so commands have a session to address.
    static func chatSnapshot(session: String = "s1", events extra: [AnnexJSON] = [], fields: [String: AnnexJSON] = [:]) -> AnnexJSON {
        var snapshot: [String: AnnexJSON] = [
            "sessionId": .string(session), "state": .string("idle"),
            "events": .array([chatEvent(session, sequence: 1, type: "agent_message", data: ["messageId": .string("hello"), "text": .string("Hello")])] + extra),
            "capabilities": .object(["chat": .bool(true)]),
        ]
        snapshot.merge(fields) { _, new in new }
        return .object(snapshot)
    }

    static func chatEvent(_ session: String, sequence: Int64, type: String, data: [String: AnnexJSON]) -> AnnexJSON {
        .object(["sessionId": .string(session), "seq": .integer(sequence), "type": .string(type), "data": .object(data)])
    }

    /// Loads the agent's chat so commands addressed to its session can be sent.
    func loadSession(_ snapshot: AnnexJSON = chatSnapshot()) async throws {
        await transport.setRead("chat", snapshot)
        _ = try await service.history(for: target)
    }

    func snapshotEvent(_ fields: [String: AnnexJSON]) -> AnnexTransportEvent {
        var payload: [String: AnnexJSON] = [
            "projects": .array([.object(["id": .string("project"), "name": .string("Project")])]),
            "agents": .object(["project": .array([.object(["id": .string("agent"), "name": .string("Agent"), "status": .string("idle")])])]),
        ]
        payload.merge(fields) { _, new in new }
        return .message(.init(type: "snapshot", payload: .object(payload)))
    }
}

/// The text of a service error, for asserting on the message the user sees.
@MainActor func serviceErrorText(_ body: () async throws -> Void) async -> String? {
    do { try await body(); return nil }
    catch let error as CompanionServiceError { return error.errorDescription }
    catch { return "\(type(of: error)): \(error)" }
}

/// The case of a service error, without its text.
enum ServiceErrorKind: Equatable { case unavailable, rejected, uncertain, other, none }
@MainActor func serviceErrorKind(_ body: () async throws -> Void) async -> ServiceErrorKind {
    do { try await body(); return .none }
    catch let error as CompanionServiceError {
        switch error { case .unavailable: return .unavailable; case .rejected, .incompleteRepresentation, .wrongMachine, .voiceCallActive: return .rejected; case .uncertain: return .uncertain }
    } catch { return .other }
}
