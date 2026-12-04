import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

/// A production-shaped bounded stream: overflowing it ends the subscription rather than silently losing events.
private actor BurstDesktop {
    let reads: ScriptedAnnexTransport
    let capacity: Int
    let networkGate: NetworkGate
    private(set) var reconnectedBeforeNetworkFinished = false
    private var continuation: AsyncThrowingStream<AnnexTransportEvent, Error>.Continuation?
    private(set) var subscriptions = 0
    private(set) var connects = 0
    private(set) var disconnects = 0
    init(reads: ScriptedAnnexTransport, capacity: Int, networkGate: NetworkGate) {
        self.reads = reads; self.capacity = capacity; self.networkGate = networkGate
    }
    func events() -> AsyncThrowingStream<AnnexTransportEvent, Error> {
        subscriptions += 1
        let pair = AsyncThrowingStream<AnnexTransportEvent, Error>.makeStream(bufferingPolicy: .bufferingOldest(capacity))
        continuation = pair.continuation
        return pair.stream
    }
    func emit(_ event: AnnexTransportEvent) {
        if case .dropped? = continuation?.yield(event) { continuation?.finish(throwing: AnnexTransportError.queueOverflow) }
    }
    func burst(_ events: [AnnexTransportEvent]) { for event in events { emit(event) } }
    func connect() async {
        connects += 1
        if connects > 1 {
            let finished = await networkGate.finished
            if !finished { reconnectedBeforeNetworkFinished = true }
        }
        emit(.connection(.connected))
        emit(.message(.init(type: "snapshot", payload: .object([
            "projects": .array([.object(["id": .string("project"), "name": .string("Project")])]),
            "agents": .object(["project": .array([.object(["id": .string("agent"), "name": .string("Agent"), "status": .string("idle")])])])
        ]), epoch: "epoch")))
    }
    func disconnect() { disconnects += 1; continuation?.finish(); continuation = nil }
}

private struct BurstTransport: AnnexTransporting {
    let desktop: BurstDesktop
    func events() async -> AsyncThrowingStream<AnnexTransportEvent, Error> { await desktop.events() }
    func connect() async throws { await desktop.connect() }
    func disconnect() async { await desktop.disconnect() }
    func read(_ route: AnnexReadRoute) async throws -> AnnexJSON { try await desktop.reads.read(route) }
    func execute(_ command: AnnexCommand) async throws -> AnnexCommandReceipt { try await desktop.reads.execute(command) }
}

@MainActor private final class NetworkGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var entered = false
    private(set) var finished = false
    func hold() async {
        entered = true
        await withCheckedContinuation { continuation = $0 }
        finished = true
    }
    func release() { continuation?.resume(); continuation = nil }
}

@Suite @MainActor struct CompanionEventOverflowTests {
    @Test(arguments: [16, 1024])
    func aBurstWhileNetworkReconciliationIsBlockedResubscribesAndRestoresTheWholeTranscript(streamCapacity: Int) async throws {
        // 16 exercises the transport buffer; 1024 reaches the service's own 256-event drain queue.
        let reads = await ScriptedAnnexTransport()
        await reads.setRead("chat", LiveServiceHarness.chatSnapshot())
        let gate = NetworkGate()
        let desktop = BurstDesktop(reads: reads, capacity: streamCapacity, networkGate: gate)
        let service = CompanionLiveService()
        let store = CompanionStore(service: service)
        let h = LiveServiceHarness(transport: reads, service: service, store: store)
        service.onNetwork = { _, _ in await gate.hold() }
        store.start()
        defer { gate.release(); h.stop() }
        await service.register(.init(host: try LiveServiceHarness.trustedHost(), alias: "Burst fixture", transport: BurstTransport(desktop: desktop)))
        try await h.waitUntil { h.host?.connection == .connected }
        store.selection = h.target
        await store.load(h.target)
        try await h.waitUntil { store.conversation(for: h.target).isLoaded }
        let network = try #require(try ContractFixtures.json("network-changed.json")["frame"]?["payload"])
        await desktop.emit(.message(.init(type: "network:changed", payload: network)))
        try await h.waitUntil { gate.entered }
        let events = (0..<300).map { index in
            LiveServiceHarness.chatEvent("s1", sequence: Int64(index + 2), type: "agent_message",
                data: ["messageId": .string("burst-\(index)"), "text": .string("Burst \(index)")])
        }
        await reads.setRead("chat", LiveServiceHarness.chatSnapshot(events: events))
        await desktop.burst(events.map { .message(.init(type: "chat:event", payload: .object([
            "agentId": .string("agent"), "event": $0
        ]))) })
        try await h.waitUntil { h.host?.connection != .connected }
        #expect(!store.canOperate(h.target), "Incomplete history cannot authorize a command during recovery")
        gate.release()
        try await h.waitUntil {
            await desktop.subscriptions >= 2 && h.host?.connection == .connected &&
                !store.conversation(for: h.target).requiresResync && store.conversation(for: h.target).items.count == 301
        }
        let text = store.conversation(for: h.target).items.compactMap { item -> String? in
            if case .message(let message) = item { return message.text }; return nil
        }
        #expect(text == ["Hello"] + (0..<300).map { "Burst \($0)" })
        let connects = await desktop.connects, disconnects = await desktop.disconnects
        #expect(connects == 2 && disconnects == 1, "One automatic recovery; no human Retry")
        #expect(gate.finished)
        #expect(await !desktop.reconnectedBeforeNetworkFinished, "Membership reconciliation keeps its ordering before fresh connection reads")
        #expect(await reads.executed.isEmpty, "Resync is read-only")
    }
}
