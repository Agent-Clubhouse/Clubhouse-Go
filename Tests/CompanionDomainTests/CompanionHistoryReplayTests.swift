import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

/// A chat snapshot is replayed off the main thread (#1255). These hold that replay open and change something meanwhile.
@MainActor struct CompanionHistoryReplayTests {
    private typealias Harness = LiveServiceHarness

    /// Holds a replay until released, and says when it was reached.
    private actor Gate {
        private(set) var isWaiting = false
        private var continuation: CheckedContinuation<Void, Never>?
        func wait() async {
            isWaiting = true
            await withCheckedContinuation { continuation = $0 }
        }
        func open() { continuation?.resume(); continuation = nil }
    }

    /// Starts a load whose replay stops at `gate`.
    private func load(_ h: LiveServiceHarness, holding gate: Gate) -> Task<CompanionHistory, Error> {
        CompanionChatProjector.$replayGate.withValue({ await gate.wait() }) {
            Task { try await h.service.history(for: h.target) }
        }
    }

    private func liveChat(_ sequence: Int64, _ id: String, hostSequence: Int64) -> AnnexTransportEvent {
        .message(.init(type: "chat:event", payload: .object([
            "agentId": .string("agent"),
            "event": Harness.chatEvent("s1", sequence: sequence, type: "agent_message", data: ["messageId": .string(id), "text": .string(id)]),
        ]), seq: hostSequence, epoch: "epoch"))
    }

    private func messageIDs(_ items: [CompanionTimelineItem]) -> [String] { items.map(\.id) }

    /// Drains after everything emitted before it, so the earlier events have reached the service.
    private func drain(_ h: LiveServiceHarness) async throws {
        await h.transport.emit(.connection(.connecting))
        try await h.waitUntil { h.host?.connection == .connecting }
    }

    @Test func liveEventsDuringTheReplayFollowTheSnapshot() async throws {
        let h = try await Harness.start(); defer { h.stop() }
        try await h.loadSession()
        await h.transport.setRead("chat", Harness.chatSnapshot(events: [
            Harness.chatEvent("s1", sequence: 2, type: "agent_message", data: ["messageId": .string("saved"), "text": .string("Saved")])
        ]))
        let gate = Gate()
        let loading = load(h, holding: gate)
        try await h.waitUntil { await gate.isWaiting }
        // The first is already in the snapshot; the second is new.
        await h.transport.emit(liveChat(2, "saved", hostSequence: 100))
        await h.transport.emit(liveChat(3, "live", hostSequence: 101))
        try await drain(h)
        await gate.open()
        let history = try await loading.value
        #expect(messageIDs(history.items) == ["message:hello", "message:saved", "message:live"])
        #expect(history.lastSequence == 3)
        // Later events apply directly rather than staying in the buffer.
        await h.transport.emit(liveChat(4, "after", hostSequence: 102))
        try await h.waitUntil { h.store.conversation(for: h.target).items.contains { $0.id == "message:after" } }
    }

    @Test func aNewerLoadWinsOverAReplayStillRunning() async throws {
        let h = try await Harness.start(); defer { h.stop() }
        try await h.loadSession()
        let gate = Gate()
        let old = load(h, holding: gate)
        try await h.waitUntil { await gate.isWaiting }
        await h.transport.setRead("chat", Harness.chatSnapshot(session: "s2"))
        let current = try await h.service.history(for: h.target)
        #expect(current.sessionID == "s2")
        await gate.open()
        await #expect(throws: CancellationError.self) { try await old.value }
        // The old load must not put its own session back.
        await h.transport.setRead("chat", Harness.chatSnapshot(session: "s2"))
        #expect(try await h.service.history(for: h.target).sessionID == "s2")
    }

    @Test func aCancelledReplayKeepsTheLoadedChatAndItsLiveEvents() async throws {
        let h = try await Harness.start(); defer { h.stop() }
        try await h.loadSession()
        await h.store.load(h.target)
        await h.transport.setRead("chat", Harness.chatSnapshot(events: [
            Harness.chatEvent("s1", sequence: 5, type: "agent_message", data: ["messageId": .string("unread"), "text": .string("Unread")])
        ]))
        let gate = Gate()
        let loading = load(h, holding: gate)
        try await h.waitUntil { await gate.isWaiting }
        await h.transport.emit(liveChat(2, "live", hostSequence: 100))
        try await drain(h)
        loading.cancel()
        await gate.open()
        await #expect(throws: (any Error).self) { try await loading.value }
        try await h.waitUntil { h.store.conversation(for: h.target).items.contains { $0.id == "message:live" } }
        #expect(!h.store.conversation(for: h.target).items.contains { $0.id == "message:unread" })
    }

    @Test func aSendAndAModelChangeDuringTheReplayAreKept() async throws {
        let h = try await Harness.start(configure: {
            await $0.addCommands(["chat.setModel"])
            await $0.setCapability("chatControls", .object(["version": .integer(1)]))
        })
        defer { h.stop() }
        try await h.loadSession()
        await h.transport.setRead("chat", Harness.chatSnapshot(events: [
            Harness.chatEvent("s1", sequence: 2, type: "user_message", data: [
                "messageId": .string("typed"), "content": .array([.object(["type": .string("text"), "text": .string("Hi")])]),
            ])
        ], fields: ["chatControls": .object(["model": .string("current")])]))
        let gate = Gate()
        let loading = load(h, holding: gate)
        try await h.waitUntil { await gate.isWaiting }
        await h.transport.enqueue(.completed(.object(["messageId": .string("typed")])))
        _ = try await h.service.send(.init(target: h.target, text: "Hi", clientCommandID: "from-phone", isSteering: false))
        try await h.service.setModel("another", effort: nil, target: h.target, clientCommandID: "model")
        await gate.open()
        let history = try await loading.value
        let commandIDs = history.items.compactMap { if case .message(let message) = $0 { message.clientCommandID } else { nil } }
        #expect(commandIDs == ["from-phone"])
        // Once a later event shows, the store has everything the load published before it.
        await h.transport.emit(liveChat(3, "after", hostSequence: 100))
        try await h.waitUntil { h.store.conversation(for: h.target).items.contains { $0.id == "message:after" } }
        #expect(h.store.agent(for: h.target)?.chatControls?.awaitingEfforts == true)
    }

    @Test func aReloadKeepsTheCommandIDsThePhoneMatched() async throws {
        func user(_ sequence: Int64, _ id: String, _ extra: [String: AnnexJSON] = [:]) -> AnnexJSON {
            Harness.chatEvent("s1", sequence: sequence, type: "user_message", data: [
                "messageId": .string(id), "content": .array([.object(["type": .string("text"), "text": .string(id)])]),
            ].merging(extra) { _, new in new })
        }
        let snapshot = Harness.chatSnapshot(events: [
            user(2, "matched"), user(3, "echoed", ["clientCommandId": .string("from-desktop")]), user(4, "unknown"),
            user(5, "queued", ["delivery": .string("queued")]),
            user(6, "joined", ["delivery": .string("queued"), "queuedWith": .string("queued")]),
        ])
        let ids = ["matched": "sent-1", "echoed": "sent-2", "queued": "sent-3", "hello": "not-a-user-message", "gone": "sent-4"]
        // The ids used to be known before the replay; adding them after must give the same rows.
        var expected = CompanionChatProjector()
        expected.sessionID = "s1"; expected.commandIDsByMessage = ids
        if let caps = snapshot["capabilities"] { expected.updateCapabilities(caps) }
        for event in snapshot["events"].arrayValue { expected.apply(event) }
        var replayed = await CompanionChatProjector.replaying(snapshot)
        replayed.restoreCommandIDs(ids)
        #expect(replayed.items == expected.items)
        let found = replayed.items.compactMap { item -> String? in
            guard case .message(let message) = item else { return nil }
            return message.clientCommandID
        }
        #expect(found == ["sent-1", "from-desktop", "sent-3"])
    }

    @Test func endingATurnFinishesEveryStreamingRowAndNoLaterOne() {
        var projection = CompanionChatProjector()
        func apply(_ sequence: Int64, _ type: String, _ data: [String: AnnexJSON] = [:]) {
            projection.apply(Harness.chatEvent("s1", sequence: sequence, type: type, data: data))
        }
        func streaming() -> [String] {
            projection.items.compactMap { if case .message(let message) = $0, message.isStreaming { message.id } else { nil } }
        }
        apply(1, "agent_message_chunk", ["messageId": .string("one"), "text": .string("One")])
        apply(2, "agent_message_chunk", ["messageId": .string("two"), "text": .string("Two")])
        apply(3, "plan_document", ["planId": .string("p"), "markdown": .string("Plan"), "status": .string("streaming")])
        #expect(streaming() == ["one", "two", "plan-document-p"])
        apply(4, "turn_ended", ["stopReason": .string("end_turn")])
        #expect(streaming().isEmpty)
        apply(5, "agent_message_chunk", ["messageId": .string("three"), "text": .string("Three")])
        #expect(streaming() == ["three"])
        apply(6, "session_ended")
        #expect(streaming().isEmpty)
    }
}
