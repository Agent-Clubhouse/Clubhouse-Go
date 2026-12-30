import AnnexTestSupport
import Foundation
import Testing
@testable import ClubhouseTransport

/// `wsResume`, `backgroundLease` and conditional chat reads, against the wire contract's golden frames.
private actor SyncSocket: AnnexWebSocket {
    private var frames: [Data] = []
    private var pending: CheckedContinuation<Data, Error>?
    private(set) var sent: [AnnexJSON] = []
    private(set) var closed = false
    init(_ frames: [String]) { self.frames = frames.map { Data($0.utf8) } }
    func deliver(_ frames: [String]) {
        self.frames += frames.map { Data($0.utf8) }
        if !self.frames.isEmpty, let pending { self.pending = nil; pending.resume(returning: self.frames.removeFirst()) }
    }
    func receive() async throws -> Data {
        if closed { throw AnnexTransportError.disconnected }
        if !frames.isEmpty { return frames.removeFirst() }
        return try await withCheckedThrowingContinuation { pending = $0 }
    }
    func send(_ data: Data) throws { sent.append(try JSONDecoder().decode(AnnexJSON.self, from: data)) }
    func ping() {}
    private var silent = false
    func goSilent() { silent = true }
    func ping(timeout: Duration) throws { if silent { throw URLError(.timedOut) } }
    func close() {
        closed = true
        pending?.resume(throwing: AnnexTransportError.disconnected); pending = nil
    }
    func sent(_ type: String) -> [AnnexJSON] { sent.filter { $0["type"]?.string == type } }
}

private actor SyncIO: AnnexIO {
    let identity = AnnexPairingIdentity()
    var epoch = "ep_1"
    var features: [String: AnnexJSON] = SyncIO.syncFeatures
    var chat: (body: String, etag: String?)?
    private(set) var requests: [URLRequest] = []
    private(set) var upgrades: [URLRequest] = []
    private(set) var sockets: [SyncSocket] = []
    /// Frames each new socket starts with, in order; the last one repeats.
    private var openings: [[String]] = [[snapshot(100)]]

    static let syncFeatures: [String: AnnexJSON] = [
        "wsResume": .object(["version": .integer(1)]),
        "backgroundLease": .object(["version": .integer(1), "defaultLeaseMs": .integer(180_000), "maxLeaseMs": .integer(300_000)]),
        "chatDelta": .object(["version": .integer(1), "supportsNotModified": .bool(true)]),
    ]
    static let progressive: [String: AnnexJSON] = syncFeatures.merging(["progressiveSnapshot": .object(["version": .integer(1)])]) { _, new in new }
    static func tier1(_ sequence: Int, id: String = "snap-1", epoch: String = "ep_1") -> String {
        #"{"type":"snapshot:tier1","payload":{"tier":1,"snapshotId":"\#(id)","epoch":"\#(epoch)","lastSeq":\#(sequence),"protocolVersion":2,"projects":[],"activeAgents":{}}}"#
    }
    static func tier2(_ sequence: Int, id: String = "snap-1") -> String {
        #"{"type":"snapshot:tier2","payload":{"tier":2,"snapshotId":"\#(id)","lastSeq":\#(sequence),"sleepingAgents":{},"plugins":[]}}"#
    }
    static func snapshot(_ sequence: Int, epoch: String = "ep_1") -> String {
        #"{"type":"snapshot","epoch":"\#(epoch)","payload":{"lastSeq":\#(sequence),"projects":[],"agents":{}}}"#
    }
    func set(epoch: String) { self.epoch = epoch }
    func set(features: [String: AnnexJSON]) { self.features = features }
    func set(chat: String, etag: String?) { self.chat = (chat, etag) }
    func set(openings: [[String]]) { self.openings = openings }
    func count(_ suffix: String) -> Int { requests.filter { $0.url!.path.hasSuffix(suffix) }.count }

    func perform(_ request: URLRequest) async throws -> AnnexHTTPResponse {
        requests.append(request)
        let path = request.url!.path
        if path.hasSuffix("/identity") {
            let value = try AnnexJSON.object(["publicKey": .string(identity.publicKeyBase64),
                "fingerprint": .string(AnnexPairingIdentity.fingerprint(publicKeyBase64: identity.publicKeyBase64))])
            return try .init(status: 200, data: JSONEncoder().encode(value))
        }
        if path.hasSuffix("/capabilities") {
            var value: [String: AnnexJSON] = ["version": .integer(1), "epoch": .string(epoch), "controlAuth": .string("mtls-pinned-client"), "client": .object(["version": .string("0.43.0")]),
                "controlAvailable": .bool(true), "commands": .array([]),
                "idempotency": .object(["scope": .string("s"), "maxEntries": .integer(1), "ttlMs": .integer(1)])]
            value.merge(features) { _, new in new }
            return try .init(status: 200, data: JSONEncoder().encode(AnnexJSON.object(value)), etag: #"W/"caps-\#(epoch)""#)
        }
        guard let chat else { return .init(status: 404, data: Data()) }
        if let etag = chat.etag, request.value(forHTTPHeaderField: "If-None-Match") == etag { return .init(status: 304, data: Data(), etag: etag) }
        return .init(status: 200, data: Data(chat.body.utf8), etag: chat.etag)
    }
    func openWebSocket(_ request: URLRequest) throws -> any AnnexWebSocket {
        upgrades.append(request)
        let socket = SyncSocket(openings.count > 1 ? openings.removeFirst() : openings[0])
        sockets.append(socket)
        return socket
    }
    func query(_ index: Int) -> [String: String] {
        guard upgrades.indices.contains(index) else { return [:] }
        let items = URLComponents(url: upgrades[index].url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, last in last })
    }
}

@Suite(.timeLimit(.minutes(1))) struct SocketResumeTests {
    private struct Fixture {
        let io = SyncIO(), clock = AnnexManualClock()
        let transport: AnnexTransport
        var events: AsyncThrowingStream<AnnexTransportEvent, Error>.Iterator
        init(features: [String: AnnexJSON] = SyncIO.syncFeatures) async throws {
            await io.set(features: features)
            let id = try AnnexPairingIdentity.fingerprint(publicKeyBase64: io.identity.publicKeyBase64)
            let host = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "127.0.0.1", port: 4321), verifiedHostID: id,
                                           verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "ab", count: 32)))
            let credentials = MemoryAnnexCredentialStore()
            await credentials.save(try AnnexCredential(bearerToken: "fake-only"), for: id)
            transport = AnnexTransport(host: host, credentials: credentials, io: io, telemetry: AnnexTelemetry(), clock: clock.clock)
            events = await transport.events().makeAsyncIterator()
        }
        /// Everything up to and including the first event that matches.
        mutating func through(_ matches: (AnnexTransportEvent) -> Bool) async throws -> [AnnexTransportEvent] {
            var seen: [AnnexTransportEvent] = []
            while let event = try await events.next() { seen.append(event); if matches(event) { return seen } }
            throw AnnexTransportError.disconnected
        }
        @discardableResult mutating func connected() async throws -> [AnnexTransportEvent] {
            try await through { if case .connection(.connected) = $0 { true } else { false } }
        }
        /// A first connection with its baseline applied, so the next one can continue.
        mutating func connect() async throws {
            try await transport.connect()
            _ = try await through { if case .message(let envelope) = $0 { envelope.isBaseline } else { false } }
        }
        /// The network drops the socket; the transport's own retry opens the next one.
        mutating func drop() async throws {
            await io.sockets.last?.close()
            try await retry()
        }
        mutating func retry() async throws {
            let seen = try await through { if case .connection(.reconnecting) = $0 { true } else { false } }
            guard case .connection(.reconnecting(_, let delay))? = seen.last else { return }
            await clock.waitForSleeper(due: .seconds(delay)); clock.advance(by: .seconds(delay))
        }
        func session() async -> String { await io.query(0)["sessionId"] ?? "" }
    }

    private static func accepted(_ session: String, from: Int = 101, to: Int = 104, epoch: String = "ep_1", capsMatched: Bool = true) -> String {
        #"{"type":"resume:ok","payload":{"version":1,"epoch":"\#(epoch)","sessionId":"\#(session)","reattachedLease":true,"fromSeq":\#(from),"toSeq":\#(to),"count":\#(to >= from && from > 100 ? to - from + 1 : 0),"capsMatched":\#(capsMatched),"capsEtag":"W/\"caps-ep_1\""\#(capsMatched ? "" : #","capabilitiesChanged":true"#)}}"#
    }
    private static func start(from: Int = 101, to: Int = 104, epoch: String = "ep_1") -> String {
        #"{"type":"replay:start","epoch":"\#(epoch)","fromSeq":\#(from),"toSeq":\#(to),"count":\#(to - from + 1)}"#
    }
    private static func end(_ last: Int) -> String { #"{"type":"replay:end","epoch":"ep_1","lastSeq":\#(last)}"# }
    private static func event(_ sequence: Int, type: String = "agent:status", replayed: Bool = true) -> String {
        #"{"type":"\#(type)","payload":{"agentId":"a","n":\#(sequence)},"seq":\#(sequence)\#(replayed ? #","replayed":true"# : "")}"#
    }
    private func resumption(_ events: [AnnexTransportEvent]) -> AnnexResumption? {
        events.compactMap { if case .resumed(let value) = $0 { value } else { nil } }.first
    }
    private func isResync(_ event: AnnexTransportEvent) -> Bool { if case .resyncRequired = event { true } else { false } }
    private func eventually(_ what: String, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting for \(what)", sourceLocation: sourceLocation); throw AnnexTransportError.disconnected
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    // MARK: Older desktops

    /// 0.43.x and 0.44.0-beta.2 advertise none of this: same request, same reads and same resync as ever.
    @Test func aDesktopWithoutTheCapabilityReconnectsExactlyAsBefore() async throws {
        var f = try await Fixture(features: [:]); try await f.connect()
        #expect(await f.io.query(0) == ["client": "mobile", "approvalFeatures": AnnexClientInfo.approvalFeatures])
        #expect(await f.transport.beginBackgroundLease(nil) == false)
        #expect(await f.transport.resumeForeground(), "The socket is still open")
        try await f.drop()
        let seen = try await f.connected()
        #expect(seen.contains(where: isResync))
        #expect(resumption(seen) == nil)
        #expect(await f.io.query(1) == ["client": "mobile", "approvalFeatures": AnnexClientInfo.approvalFeatures])
        #expect(await f.io.count("/capabilities") == 2)
        #expect(await f.io.sockets[0].sent("client:backgrounding").isEmpty)
        #expect(await f.io.sockets[0].sent("client:foreground").isEmpty)
        await f.transport.disconnect()
    }

    @Test func capabilitiesDecodeFromTheContractAndDefaultToOff() throws {
        let base = #""version":1,"epoch":"ep_1","controlAuth":"mtls-pinned-client","client":{"version":"0.43.0"},"controlAvailable":true,"commands":[],"idempotency":{"scope":"s","maxEntries":1,"ttlMs":1}"#
        func decode(_ extra: String) throws -> AnnexCapabilities { try JSONDecoder().decode(AnnexCapabilities.self, from: Data("{\(base)\(extra)}".utf8)) }
        let old = try decode("")
        #expect(!old.supportsChatDelta && !old.supportsSocketResume && !old.supportsBackgroundLease)
        #expect(old.progressiveSnapshot == nil && old.conditionalGet == nil && old.compression == nil)
        // The contract's own example (phase B wire contract v1, section 1).
        let new = try decode(#"""
            ,
              "chatDelta": {"version": 1, "path": "/api/v1/mobile/agents/{agentId}/chat", "afterSeqParam": "afterSeq", "sessionIdParam": "sessionId", "defaultLimit": 100, "maxLimit": 2000, "supportsNotModified": true},
              "wsResume": {"version": 1, "params": ["sinceSeq", "epoch", "sessionId", "capsHash"], "frames": ["resume:ok", "replay:start", "replay:end", "replay:gap"]},
              "backgroundLease": {"version": 1, "clientFrames": ["client:backgrounding", "client:foreground"], "serverFrames": ["lease:ack"], "defaultLeaseMs": 180000, "maxLeaseMs": 300000},
              "progressiveSnapshot": {"version": 1, "connectParam": "progressive=1", "tier1Type": "snapshot:tier1", "tier2Type": "snapshot:tier2", "patches": ["agent:updated", "project:updated", "network:updated"]},
              "conditionalGet": {"version": 1, "routes": ["/api/v1/mobile/capabilities", "/api/v1/mobile/network", "/api/v1/projects", "/api/v1/projects/{projectId}/agents", "/api/v1/mobile/projects/imports", "/api/v1/mobile/dispatcher/settings", "/api/v1/mobile/helper-routing", "/api/v1/mobile/agents/{agentId}/settings", "/api/v1/mobile/agents/{agentId}/chat"]},
              "compression": {"version": 1, "http": ["gzip", "br"], "ws": ["permessage-deflate"]}
            """#)
        #expect(new.supportsChatDelta && new.supportsSocketResume && new.supportsBackgroundLease)
        #expect(new.backgroundLease?.maxLeaseMs == 300_000 && new.compression?.ws == ["permessage-deflate"] && new.compression?.http == ["gzip", "br"])
        #expect(new.progressiveSnapshot?.patches == ["agent:updated", "project:updated", "network:updated"])
        #expect(new.conditionalGet?.routes?.contains("/api/v1/mobile/agents/{agentId}/chat") == true && new.conditionalGet?.routes?.count == 9)
        let off = try decode(#","chatDelta":{"version":0},"wsResume":null"#)
        #expect(!off.supportsChatDelta && !off.supportsSocketResume)
    }

    // MARK: Resume

    @Test func aDroppedSocketContinuesInOneRequestWithEverythingMissed() async throws {
        var f = try await Fixture(); try await f.connect()
        let session = await f.session()
        #expect(session.hasPrefix("go-") && session.count <= 128)
        let reads = await f.io.requests.count
        await f.io.set(openings: [[Self.accepted(session), Self.start(), Self.event(101), Self.event(102, type: "chat:event"),
                                   #"{"type":"seq:skipped","seq":103,"replayed":true}"#, Self.event(104), Self.end(104), Self.event(105, replayed: false)]])
        try await f.drop()
        let seen = try await f.connected()
        let resumed = try #require(resumption(seen))
        #expect(resumed.epoch == "ep_1" && resumed.sinceSequence == 100 && resumed.lastSequence == 104)
        #expect(resumed.events.map(\.seq) == [101, 102, 104] && resumed.skippedEvents, "The filler takes a place, and says something may be missing")
        #expect(resumed.capabilitiesMatched && !resumed.socketSurvived && resumed.deliveredSequence == 100)
        #expect(!seen.contains(where: isResync))
        let query = await f.io.query(1)
        #expect(query == ["client": "mobile", "approvalFeatures": AnnexClientInfo.approvalFeatures, "sinceSeq": "100", "epoch": "ep_1", "sessionId": session, "capsHash": "caps-ep_1"])
        let upgrades = await f.io.upgrades
        #expect(upgrades[0].value(forHTTPHeaderField: "Authorization") != nil)
        #expect(upgrades[1].value(forHTTPHeaderField: "Authorization") == upgrades[0].value(forHTTPHeaderField: "Authorization"))
        #expect(await f.io.requests.count == reads, "No identity, capability or catalog read")
        #expect(await f.io.sockets[1].sent("mobile:replay").isEmpty)
        let live = try await f.through { if case .message = $0 { true } else { false } }
        guard case .message(let next)? = live.last else { return }
        #expect(next.seq == 105)
        #expect(await f.transport.takeConnectCapabilities()?["epoch"]?.string == "ep_1", "The first refresh needs no read either")
        await f.transport.disconnect()
    }

    @Test func nothingMissedIsStillAResume() async throws {
        var f = try await Fixture(); try await f.connect()
        await f.io.set(openings: [[Self.accepted(await f.session(), from: 100, to: 100, capsMatched: false),
                                   #"{"type":"replay:start","epoch":"ep_1","fromSeq":100,"toSeq":100,"count":0}"#, Self.end(100)]])
        try await f.drop()
        let resumed = try #require(resumption(try await f.connected()))
        #expect(resumed.events.isEmpty && resumed.lastSequence == 100 && !resumed.capabilitiesMatched && !resumed.skippedEvents)
        await f.transport.disconnect()
    }

    /// Longer than the event stream's bound, in one event.
    @Test func aLongReplayCannotOverflowTheStream() async throws {
        var f = try await Fixture(); try await f.connect()
        await f.io.set(openings: [[Self.accepted(await f.session(), to: 1100), Self.start(to: 1100)] + (101...1100).map { Self.event($0) } + [Self.end(1100)]])
        try await f.drop()
        #expect(resumption(try await f.connected())?.events.count == 1000)
        await f.transport.disconnect()
    }

    @Test(arguments: ["evicted", "unreplayable"]) func aGapStartsOverOnTheSameSocket(reason: String) async throws {
        var f = try await Fixture(); try await f.connect()
        let gap = #"{"type":"replay:gap","epoch":"ep_1","reason":"\#(reason)","oldestAvailable":500,"lastSeq":620}"#
        await f.io.set(openings: [[gap, SyncIO.snapshot(620)]])
        try await f.drop()
        let seen = try await f.connected()
        #expect(seen.contains(where: isResync))
        #expect(resumption(seen) == nil)
        #expect(await f.io.sockets.count == 2, "No third connection")
        #expect(await f.io.count("/capabilities") == 1, "The same run is still commandable; the refresh reads its features")
        await f.transport.disconnect()
    }

    /// Another run of the desktop: nothing held applies, and its own capabilities come first.
    @Test func anotherEpochFallsBackToASnapshotUnderItsOwnCapabilities() async throws {
        var f = try await Fixture(); try await f.connect()
        await f.io.set(epoch: "ep_2")
        await f.io.set(openings: [[#"{"type":"replay:gap","epoch":"ep_2","reason":"epoch_mismatch","oldestAvailable":1,"lastSeq":7}"#, SyncIO.snapshot(7, epoch: "ep_2")]])
        try await f.drop()
        let seen = try await f.through { if case .message(let envelope) = $0 { envelope.type == "snapshot" } else { false } }
        #expect(resumption(seen) == nil && seen.contains(where: isResync))
        guard case .message(let snapshot)? = seen.last else { return }
        #expect(snapshot.controlEpoch == "ep_2")
        #expect(await f.io.sockets.count == 2)
        #expect(await f.io.count("/capabilities") == 2)
        await f.transport.disconnect()
    }

    /// Anything that isn't exactly what was asked for is refused, and the next attempt asks for a snapshot.
    @Test(arguments: ["epoch", "session", "range", "hole", "snapshot", "short"]) func aWrongAnswerIsNeverApplied(_ fault: String) async throws {
        var f = try await Fixture(); try await f.connect()
        let session = await f.session()
        let frames: [String] = switch fault {
        case "epoch": [Self.accepted(session, epoch: "ep_2")]
        case "session": [Self.accepted("someone-else")]
        case "range": [Self.accepted(session, from: 102)]
        case "hole": [Self.accepted(session), Self.start(), Self.event(101), Self.event(103)]
        case "snapshot": [Self.accepted(session), Self.start(), Self.event(101), SyncIO.snapshot(104)]
        default: [Self.accepted(session), Self.start(), Self.event(101), Self.end(104)]
        }
        await f.io.set(openings: [frames, [SyncIO.snapshot(200)]])
        try await f.drop()
        try await f.retry()
        let seen = try await f.connected()
        #expect(resumption(seen) == nil)
        #expect(await f.io.query(2)["sinceSeq"] == nil)
        #expect(await f.io.count("/capabilities") == 2)
        await f.transport.disconnect()
    }

    /// Even a replay with a matching end can be truncated relative to the offer. A Tier 1 baseline puts its
    /// epoch inside the payload, so an event from a different run must still be caught during this exchange.
    @Test(arguments: ["shorter", "mixedEpoch", "secondStart", "missingSequence"])
    func brokenBurstDiscardsTheWholeExchange(_ fault: String) async throws {
        var f = try await Fixture(features: SyncIO.progressive)
        await f.io.set(openings: [[SyncIO.tier1(100), SyncIO.tier2(100)]])
        try await f.connect()
        _ = try await f.through { if case .message(let e) = $0 { e.type == AnnexEnvelope.tier2Type } else { false } }
        let end = fault == "shorter" ? 102 : 104
        var frames = [Self.accepted(await f.session()), Self.start(to: end), Self.event(101)]
        switch fault {
        case "mixedEpoch": frames.append(#"{"type":"agent:status","epoch":"ep_2","seq":102,"replayed":true}"#)
        case "secondStart": frames += [Self.start(), Self.event(102)]
        case "missingSequence": frames += [#"{"type":"chat:event","replayed":true,"payload":{}}"#, Self.event(102)]
        default: frames.append(Self.event(102))
        }
        if end > 102 { frames += [Self.event(103), Self.event(104)] }
        await f.io.set(openings: [frames + [Self.end(end)], [SyncIO.snapshot(200)]])
        try await f.drop()
        let seen = try await f.through {
            switch $0 { case .connection(.connected), .connection(.reconnecting): true; default: false }
        }
        #expect(!seen.contains { if case .message = $0 { true } else { false } })
        #expect(resumption(seen) == nil && seen.contains(where: isResync))
        if case .connection(.reconnecting(_, let delay))? = seen.last {
            await f.clock.waitForSleeper(due: .seconds(delay))
            f.clock.advance(by: .seconds(delay))
            _ = try await f.connected()
            #expect(await f.io.query(2)["sinceSeq"] == nil)
        } else { Issue.record("A broken replay must reconnect for a snapshot") }
        await f.transport.disconnect()
    }

    @Test func duplicateBurstFramesDoNotRepeatOrAdvancePastTheLastEvent() async throws {
        var f = try await Fixture(); try await f.connect()
        await f.io.set(openings: [[Self.accepted(await f.session()), Self.start(), Self.event(101), Self.event(102),
                                   Self.event(101), Self.event(103), Self.event(104), Self.event(104), Self.end(104)]])
        try await f.drop()
        let resumed = try #require(resumption(try await f.connected()))
        #expect(resumed.events.map(\.seq) == [101, 102, 103, 104])
        #expect(resumed.lastSequence == 104)
        await f.transport.disconnect()
    }

    @Test func tier1PayloadBindsTheCursorBeforeAndAfterAReconnect() throws {
        var cursor = AnnexReplayCursor()
        func tier1(_ epoch: String) throws -> AnnexEnvelope {
            try JSONDecoder().decode(AnnexEnvelope.self, from: Data(SyncIO.tier1(100, epoch: epoch).utf8))
        }
        #expect(try cursor.accept(tier1("first")) == .deliver)
        #expect(cursor.epoch == "first")
        #expect(cursor.accept(.init(type: "agent:status", seq: 101, epoch: "other")) == .resync(.serverRestart))
        #expect(cursor.lastSequence == 100)
        cursor.beginConnection()
        #expect(try cursor.accept(tier1("second")) == .resync(.serverRestart))
        #expect(cursor.epoch == "second")
        #expect(cursor.accept(.init(type: "agent:status", seq: 101, epoch: "second")) == .deliver)
    }

    @Test func aReplayOverBudgetCannotMoveTheLiveCursor() throws {
        var live = AnnexReplayCursor()
        #expect(live.accept(.init(type: "snapshot", lastSeq: 100)) == .deliver)
        var exchange = AnnexResumeExchange(epoch: "ep", sessionID: "session", cursor: live, sinceSequence: 100, socketSurvived: true)
        let start = AnnexEnvelope(type: "replay:start", fromSeq: 101, toSeq: 102, epoch: "ep")
        #expect(try exchange.accept(start, bytes: 1, live: live) == .consumed)
        let first = AnnexEnvelope(type: "agent:status", seq: 101, replayed: true)
        #expect(try exchange.accept(first, bytes: AnnexResumeExchange.maximumReplayBytes, live: live) == .consumed)
        #expect(throws: AnnexResumeExchange.Violation.self) {
            try exchange.accept(.init(type: "agent:status", seq: 102, replayed: true), bytes: 1, live: live)
        }
        #expect(live.lastSequence == 100)
    }

    @Test func aReplayCutShortIsAskedForAgainWhole() async throws {
        var f = try await Fixture(); try await f.connect()
        let session = await f.session()
        await f.io.set(openings: [[Self.accepted(session), Self.start(), Self.event(101), Self.event(102)],
                                  [Self.accepted(session), Self.start()] + (101...104).map { Self.event($0) } + [Self.end(104)]])
        try await f.drop()
        try await eventually("the partial replay") { await f.io.sockets.count == 2 }
        try await f.drop()
        let resumed = try #require(resumption(try await f.connected()))
        #expect(await f.io.query(2)["sinceSeq"] == "100")
        #expect(resumed.events.map(\.seq) == [101, 102, 103, 104])
        await f.transport.disconnect()
    }

    @Test func anUnansweredResumeTimesOutAndStartsOver() async throws {
        var f = try await Fixture(); try await f.connect()
        await f.io.set(openings: [[], [SyncIO.snapshot(200)]])
        try await f.drop()
        try await eventually("the second socket") { await f.io.sockets.count == 2 }
        await f.clock.waitForSleepers(2)
        await f.clock.waitForSleeper(due: .seconds(10)); f.clock.advance(by: .seconds(10))
        try await f.retry()
        _ = try await f.connected()
        #expect(await f.io.query(2)["sinceSeq"] == nil)
        await f.transport.disconnect()
    }

    /// The consumer names what it applied. It may be behind what was sent, never ahead, and never from another run.
    @Test func reopeningContinuesFromWhatWasApplied() async throws {
        var f = try await Fixture(); try await f.connect()
        let session = await f.session()
        await f.io.sockets[0].deliver([Self.event(101, replayed: false), Self.event(102, replayed: false)])
        _ = try await f.through { if case .message(let envelope) = $0 { envelope.seq == 102 } else { false } }
        await f.transport.disconnect()
        await f.io.set(openings: [[Self.accepted(session, to: 102), Self.start(to: 102), Self.event(101), Self.event(102), Self.end(102)], [SyncIO.snapshot(200)]])
        try await f.transport.connect(resumingFrom: .init(epoch: "ep_1", sequence: 100))
        #expect(resumption(try await f.connected())?.events.map(\.seq) == [101, 102])
        for point in [AnnexResumePoint(epoch: "ep_0", sequence: 100), .init(epoch: "ep_1", sequence: 5000), nil] {
            await f.transport.disconnect()
            let opened = await f.io.upgrades.count
            try await f.transport.connect(resumingFrom: point)
            _ = try await f.connected()
            #expect(await f.io.query(opened)["sinceSeq"] == nil)
        }
        await f.transport.disconnect()
    }

    @Test func terminalOutputAlreadyShownIsNotRepeated() async throws {
        var f = try await Fixture(); try await f.connect()
        var terminal = await f.transport.terminalEvents().makeAsyncIterator()
        await f.io.sockets[0].deliver([Self.event(101, replayed: false), Self.event(102, type: "pty:data", replayed: false)])
        func nextFrame() async -> Int64? {
            while let event = await terminal.next() { if case .frame(let envelope) = event { return envelope.seq } }
            return nil
        }
        #expect(await nextFrame() == 102)
        await f.transport.disconnect()
        await f.io.set(openings: [[Self.accepted(await f.session(), to: 103), Self.start(to: 103), Self.event(101), Self.event(102, type: "pty:data"),
                                   Self.event(103, type: "pty:data"), Self.end(103)]])
        try await f.transport.connect(resumingFrom: .init(epoch: "ep_1", sequence: 100))
        #expect(resumption(try await f.connected())?.events.map(\.seq) == [101])
        #expect(await nextFrame() == 103)
        await f.transport.disconnect()
    }

    // MARK: Two-tier snapshot

    private func types(_ events: [AnnexTransportEvent]) -> [String] {
        events.compactMap { if case .message(let envelope) = $0 { envelope.type } else { nil } }
    }
    private func isSequence(_ sequence: Int64) -> (AnnexTransportEvent) -> Bool {
        { if case .message(let envelope) = $0 { envelope.seq == sequence } else { false } }
    }

    @Test func tier1ConnectsAndOnlyTier2MakesItAPlaceToContinueFrom() async throws {
        var f = try await Fixture(features: SyncIO.progressive)
        await f.io.set(openings: [[SyncIO.tier1(100)]])
        try await f.transport.connect()
        _ = try await f.connected()
        let session = await f.session()
        #expect(await f.io.query(0) == ["client": "mobile", "approvalFeatures": AnnexClientInfo.approvalFeatures, "progressive": "1", "sessionId": session])
        await f.io.sockets[0].deliver([Self.event(101, replayed: false), SyncIO.tier2(100), Self.event(102, replayed: false)])
        let seen = try await f.through(isSequence(102))
        #expect(types(seen) == ["snapshot:tier1", "agent:status", "snapshot:tier2", "agent:status"])
        for case .message(let envelope) in seen where envelope.type.hasPrefix("snapshot") { #expect(envelope.controlEpoch == "ep_1") }
        await f.io.set(openings: [[Self.accepted(session, from: 103, to: 103), Self.start(from: 103, to: 103), Self.event(103), Self.end(103)]])
        try await f.drop()
        #expect(resumption(try await f.connected())?.events.map(\.seq) == [103])
        #expect(await f.io.query(1) == ["client": "mobile", "approvalFeatures": AnnexClientInfo.approvalFeatures, "progressive": "1", "sinceSeq": "102", "epoch": "ep_1", "sessionId": session, "capsHash": "caps-ep_1"],
                "Tier 2 is no step back")
        await f.transport.disconnect()
    }

    /// Tier 2 is most of the download, and a pong waits behind it as it does behind a whole snapshot.
    @Test func aSilentProbeBetweenTheTiersLeavesTheSocketAlone() async throws {
        var f = try await Fixture(features: SyncIO.progressive)
        await f.io.set(openings: [[SyncIO.tier1(100)]])
        try await f.transport.connect()
        _ = try await f.connected()
        let socket = await f.io.sockets[0]
        await socket.goSilent()
        #expect(await f.transport.probeLiveness(timeout: .seconds(2)))
        #expect(await socket.closed == false)
        await socket.deliver([SyncIO.tier2(100)])
        _ = try await f.through { if case .message(let envelope) = $0 { envelope.type == "snapshot:tier2" } else { false } }
        // Whole: silence means what it always did.
        #expect(await f.transport.probeLiveness(timeout: .seconds(2)) == false)
        #expect(await socket.closed)
        await f.transport.disconnect()
    }

    /// Nothing says what Tier 2 would have brought, so the next socket asks for everything again.
    @Test func aSocketLostBetweenTheTiersStartsOver() async throws {
        var f = try await Fixture(features: SyncIO.progressive)
        await f.io.set(openings: [[SyncIO.tier1(100), Self.event(101, replayed: false)], [SyncIO.tier1(101, id: "snap-2"), SyncIO.tier2(100), SyncIO.tier2(101, id: "snap-2")]])
        try await f.connect()
        _ = try await f.through(isSequence(101))
        try await f.drop()
        let seen = try await f.through { if case .message(let envelope) = $0 { envelope.type == "snapshot:tier2" } else { false } }
        #expect(await f.io.query(1)["sinceSeq"] == nil)
        #expect(await f.io.query(1)["progressive"] == "1")
        #expect(types(seen) == ["snapshot:tier1", "snapshot:tier2"])
        guard case .message(let tier2)? = seen.last else { return }
        #expect(tier2.payload?["snapshotId"]?.string == "snap-2", "The lost socket's Tier 2 completes nothing")
        await f.transport.disconnect()
    }

    @Test(arguments: [false, true]) func aGapBringsBothTiersOnTheSameSocket(survived: Bool) async throws {
        var f = try await Fixture(features: SyncIO.progressive)
        await f.io.set(openings: [[SyncIO.tier1(100), SyncIO.tier2(100)]])
        try await f.connect()
        _ = try await f.through { if case .message(let envelope) = $0 { envelope.type == "snapshot:tier2" } else { false } }
        let frames = [#"{"type":"replay:gap","epoch":"ep_1","reason":"evicted","oldestAvailable":500,"lastSeq":620}"#, SyncIO.tier1(620, id: "snap-2"), SyncIO.tier2(620, id: "snap-2")]
        if survived {
            #expect(await f.transport.beginBackgroundLease(nil))
            #expect(await f.transport.resumeForeground())
            await f.io.sockets[0].deliver(frames)
        } else {
            await f.io.set(openings: [frames])
            try await f.drop()
        }
        let seen = try await f.through { if case .message(let envelope) = $0 { envelope.type == "snapshot:tier2" } else { false } }
        #expect(types(seen) == ["snapshot:tier1", "snapshot:tier2"] && seen.contains(where: isResync) && resumption(seen) == nil)
        #expect(await f.io.upgrades.count == (survived ? 1 : 2))
        await f.transport.disconnect()
    }

    /// Too large for Tier 1, or a change no patch covers: one whole snapshot, and what was awaited is moot.
    @Test func aWholeSnapshotReplacesTheTiers() async throws {
        var f = try await Fixture(features: SyncIO.progressive)
        await f.io.set(openings: [[SyncIO.tier1(100), SyncIO.snapshot(100), SyncIO.tier2(100), Self.event(101, replayed: false)], []])
        try await f.transport.connect()
        #expect(types(try await f.through(isSequence(101))) == ["snapshot:tier1", "snapshot", "agent:status"])
        try await f.drop()
        try await eventually("the next socket") { await f.io.upgrades.count == 2 }
        #expect(await f.io.query(1)["sinceSeq"] == "101")
        await f.transport.disconnect()
    }

    @Test func aTier1OfAnotherRunIsNeverApplied() async throws {
        var f = try await Fixture(features: SyncIO.progressive)
        await f.io.set(openings: [[SyncIO.tier1(100, epoch: "ep_0")], [SyncIO.tier1(7, id: "snap-2")]])
        try await f.transport.connect()
        try await f.retry()
        let seen = try await f.through { if case .message = $0 { true } else { false } }
        guard case .message(let tier1)? = seen.last else { return }
        #expect(tier1.payload?["snapshotId"]?.string == "snap-2")
        await f.transport.disconnect()
    }

    /// Not asked for, so whatever sends them isn't speaking this protocol.
    @Test func tiersNobodyAskedForAreIgnored() async throws {
        var f = try await Fixture()
        await f.io.set(openings: [[SyncIO.tier1(500), SyncIO.snapshot(100), SyncIO.tier2(500), Self.event(101, replayed: false)]])
        try await f.transport.connect()
        #expect(types(try await f.through(isSequence(101))) == ["snapshot", "agent:status"])
        #expect(await f.io.query(0)["progressive"] == nil)
        await f.transport.disconnect()
    }

    // MARK: Background lease

    @Test func aLeaseParksTheSocketAndForegroundCollectsWhatWasHeld() async throws {
        var f = try await Fixture(); try await f.connect()
        let session = await f.session(), socket = await f.io.sockets[0]
        #expect(await f.transport.beginBackgroundLease(.seconds(900)))
        #expect(await socket.sent("client:backgrounding") == [.object(["type": .string("client:backgrounding"),
            "payload": .object(["sessionId": .string(session), "leaseMs": .integer(300_000)])])], "Held to the desktop's limit")
        await socket.deliver([#"{"type":"lease:ack","payload":{"version":1,"sessionId":"\#(session)","leaseMs":300000,"expiresAt":"2026-12-22T18:25:00.000Z","lastSeq":100}}"#])
        #expect(await f.transport.resumeForeground())
        #expect(await socket.sent("client:foreground") == [.object(["type": .string("client:foreground"),
            "payload": .object(["sessionId": .string(session), "sinceSeq": .integer(100)])])])
        await socket.deliver([Self.start(to: 102), #"{"type":"seq:skipped","seq":101,"replayed":true}"#, Self.event(102), Self.end(102), Self.event(103, replayed: false)])
        let seen = try await f.through { if case .message(let envelope) = $0 { envelope.seq == 103 } else { false } }
        let resumed = try #require(resumption(seen))
        #expect(resumed.socketSurvived && resumed.skippedEvents && resumed.events.map(\.seq) == [102])
        #expect(!seen.contains(where: isResync))
        #expect(await f.io.upgrades.count == 1)
        await f.transport.disconnect()
    }

    @Test func foregroundAfterTooLongTakesASnapshotOnTheSameSocket() async throws {
        var f = try await Fixture(); try await f.connect()
        let socket = await f.io.sockets[0]
        #expect(await f.transport.beginBackgroundLease(nil))
        #expect(await socket.sent("client:backgrounding").first?["payload"]?["leaseMs"] == .integer(180_000))
        #expect(await f.transport.resumeForeground())
        await socket.deliver([#"{"type":"replay:gap","epoch":"ep_1","reason":"evicted","oldestAvailable":500,"lastSeq":620}"#, SyncIO.snapshot(620)])
        let seen = try await f.through { if case .message(let envelope) = $0 { envelope.type == "snapshot" } else { false } }
        #expect(seen.contains(where: isResync))
        #expect(await f.io.upgrades.count == 1)
        await f.transport.disconnect()
    }

    /// iOS killed the socket under the lease: the same session reattaches in the new socket's request.
    @Test func aSocketLostUnderTheLeaseReattachesTheSameSession() async throws {
        var f = try await Fixture(); try await f.connect()
        let session = await f.session()
        #expect(await f.transport.beginBackgroundLease(nil))
        await f.io.set(openings: [[Self.accepted(session, to: 101), Self.start(to: 101), Self.event(101), Self.end(101)]])
        try await f.drop()
        #expect(resumption(try await f.connected())?.lastSequence == 101)
        #expect(await f.io.query(1)["sessionId"] == session)
        await f.transport.disconnect()
        #expect(await f.transport.resumeForeground() == false)
        #expect(await f.transport.beginBackgroundLease(nil) == false)
    }

    /// The grace window ran out, so the app closed the socket itself. It comes back as the same session, and continues
    /// whether or not the lease still stands.
    @Test(arguments: [true, false]) func aReturnAfterSuspendingReattachesTheSameSession(withinLease: Bool) async throws {
        var f = try await Fixture(); try await f.connect()
        let session = await f.session()
        #expect(await f.transport.beginBackgroundLease(nil))
        await f.transport.disconnect()
        let accepted = Self.accepted(session).replacing(#""reattachedLease":true"#, with: #""reattachedLease":\#(withinLease)"#)
        await f.io.set(openings: [[accepted, Self.start()] + (101...104).map { Self.event($0) } + [Self.end(104)]])
        try await f.transport.connect(resumingFrom: .init(epoch: "ep_1", sequence: 100))
        #expect(resumption(try await f.connected())?.events.map(\.seq) == [101, 102, 103, 104])
        let query = await f.io.query(1)
        #expect(query["sessionId"] == session && query["sinceSeq"] == "100" && query["epoch"] == "ep_1")
        #expect(await f.io.sockets[1].sent("client:foreground").isEmpty, "The request itself says the app is back")
        await f.transport.disconnect()
    }

    // MARK: Probes while catching up

    @Test func aSilentProbeMidReplayLeavesANewSocketAlone() async throws {
        var f = try await Fixture(); try await f.connect()
        let session = await f.session()
        await f.io.set(openings: [[Self.accepted(session), Self.start(), Self.event(101)]])
        try await f.drop()
        try await eventually("the partial replay") { await f.io.sockets.count == 2 }
        await f.clock.waitForSleeper(due: .seconds(30))
        let socket = await f.io.sockets[1]
        await socket.goSilent()
        #expect(await f.transport.probeLiveness(timeout: .seconds(2)))
        #expect(await socket.closed == false)
        await socket.deliver([Self.event(102), Self.event(103), Self.event(104), Self.end(104)])
        #expect(resumption(try await f.connected())?.events.map(\.seq) == [101, 102, 103, 104])
        // Connected without a snapshot: the exemption is over.
        #expect(await f.transport.probeLiveness(timeout: .seconds(2)) == false)
        #expect(await socket.closed)
        await f.transport.disconnect()
    }

    @Test func aSilentProbeMidForegroundReplayLeavesTheSocketAlone() async throws {
        var f = try await Fixture(); try await f.connect()
        let socket = await f.io.sockets[0]
        #expect(await f.transport.beginBackgroundLease(nil))
        #expect(await f.transport.resumeForeground())
        await socket.deliver([Self.start(), Self.event(101)])
        await f.clock.waitForSleeper(due: .seconds(30))
        await socket.goSilent()
        #expect(await f.transport.probeLiveness(timeout: .seconds(2)))
        #expect(await socket.closed == false)
        await socket.deliver([Self.event(102), Self.event(103), Self.event(104), Self.end(104)])
        let seen = try await f.through { if case .resumed = $0 { true } else { false } }
        #expect(resumption(seen)?.events.map(\.seq) == [101, 102, 103, 104])
        #expect(await f.io.upgrades.count == 1)
        // Caught up: silence means what it always did.
        #expect(await f.transport.probeLiveness(timeout: .seconds(2)) == false)
        #expect(await socket.closed)
        await f.transport.disconnect()
    }

    @Test func aSilentProbeWhileTheSnapshotReplacesAReplayLeavesTheSocketAlone() async throws {
        var f = try await Fixture(); try await f.connect()
        let socket = await f.io.sockets[0]
        #expect(await f.transport.beginBackgroundLease(nil))
        #expect(await f.transport.resumeForeground())
        await socket.deliver([#"{"type":"replay:gap","epoch":"ep_1","reason":"evicted","oldestAvailable":500,"lastSeq":620}"#])
        _ = try await f.through(isResync)
        await socket.goSilent()
        #expect(await f.transport.probeLiveness(timeout: .seconds(2)))
        #expect(await socket.closed == false)
        await socket.deliver([SyncIO.snapshot(620)])
        _ = try await f.through { if case .message(let envelope) = $0 { envelope.type == "snapshot" } else { false } }
        #expect(await f.io.upgrades.count == 1)
        await f.transport.disconnect()
    }

    /// Nothing answers `client:foreground` or the ping: the socket died while the app was away.
    @Test func aSocketThatAnswersNeitherIsReplacedWithoutLoss() async throws {
        var f = try await Fixture(); try await f.connect()
        let session = await f.session(), socket = await f.io.sockets[0]
        #expect(await f.transport.beginBackgroundLease(nil))
        #expect(await f.transport.resumeForeground())
        await f.io.set(openings: [[Self.accepted(session), Self.start()] + (101...104).map { Self.event($0) } + [Self.end(104)]])
        await socket.goSilent()
        #expect(await f.transport.probeLiveness(timeout: .seconds(2)) == false)
        #expect(await socket.closed)
        try await f.retry()
        #expect(resumption(try await f.connected())?.events.map(\.seq) == [101, 102, 103, 104])
        let query = await f.io.query(1)
        #expect(query["sinceSeq"] == "100" && query["sessionId"] == session)
        await f.transport.disconnect()
    }

    // MARK: Chat reads

    @Test func aChatTailNamesItsPlaceAndMayBeUnchanged() async throws {
        let f = try await Fixture()
        await f.io.set(chat: #"{"delta":true,"events":[]}"#, etag: #"W/"chat-1""#)
        let route = AnnexReadRoute.chatTail(agentID: "agent-1", sessionID: "sess-abc", afterSeq: 42, limit: 500)
        let first = try await f.transport.read(route, ifNoneMatch: nil)
        #expect(first.value?["delta"] == .bool(true) && first.etag == #"W/"chat-1""#)
        let request = try #require(await f.io.requests.last)
        #expect(request.url?.path == "/api/v1/mobile/agents/agent-1/chat")
        #expect(Set(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? [])
            == [.init(name: "sessionId", value: "sess-abc"), .init(name: "afterSeq", value: "42"), .init(name: "limit", value: "500")])
        #expect(request.value(forHTTPHeaderField: "If-None-Match") == nil)
        #expect(try await f.transport.read(route, ifNoneMatch: first.etag).value == nil)
        #expect(await f.io.requests.last?.value(forHTTPHeaderField: "If-None-Match") == #"W/"chat-1""#)
    }
}
