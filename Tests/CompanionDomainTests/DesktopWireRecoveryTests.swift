import AnnexTestSupport
import Foundation
import Testing
import Observation
@testable import ClubhouseTransport
@testable import CompanionDomain

// Wire consequences of desktop #2665 head 2ed9286b34c734b3ba2bb01176729b6a2401e0bc.
// Uses the production AnnexTransport/cursor, CompanionLiveService and CompanionStore.
private actor RecoverySocket: AnnexWebSocket {
    private var queue: [Data] = []
    private var pending: CheckedContinuation<Data, Error>?
    private(set) var closed = false
    var gap = false
    var replay: [AnnexEnvelope] = []
    private var attachAck: AnnexEnvelope?
    private(set) var attachRequests = 0
    /// The buffer is `bytes` of "x", built with one memset; per-element String(repeating:) held a pool thread for seconds at 66 MB.
    func configureAttach(bytes: Int) {
        attachAck = .init(type: "pty:attach:ack", payload: .object(["agentId": .string("agent"), "buffer": .string(String(decoding: Data(repeating: UInt8(ascii: "x"), count: bytes), as: UTF8.self)), "cols": .integer(120), "rows": .integer(40)]))
    }
    func setReplay(_ frames: [AnnexEnvelope], gap: Bool = false) { replay = frames; self.gap = gap }
    func receive() async throws -> Data {
        if closed { throw AnnexTransportError.disconnected }
        if !queue.isEmpty { return queue.removeFirst() }
        return try await withCheckedThrowingContinuation { pending = $0 }
    }
    func push(_ frames: [AnnexEnvelope]) throws {
        guard !closed else { throw AnnexTransportError.disconnected }
        for frame in frames {
            let bytes = try JSONEncoder().encode(frame)
            if let pending { self.pending = nil; pending.resume(returning: bytes) }
            else { queue.append(bytes) }
        }
    }
    func send(_ bytes: Data) throws {
        let frame = try JSONDecoder().decode(AnnexJSON.self, from: bytes)
        if frame["type"]?.string == "pty:attach" {
            attachRequests += 1
            if let attachAck { try push([attachAck]) }
            return
        }
        guard frame["type"]?.string == "mobile:replay" else { return }
        if gap { try push([.init(type: "replay:gap", epoch: "epoch")]); return }
        let since = frame["since"]?.integer ?? 0
        try push([.init(type: "replay:start", epoch: "epoch")])
        try push(replay.filter { ($0.seq ?? 0) > since }.map {
            AnnexEnvelope(type: $0.type, payload: $0.payload, seq: $0.seq, replayed: true, epoch: "epoch")
        })
        try push([.init(type: "replay:end", epoch: "epoch")])
    }
    func ping() throws { if closed { throw AnnexTransportError.disconnected } }
    func close() { closed = true; pending?.resume(throwing: AnnexTransportError.disconnected); pending = nil }
}
private actor RecoveryIO: AnnexIO {
    let identity = AnnexPairingIdentity()
    private var reads: [String: AnnexJSON] = [:]
    private var extraCapabilities: [String: AnnexJSON] = [:]
    func setRead(_ name: String, _ value: AnnexJSON) { reads[name] = value }
    func setCapability(_ name: String, _ value: AnnexJSON) { extraCapabilities[name] = value }
    private var capabilities: AnnexJSON {
        var fields: [String: AnnexJSON] = ["version": .integer(1), "epoch": .string("epoch"), "controlAuth": .string("mtls-pinned-client"), "controlAvailable": .bool(true), "commands": .array([]), "idempotency": .object(["scope": .string("peer-and-epoch"), "maxEntries": .integer(2048), "ttlMs": .integer(3600000)])]
        fields.merge(extraCapabilities) { _, new in new }
        return .object(fields)
    }
    private(set) var sockets: [RecoverySocket] = []
    private var oversizeUntil: Date?
    private var recoverAfterWindow = false
    private var terminalAckBytes: Int?
    func configureTerminal(bytes: Int) { terminalAckBytes = bytes }
    private var recoveryTask: Task<Void, Never>?
    func simulateOversizeWindow(seconds: TimeInterval) {
        oversizeUntil = Date().addingTimeInterval(seconds)
        recoverAfterWindow = true
        recoveryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            await self?.finishOversizeWindow()
        }
    }
    private func finishOversizeWindow() async {
        oversizeUntil = nil
        for socket in sockets where await !socket.closed {
            try? await socket.push([recoverySnapshot(105)])
        }
    }
    func perform(_ request: URLRequest) async throws -> AnnexHTTPResponse {
        let path = request.url?.path ?? ""
        let body: AnnexJSON
        if path.hasSuffix("/identity") {
            body = try .object(["publicKey": .string(identity.publicKeyBase64), "fingerprint": .string(AnnexPairingIdentity.fingerprint(publicKeyBase64: identity.publicKeyBase64))])
        } else if path.hasSuffix("/capabilities") { body = capabilities }
        else if path.hasSuffix("/projects") { body = .array([.object(["id": .string("project"), "name": .string("Project")])]) }
        else if path.hasSuffix("/agents") { body = .array([.object(["id": .string("agent"), "name": .string("Agent"), "status": .string("idle")])]) }
        else if path.hasSuffix("/chat") {
            if request.url?.query != nil { body = reads["chatHistory"] ?? .null }
            else { body = reads["chat"] ?? .null }
        } else { body = .object([:]) }
        return try AnnexHTTPResponse(status: 200, data: JSONEncoder().encode(body))
    }
    func openWebSocket(_ request: URLRequest) async throws -> any AnnexWebSocket {
        let socket = RecoverySocket(); sockets.append(socket)
        if let terminalAckBytes {
            await socket.configureAttach(bytes: terminalAckBytes)
            try await socket.push([recoverySnapshot(0)])
        }
        if let oversizeUntil, Date() < oversizeUntil {
            try await socket.push([.init(type: "error", payload: .object(["message": .string("snapshot_failed")]))])
        } else if recoverAfterWindow {
            try await socket.push([recoverySnapshot(105)])
        }
        return socket
    }
}
private func recoveryEvent(_ type: String, _ seq: Int64, _ data: [String: AnnexJSON]) -> AnnexJSON {
    .object(["sessionId": .string("s1"), "seq": .integer(seq), "type": .string(type), "data": .object(data)])
}
private let recoveryBaseEvents = [
    recoveryEvent("session_started", 1, ["capabilities": .object(["chat": .bool(true)])]),
    recoveryEvent("user_message", 2, ["messageId": .string("q"), "delivery": .string("queued"), "content": .array([])]),
    recoveryEvent("tool_call", 3, ["toolCallId": .string("t"), "status": .string("in_progress"), "rawOutput": .string("partial")]),
    recoveryEvent("turn_started", 4, [:]),
    recoveryEvent("agent_message_chunk", 5, ["messageId": .string("answer"), "text": .string("part")]),
    recoveryEvent("queue_state", 6, ["queuedMessageIds": .array([.string("q")])]),
    recoveryEvent("permission_request", 7, ["requestId": .string("p"), "options": .array([])]),
]
private let recoveryFinalEvents = [
    recoveryEvent("agent_message", 8, ["messageId": .string("answer"), "text": .string("Final answer")]),
    recoveryEvent("tool_call_update", 9, ["toolCallId": .string("t"), "status": .string("completed"), "rawOutput": .string("done")]),
    recoveryEvent("queue_state", 10, ["queuedMessageIds": .array([]), "transition": .object(["messageIds": .array([.string("q")]), "status": .string("delivered")])]),
    recoveryEvent("permission_resolved", 11, ["requestId": .string("p"), "decision": .string("allow")]),
    recoveryEvent("session_state", 12, ["state": .string("idle")]),
]
private func recoveryHistory(final: Bool) -> AnnexJSON {
    .object(["sessionId": .string("s1"), "state": .string(final ? "idle" : "waiting_permission"),
             "events": .array(recoveryBaseEvents + (final ? recoveryFinalEvents : [])), "capabilities": .object(["chat": .bool(true)]),
             "queuedMessageIds": .array(final ? [] : [.string("q")]), "queueStateSeq": .integer(final ? 10 : 6), "queueRemovalSupported": .bool(true)])
}
private func recoveryFrames() -> [AnnexEnvelope] {
    recoveryFinalEvents.enumerated().map { index, event in
        .init(type: "chat:event", payload: .object(["agentId": .string("agent"), "event": event]), seq: 101 + Int64(index), epoch: "epoch")
    }
}
private func recoverySnapshot(_ seq: Int64, fresh: Bool = true, name: String = "Project") -> AnnexEnvelope {
    let quick: AnnexJSON = .object(["id": .string("q5"), "name": .string("New helper"), "kind": .string("quick"), "status": .string("running")])
    let helper: AnnexJSON = .object(["requestId": .string("hstart_1"), "kind": .string("start"), "projectId": .string("project"), "requester": .object(["agentId": .string("agent")])])
    return .init(type: "snapshot", payload: .object([
        "projects": .array([.object(["id": .string("project"), "name": .string(name)])]),
        "agents": .object(["project": .array([.object(["id": .string("agent"), "name": .string("Agent"), "status": .string("running")])])]),
        "quickAgents": .object(["project": .array(fresh ? [quick] : [])]), "helperRequests": .array(fresh ? [] : [helper])]), lastSeq: seq, epoch: "epoch")
}
@MainActor private struct RecoveryHarness {
    let io: RecoveryIO
    let transport: AnnexTransport
    let service: CompanionLiveService
    let store: CompanionStore
    let target: CompanionTarget
    let clock: AnnexManualClock
    let monitor: AsyncThrowingStream<AnnexTransportEvent, Error>
    var host: CompanionHost? { store.hosts.first }
    static func start(liveClock: Bool = false, oversizeWindow: TimeInterval? = nil, terminalAckBytes: Int? = nil,
                      beforeInitialHistory: (@MainActor (Self) async throws -> Void)? = nil) async throws -> Self {
        let io = RecoveryIO(), clock = AnnexManualClock()
        if let oversizeWindow { await io.simulateOversizeWindow(seconds: oversizeWindow) }
        if let terminalAckBytes {
            await io.configureTerminal(bytes: terminalAckBytes)
            await io.setCapability("terminal", .object(["version": .integer(1), "agentAttach": .bool(true), "projectShell": .bool(true), "agentShell": .bool(true)]))
        }
        await io.setRead("chat", recoveryHistory(final: false))
        await io.setRead("chatHistory", recoveryHistory(final: false))
        let id = try AnnexPairingIdentity.fingerprint(publicKeyBase64: io.identity.publicKeyBase64)
        let host = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "127.0.0.1", port: 4321), verifiedHostID: id,
            verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "ab", count: 32)))
        let credentials = MemoryAnnexCredentialStore()
        await credentials.save(try AnnexCredential(bearerToken: "fake-only"), for: id)
        let transport = AnnexTransport(host: host, credentials: credentials, io: io, eventCapacity: 2048, telemetry: AnnexTelemetry(), clock: liveClock ? .live : clock.clock)
        let monitor = await transport.events()
        let service = CompanionLiveService(), store = CompanionStore(service: service)
        store.start()
        await service.register(.init(host: host, alias: "Fixture", transport: transport))
        let result = Self(io: io, transport: transport, service: service, store: store, target: .init(hostID: id, projectID: "project", agentID: "agent"), clock: clock, monitor: monitor)
        try await result.wait { await io.sockets.count == 1 }
        try await beforeInitialHistory?(result)
        if terminalAckBytes != nil { try await result.waitForInitialCatalog() }
        let beforeLoad = result.host.map { (connection: $0.connection, canReadHistory: $0.canReadHistory, catalog: $0.hasLoadedCatalog,
                                            catalogRefreshFailed: $0.catalogRefreshFailed) }
        await store.load(result.target)
        // Diagnostic context only (#1051): on CI this has failed with no history and no recorded wait timeout.
        // Name which early return the initial load took; the expectation itself is unchanged.
        #expect(store.conversation(for: result.target).lastSequence == 7,
                "\(initialLoadContext(store.conversation(for: result.target), before: beforeLoad, after: result.host))")
        return result
    }
    /// Which path the initial load took, from observable state only:
    /// deferred (the load found the host reconnecting, offline or failed), read error, still loading under another
    /// owner, or retired (a read that ended with no items, no error and a resync flag: its generation was dropped).
    private static func initialLoadContext(_ conversation: CompanionConversation,
                                           before: (connection: CompanionConnection, canReadHistory: Bool, catalog: Bool,
                                                     catalogRefreshFailed: Bool)?,
                                           after host: CompanionHost?) -> String {
        let path: String
        // Mirrors CompanionStore.historyReadIsDeferred: a failed catalog refresh on a live connection still reads.
        switch (before?.connection, conversation) {
        case (.reconnecting?, _), (.offline?, _): path = "deferred"
        case (.failed?, _) where before?.catalogRefreshFailed == false: path = "deferred"
        case (_, let c) where c.error != nil: path = "read error"
        case (_, let c) where c.isLoading: path = "still loading under another owner"
        case (_, let c) where !c.isLoaded && c.requiresResync: path = "retired"
        case (_, let c) where c.isLoaded: path = "loaded"
        default: path = "not started"
        }
        let start = before.map { "connection=\($0.connection) canReadHistory=\($0.canReadHistory) catalog=\($0.catalog)" } ?? "no host"
        let end = host.map { "connection=\($0.connection) canReadHistory=\($0.canReadHistory) catalog=\($0.hasLoadedCatalog)" } ?? "no host"
        return "initial load path=\(path); before load: \(start); after load: \(end); "
            + "conversation: isLoading=\(conversation.isLoading) isLoaded=\(conversation.isLoaded) "
            + "requiresResync=\(conversation.requiresResync) error=\(conversation.error ?? "nil") "
            + "lastSequence=\(conversation.lastSequence.map(String.init) ?? "nil") items=\(conversation.items.count)"
    }
    /// Terminal fixtures queue a first snapshot themselves. Socket allocation
    /// precedes both that snapshot and the store consuming its catalog report.
    /// Other recovery scenarios deliberately start before their first snapshot.
    private func waitForInitialCatalog() async throws {
        let (changes, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { wake.finish() }
        var iterator = changes.makeAsyncIterator()
        while true {
            let ready = withObservationTracking {
                host?.connection == .connected && host?.hasLoadedCatalog == true && host?.agent(for: target) != nil
            } onChange: { wake.yield(()) }
            if ready { return }
            // AsyncStream cancellation ends the wait; no polling budget or sleep
            // stands in for the connected catalog the history load depends on.
            guard await iterator.next() != nil else { throw CancellationError() }
        }
    }
    func wait(_ predicate: () async -> Bool) async throws {
        for _ in 0..<1000 { if await predicate() { return }; try await Task.sleep(for: .milliseconds(5)) }
        Issue.record("Recovery condition timed out"); throw AnnexTransportError.disconnected
    }
    func makeHistoryFresh() async {
        await io.setRead("chat", recoveryHistory(final: true))
        await io.setRead("chatHistory", recoveryHistory(final: true))
    }
    func reconnectAfterGap() async throws -> [AnnexResyncReason] {
        var reasons: [AnnexResyncReason] = []
        var delay = 0.0
        for try await event in monitor {
            if case .resyncRequired(let reason) = event { reasons.append(reason) }
            if case .connection(.reconnecting(_, let seconds)) = event { delay = seconds; break }
        }
        await clock.waitForSleepers(1)
        clock.advance(by: .seconds(delay + 0.001))
        try await wait { await io.sockets.count == 2 }
        let next = try #require(await io.sockets.last)
        try await next.push([recoverySnapshot(105)])
        try await wait { host?.connection == .connected && store.conversation(for: target).requiresResync }
        // This is the full-history load the store requests from its resync flag, as the conversation UI does.
        await store.load(target, force: true)
        return reasons
    }
    /// History returns directly, but agent status arrives through Store's separate
    /// event consumer. Join the published value, not an assumed success status.
    func waitForPublishedAgent() async throws {
        var reports = service.events().makeAsyncIterator()
        guard case .hosts(let hosts)? = await reports.next(),
              let initial = hosts.first(where: { $0.id == target.hostID })?.agent(for: target) else {
            Issue.record("Recovery service did not publish the target agent")
            throw AnnexTransportError.disconnected
        }
        if host?.agent(for: target) == initial { return }
        let updates = service.events()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { [self, initial] in
                try await observePublishedAgent(initial: initial, updates: updates)
            }
            group.addTask {
                try await Task.sleep(for: .seconds(60))
                Issue.record("Store did not consume the published recovery agent within 60 seconds")
                throw AnnexTransportError.disconnected
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    private func observePublishedAgent(initial: CompanionAgent, updates: AsyncStream<CompanionEvent>) async throws {
        let (changes, wake) = AsyncStream<CompanionAgent?>.makeStream(bufferingPolicy: .bufferingNewest(8))
        defer { wake.finish() }
        let targetID = target
        let feed = Task {
            for await event in updates {
                if case .hosts(let hosts) = event,
                   let newer = hosts.first(where: { $0.id == targetID.hostID })?.agent(for: targetID) {
                    wake.yield(newer)
                }
            }
        }
        defer { feed.cancel() }
        var expected = initial
        var iterator = changes.makeAsyncIterator()
        while true {
            let received = withObservationTracking {
                host?.agent(for: targetID) == expected
            } onChange: { wake.yield(nil) }
            if received { return }
            guard let change = await iterator.next() else { throw CancellationError() }
            if let newer = change { expected = newer }
        }
    }

    func assertFinal() async throws {
        try await waitForPublishedAgent()
        let items = store.conversation(for: target).items
        #expect(items.contains { if case .message(let m) = $0 { m.id == "answer" && m.text == "Final answer" } else { false } })
        #expect(items.contains { if case .tool(let t) = $0 { t.id == "t" && t.state == .completed && t.output == "done" } else { false } })
        #expect(items.contains { if case .message(let m) = $0 { m.id == "q" && m.queueState == .delivered } else { false } })
        #expect(items.contains { if case .approval(let p) = $0 { p.id == "p" && p.resolution == .allowed } else { false } })
        #expect(host?.agent(for: target)?.status == .idle)
        #expect(host?.projects.first?.agents.filter { $0.id.agentID == "q5" }.count == 1)
        #expect(host?.helperRequests.isEmpty == true)
    }
    func stop() async { await transport.disconnect(); store.stop(); service.remove(hostID: target.hostID) }
}

@Suite @MainActor struct DesktopWireRecoveryTests {
    @Test(arguments: [false, true])
    func firstSnapshotJumpAndLostReplayBufferRecoverAllState(lostReplay: Bool) async throws {
        let h = try await RecoveryHarness.start()
        let socket = try #require(await h.io.sockets.first)
        await h.makeHistoryFresh()
        await socket.setReplay(recoveryFrames(), gap: lostReplay)
        // The retained suffix is already queued ahead of the replay response; 147 closes on the jump.
        try await socket.push(lostReplay ? [recoverySnapshot(100)] : [recoverySnapshot(100), recoveryFrames().last!])
        let reasons = try await h.reconnectAfterGap()
        #expect(reasons.contains(lostReplay ? .replayGap : .sequenceGap))
        try await h.assertFinal()
        print("Head2ed9286 \(lostReplay ? "lost replay buffer" : "first snapshot + overflow seq jump"): real run reconnect + required full history restores chat/tool/queue/approval/catalog/helper state")
        await h.stop()
    }

    @Test func publicationBarrierDoesNotAssumeAnIdleAgent() async throws {
        let h = try await RecoveryHarness.start()
        let socket = try #require(await h.io.sockets.first)
        try await socket.push([recoverySnapshot(100, fresh: false)])
        try await h.wait { h.host?.connection == .connected && h.host?.agent(for: h.target) != nil }
        try await h.waitForPublishedAgent()
        #expect(h.host?.agent(for: h.target)?.status == .approval,
                "The barrier must join the actual report, never wait for an idle outcome")
        #expect(h.store.conversation(for: h.target).items.contains {
            if case .approval(let approval) = $0 { approval.id == "p" && approval.resolution == .pending } else { false }
        })
        await h.stop()
    }

    @Test func streamingAndRacedCatalogRefreshesPreserveFinalStateAndMakeProgress() async throws {
        let h = try await RecoveryHarness.start()
        let socket = try #require(await h.io.sockets.first)
        try await socket.push([recoverySnapshot(100, fresh: false)])
        try await h.wait { h.host?.connection == .connected }
        await h.makeHistoryFresh()
        try await socket.push(recoveryFrames())
        try await h.wait { h.store.conversation(for: h.target).lastSequence == 12 }
        // Catalog change raced the disk reads. The old checkpoint is dropped; the 250 ms follow-up is fresh.
        try await socket.push([recoverySnapshot(100, fresh: false)])
        h.clock.advance(by: .milliseconds(250))
        try await socket.push([recoverySnapshot(105)])
        try await h.wait { h.host?.projects.first?.agents.contains { $0.id.agentID == "q5" } == true }
        for round in 1...3 {
            let event = recoveryEvent("agent_message_chunk", 12 + Int64(round), ["messageId": .string("stream"), "text": .string("x")])
            try await socket.push([.init(type: "chat:event", payload: .object(["agentId": .string("agent"), "event": event]), seq: 105 + Int64(round), epoch: "epoch"),
                recoverySnapshot(105 + Int64(round), name: "Round\(round)")])
        }
        try await h.wait { h.store.conversation(for: h.target).lastSequence == 15 }
        // A REST refresh uses the canonical project name; transcript progress proves every wire refresh was accepted.
        #expect(await h.io.sockets.count == 1)
        #expect(await socket.closed == false)
        try await h.assertFinal()
        let stream = h.store.conversation(for: h.target).items.compactMap { if case .message(let m) = $0, m.id == "stream" { m.text } else { nil } }.first
        #expect(stream == "xxx")
        print("Head2ed9286 refresh: stale100 dropped at cursor105; follow-up105 accepted; three streaming refreshes make progress, no reconnect, final state intact")
        await h.stop()
    }

    /// #1179: `subscribe(to:hostID:)` drops only the leading pre-connect `.disconnected` replay on register and
    /// reconnect, keeps real post-connect disconnects emitting `.offline` + `.resyncRequired`, and preserves `isSuspended`.
    @Test func subscribeDropsLeadingPreConnectDisconnectedButKeepsRealDisconnectAndSuspension() async throws {
        let io = RecoveryIO(), clock = AnnexManualClock()
        await io.setRead("chat", recoveryHistory(final: false))
        await io.setRead("chatHistory", recoveryHistory(final: false))
        let id = try AnnexPairingIdentity.fingerprint(publicKeyBase64: io.identity.publicKeyBase64)
        let trusted = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "127.0.0.1", port: 4321), verifiedHostID: id,
            verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "ab", count: 32)))
        let credentials = MemoryAnnexCredentialStore()
        await credentials.save(try AnnexCredential(bearerToken: "fake-only"), for: id)
        let transport = AnnexTransport(host: trusted, credentials: credentials, io: io, eventCapacity: 2048, telemetry: AnnexTelemetry(), clock: clock.clock)
        let service = CompanionLiveService(), store = CompanionStore(service: service)
        let target = CompanionTarget(hostID: id, projectID: "project", agentID: "agent")
        var observedConnections: [CompanionConnection] = []
        var observedResyncs = 0
        let stream = service.events()
        let observer = Task { @MainActor in
            for await event in stream {
                switch event {
                case .hosts(let hosts):
                    if let connection = hosts.first(where: { $0.id == id })?.connection {
                        observedConnections.append(connection)
                    }
                case .resyncRequired(let hostID) where hostID == id:
                    observedResyncs += 1
                default: break
                }
            }
        }
        defer { observer.cancel() }
        func waitFor(_ predicate: () async -> Bool) async throws {
            for _ in 0..<1000 { if await predicate() { return }; try await Task.sleep(for: .milliseconds(5)) }
            Issue.record("Subscribe lifecycle condition timed out"); throw AnnexTransportError.disconnected
        }

        // 1. Register: no spurious `.offline` or `.resyncRequired` before connect; initial load is never deferred.
        store.start()
        await service.register(.init(host: trusted, alias: "Fixture", transport: transport))
        try await waitFor { await io.sockets.count == 1 }
        await store.load(target)
        #expect(store.conversation(for: target).lastSequence == 7)
        let firstSocket = try #require(await io.sockets.first)
        try await firstSocket.push([recoverySnapshot(100, fresh: false)])
        try await waitFor { store.hosts.first?.connection == .connected && observedConnections.contains(.connected) }
        #expect(!observedConnections.contains(.offline), "register must not emit transient .offline: \(observedConnections)")
        #expect(observedResyncs == 0, "register must not emit spurious .resyncRequired: \(observedResyncs)")

        // 2. Reconnect (disconnect -> subscribe -> connect): no spurious `.offline` or `.resyncRequired`.
        observedConnections.removeAll()
        observedResyncs = 0
        await service.reconnect(hostID: id)
        try await waitFor { await io.sockets.count == 2 && observedConnections.contains(.connecting) }
        let secondSocket = try #require(await io.sockets.last)
        try await secondSocket.push([recoverySnapshot(105)])
        try await waitFor {
            store.hosts.first?.connection == .connected
                && store.hosts.first?.projects.first?.agents.contains { $0.id.agentID == "q5" } == true
                && observedConnections.last == .connected
        }
        #expect(!observedConnections.contains(.offline), "reconnect must not emit transient .offline: \(observedConnections)")
        #expect(observedResyncs == 0, "reconnect must not emit spurious .resyncRequired: \(observedResyncs)")

        // 3. Real disconnect after connecting still transitions to `.offline` and emits `.resyncRequired`.
        observedConnections.removeAll()
        observedResyncs = 0
        await transport.disconnect()
        try await waitFor { store.hosts.first?.connection == .offline && observedConnections.contains(.offline) && observedResyncs > 0 }
        #expect(observedConnections.contains(.offline))
        #expect(observedResyncs >= 1)
        store.stop(); service.remove(hostID: id)

        // 4. `isSuspended` behavior is unchanged: suspended register stays `.offline` and never opens a socket.
        let suspendedIO = RecoveryIO()
        let suspendedID = try AnnexPairingIdentity.fingerprint(publicKeyBase64: suspendedIO.identity.publicKeyBase64)
        let suspendedHost = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "127.0.0.1", port: 4322), verifiedHostID: suspendedID,
            verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "cd", count: 32)))
        let suspendedCreds = MemoryAnnexCredentialStore()
        await suspendedCreds.save(try AnnexCredential(bearerToken: "fake-only"), for: suspendedID)
        let suspendedTransport = AnnexTransport(host: suspendedHost, credentials: suspendedCreds, io: suspendedIO,
                                                eventCapacity: 2048, telemetry: AnnexTelemetry(), clock: AnnexManualClock().clock)
        let suspendedService = CompanionLiveService(), suspendedStore = CompanionStore(service: suspendedService)
        suspendedStore.start()
        await suspendedService.suspend()
        await suspendedService.register(.init(host: suspendedHost, alias: "Suspended", transport: suspendedTransport))
        try await waitFor { suspendedStore.hosts.first?.connection == .offline }
        #expect(await suspendedIO.sockets.isEmpty)
        suspendedStore.stop(); suspendedService.remove(hostID: suspendedID)
    }
}

// Opt-in wall-clock experiment: run uses ContinuousClock to reset attempts, so a
// test clock alone cannot establish its long-period cadence. This scripts the
// audited server's wire promises; it does NOT execute or approve that server.
@Suite @MainActor struct DesktopOversizeCooldownCadenceTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ANNEX_REAL_CADENCE_TESTS"] == "1"), .timeLimit(.minutes(7)))
    func fiveMinuteWindowOn147RecoversThroughResync() async throws {
        let started = ContinuousClock.now
        let h = try await RecoveryHarness.start(liveClock: true, oversizeWindow: 300)
        await h.makeHistoryFresh()
        var attempts: [Int] = [], delays: [Double] = [], elapsed: [Duration] = []
        var failures = 0, reconnectResyncs = 0
        for try await event in h.monitor {
            if case .message(let frame) = event {
                if frame.type == "error", frame.payload?["message"]?.string == "snapshot_failed" { failures += 1 }
                if frame.type == "snapshot" { break }
            }
            if case .resyncRequired(.reconnected) = event { reconnectResyncs += 1 }
            if case .connection(.reconnecting(let attempt, let delay)) = event {
                attempts.append(attempt); delays.append(delay); elapsed.append(ContinuousClock.now - started)
                print("147 cooldown reconnect \(attempts.count): attempt=\(attempt) delay=\(delay) elapsed=\(elapsed.last!)")
            }
            if case .connection(.retrying) = event { Issue.record("Withheld oversize must not be labeled responseTooLarge") }
        }
        #expect(ContinuousClock.now - started >= .seconds(300))
        #expect((9...10).contains(attempts.count))
        #expect(attempts.allSatisfy { $0 == 1 })
        #expect(delays.allSatisfy { (0.25...0.5).contains($0) })
        #expect(failures == attempts.count + 1)
        #expect(reconnectResyncs == attempts.count)
        try await h.wait { h.host?.connection == .connected && h.store.conversation(for: h.target).requiresResync }
        await h.store.load(h.target, force: true)
        try await h.assertFinal()
        print("69c626b7e scripted wire, live 147 clock: failures=\(failures), attempts=\(attempts), delays=\(delays), elapsed=\(elapsed), resyncs=\(reconnectResyncs); first good snapshot restores final state with full history load")
        await h.stop()
    }
}

// Opt-in wall-clock experiment: run uses ContinuousClock to reset attempts, so a
// test clock alone cannot establish its long-period cadence. This scripts the
// audited server's wire promises; it does NOT execute or approve that server.
@Suite @MainActor struct DesktopFailureCooldownCadenceTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ANNEX_REAL_CADENCE_TESTS"] == "1"), .timeLimit(.minutes(7)))
    func failedBuildBackoffOn147RecoversThroughResync() async throws {
        let started = ContinuousClock.now
        let h = try await RecoveryHarness.start(liveClock: true, oversizeWindow: 160)
        await h.makeHistoryFresh()
        var attempts: [Int] = [], delays: [Double] = [], elapsed: [Duration] = []
        var failures = 0, reconnectResyncs = 0
        for try await event in h.monitor {
            if case .message(let frame) = event {
                if frame.type == "error", frame.payload?["message"]?.string == "snapshot_failed" { failures += 1 }
                if frame.type == "snapshot" { break }
            }
            if case .resyncRequired(.reconnected) = event { reconnectResyncs += 1 }
            if case .connection(.reconnecting(let attempt, let delay)) = event {
                attempts.append(attempt); delays.append(delay); elapsed.append(ContinuousClock.now - started)
                print("147 cooldown reconnect \(attempts.count): attempt=\(attempt) delay=\(delay) elapsed=\(elapsed.last!)")
            }
            if case .connection(.retrying) = event { Issue.record("Withheld oversize must not be labeled responseTooLarge") }
        }
        #expect(ContinuousClock.now - started >= .seconds(160))
        #expect((4...5).contains(attempts.count))
        #expect(attempts.allSatisfy { $0 == 1 })
        #expect(delays.allSatisfy { (0.25...0.5).contains($0) })
        #expect((attempts.count...(attempts.count + 1)).contains(failures))
        #expect(reconnectResyncs == attempts.count)
        try await h.wait { h.host?.connection == .connected && h.store.conversation(for: h.target).requiresResync }
        await h.store.load(h.target, force: true)
        try await h.assertFinal()
        print("5cdd0c62 failed-build scripted wire, live 147 clock: failures=\(failures), attempts=\(attempts), delays=\(delays), elapsed=\(elapsed), resyncs=\(reconnectResyncs); first good snapshot restores final state with full history load")
        await h.stop()
    }
}

@Suite @MainActor struct DesktopFanoutRefreshTests {
    @Test(arguments: [104, 105, 106])
    func connectedPhoneAcceptsEqualReplaysAheadAndDropsOlderSnapshot(checkpoint: Int64) async throws {
        let h = try await RecoveryHarness.start()
        let socket = try #require(await h.io.sockets.first)
        try await socket.push([recoverySnapshot(100, fresh: false)])
        try await h.wait { h.host?.connection == .connected }
        await h.makeHistoryFresh()
        try await socket.push(recoveryFrames())
        try await h.wait { h.store.conversation(for: h.target).lastSequence == 12 }
        try await socket.push([recoverySnapshot(105)])
        try await h.wait { h.host?.helperRequests.isEmpty == true && h.host?.projects.first?.agents.contains { $0.id.agentID == "q5" } == true }
        // Connected sockets receive the ordinary refresh checkpoint, not their
        // original connect seq. Only first-snapshot waiters use held.cursor.
        let extra = AnnexEnvelope(type: "chat:event", payload: .object(["agentId": .string("agent"), "event": recoveryFinalEvents.last!]), seq: 106, epoch: "epoch")
        await socket.setReplay(checkpoint > 105 ? [extra] : [])
        try await socket.push([recoverySnapshot(checkpoint, fresh: checkpoint >= 105), .init(type: "fixture:fanout")])
        var gap = false, snapshotSeen = false, replayRecovered = false
        for try await frame in h.monitor {
            if frame == .resyncRequired(.sequenceGap) { gap = true }
            if case .message(let e) = frame, e.type == "snapshot", e.snapshotSequence == checkpoint { snapshotSeen = true }
            if case .message(let e) = frame, e.seq == 106, e.replayed == true { replayRecovered = true }
            if checkpoint > 105 {
                if replayRecovered { break }
            } else if case .message(let e) = frame, e.type == "fixture:fanout" { break }
        }
        #expect(gap == (checkpoint > 105))
        #expect(snapshotSeen == (checkpoint >= 105))
        #expect(replayRecovered == (checkpoint > 105))
        try await h.wait { h.host?.helperRequests.isEmpty == true }
        try await h.assertFinal()
        #expect(await socket.closed == false)
        #expect(await h.io.sockets.count == 1)
        print("5cdd0c62 connected cursor105 vs fanout\(checkpoint): gap=\(gap), deliveredSnapshot=\(snapshotSeen), no close; final chat/tool/queue/approval/catalog/helpers intact")
        await h.stop()
    }
}

@Suite @MainActor struct FirstSnapshotStateRecoveryTests {
    @Test func droppedBusyFramesRecoverOnceThroughReplayAndProduceFinalState() async throws {
        let h = try await RecoveryHarness.start()
        let socket = try #require(await h.io.sockets.first)
        await h.makeHistoryFresh()
        await socket.setReplay(recoveryFrames())
        try await socket.push(recoveryFrames() + [recoverySnapshot(100), recoveryFrames().last!])
        try await h.wait { h.store.conversation(for: h.target).lastSequence == 12 && h.host?.helperRequests.isEmpty == true && h.host?.agent(for: h.target)?.status == .idle && h.host?.connection == .connected }
        try await h.assertFinal()
        try await socket.push([.init(type: "fixture:recovered")])
        var delivered: [Int64] = [], reasons: [AnnexResyncReason] = []
        for try await frame in h.monitor {
            if case .resyncRequired(let reason) = frame { reasons.append(reason) }
            if case .message(let e) = frame {
                if let seq = e.seq { delivered.append(seq) }
                if e.type == "fixture:recovered" { break }
            }
        }
        #expect(delivered == [101, 102, 103, 104, 105])
        #expect(reasons.isEmpty)
        #expect(await h.io.sockets.count == 1)
        await h.stop()
    }
}

@Suite(.serialized) @MainActor struct TerminalBudgetEndToEndTests {
    @Test(.timeLimit(.minutes(2)))
    func startupHistoryWaitsForTheConnectedCatalogAfterSocketCreation() async throws {
        let h = try await RecoveryHarness.start(terminalAckBytes: 1024) { h in
            for await report in h.service.events() {
                guard case .hosts(let hosts) = report,
                      let connected = hosts.first(where: { $0.id == h.target.hostID && $0.connection == .connected }) else { continue }
                var buffered = connected
                buffered.connection = .offline
                // Model a valid startup report still buffered behind socket creation.
                // The next report restores the already-connected catalog on a later turn.
                h.store.apply(.hosts([buffered]))
                Task { @MainActor in
                    await Task.yield()
                    h.store.apply(.hosts([connected]))
                }
                break
            }
        }
        #expect(h.store.conversation(for: h.target).lastSequence == 7)
        #expect(await h.io.sockets.count == 1)
        await h.stop()
    }

    @Test(.timeLimit(.minutes(2)), arguments: [1_247_805, 26 * 1024 * 1024, 66 * 1024 * 1024])
    func attachedTerminalReopensAndRepeatsOversizedAck(bytes: Int) async throws {
        let h = try await RecoveryHarness.start(terminalAckBytes: bytes)
        try await h.wait { h.host?.connection == .connected }
        let channel = CompanionLiveTerminalChannel(transport: h.transport, scope: .agentPTY(h.target))
        let session = CompanionTerminalSession(scope: .agentPTY(h.target), title: "PTY", channel: channel)
        session.start()
        if bytes < 16 * 1024 * 1024 {
            try await h.wait { session.state == .running }
            #expect(!session.screen.plainText().isEmpty)
            #expect(await h.io.sockets.count == 1)
        } else {
            var waits: [Double] = []
            for try await frame in h.monitor {
                if case .connection(.retrying(_, let delay, .responseTooLarge)) = frame {
                    waits.append(delay)
                    #expect((30...45).contains(delay))
                    try await h.wait { session.state == .reconnecting }
                    if waits.count == 2 { break }
                    await h.clock.waitForSleepers(1)
                    h.clock.advance(by: .seconds(delay))
                }
            }
            #expect(await h.io.sockets.count == 2)
            for socket in await h.io.sockets { #expect(await socket.attachRequests == 1) }
            print("Real transport+terminal session buffer\(bytes): auto-reattach twice -> oversized ack twice, waits=\(waits), terminal reconnecting")
        }
        session.close()
        await h.stop()
    }
}
