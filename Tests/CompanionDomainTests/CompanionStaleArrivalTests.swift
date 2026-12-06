import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

@Suite @MainActor struct CompanionStaleArrivalTests {
    private typealias Harness = LiveServiceHarness

    @Test(arguments: ["session_ended", "agent_message_chunk", "tool_call", "permission_request"])
    func previousSessionCannotEraseTheCurrentTimeline(_ lateType: String) async throws {
        let h = try await Harness.start()
        defer { h.stop() }
        await h.transport.setRead("chat", Harness.chatSnapshot())
        await h.store.load(h.target)
        try await h.waitUntil { h.store.conversation(for: h.target).sessionID == "s1" }
        func send(_ session: String, _ sequence: Int64, _ type: String, _ data: [String: AnnexJSON], outer: Int64) async {
            await h.transport.emit(.message(.init(type: "chat:event", payload: .object([
                "agentId": .string("agent"), "event": Harness.chatEvent(session, sequence: sequence, type: type, data: data)
            ]), seq: outer, epoch: "epoch")))
        }
        await send("s2", 1, "session_started", [:], outer: 20)
        await send("s2", 2, "agent_message_chunk", ["messageId": .string("current"), "text": .string("First ")], outer: 21)
        try await h.waitUntil {
            h.store.conversation(for: h.target).items.contains { if case .message(let m) = $0 { m.text == "First " } else { false } }
        }
        // Its per-session and host sequences are HIGHER: neither implies that this old
        // session may replace s2. The next s2 chunk is an ordered processing barrier.
        await send("s1", 999, lateType, ["messageId": .string("late"), "text": .string("OLD"),
                   "toolCallId": .string("late-tool"), "requestId": .string("late-permission"), "reason": .string("idle_timeout")], outer: 22)
        await send("s2", 3, "agent_message_chunk", ["messageId": .string("current"), "text": .string("second")], outer: 23)
        try await h.waitUntil {
            h.store.conversation(for: h.target).items.contains { if case .message(let m) = $0 { m.text.hasSuffix("second") } else { false } }
        }
        let conversation = h.store.conversation(for: h.target)
        #expect(conversation.sessionID == "s2")
        #expect(conversation.items.count == 1)
        guard case .message(let message) = conversation.items.first else { Issue.record("Missing current reply"); return }
        #expect(message.id == "current" && message.text == "First second")
    }

    @Test func projectsReadCannotReplaceASnapshotReceivedWhileItWasHeld() async throws {
        let h = try await Harness.start()
        defer { h.stop() }
        let old = AnnexJSON.array([.object(["id": .string("project"), "name": .string("Project")])])
        await h.transport.holdNextRead("projects", returning: old)
        let refresh = Task { try await h.refreshCatalog() }
        try await h.waitUntil { await h.transport.isReadPaused("projects") }
        await h.transport.emit(snapshot(sequence: 50, includeNewProject: true))
        try await h.waitUntil { h.host?.projects.contains { $0.id == "new-project" } == true }
        await h.transport.resumeRead("projects")
        try await refresh.value
        #expect(h.host?.projects.map(\.id).sorted() == ["new-project", "project"])
        #expect(h.host?.connection == .connected)
    }

    @Test func olderSnapshotCannotReplaceANewerCatalog() async throws {
        let h = try await Harness.start(configure: { transport in
            await transport.setFeature("dispatcher", .object([
                "version": .integer(1), "enabled": .bool(true), "flagOn": .bool(true),
                "presence": .object(["version": .integer(1), "snapshotField": .string("dispatcherPresence"), "event": .string("dispatcher:presence")])
            ]))
        })
        defer { h.stop() }
        await h.transport.emit(snapshot(sequence: 50, includeNewProject: true))
        try await h.waitUntil { h.host?.projects.contains { $0.id == "new-project" } == true }
        await h.transport.emit(snapshot(sequence: 40, includeNewProject: false))
        // The presence event is drained AFTER the old snapshot, unlike the fast headers
        // applied during enqueue. Waiting for its unique value proves the old work ended.
        await h.transport.emit(.message(.init(type: "dispatcher:presence", payload: .object(["remotes": .array([
            .object(["machineId": .string("barrier"), "machineName": .string("Barrier"), "label": .string("Barrier"),
                     "state": .string("online"), "link": .object(["state": .string("active")])])
        ])]), seq: 51, epoch: "epoch")))
        try await h.waitUntil { h.host?.dispatcherPresence?.remotes.first?.machineId == "barrier" }
        #expect(h.host?.projects.map(\.id).sorted() == ["new-project", "project"])
    }

    @Test func oldEpochHistoryCannotCommitOrLeaveTheNewSessionBuffered() async throws {
        let h = try await Harness.start()
        defer { h.stop() }
        try await h.loadSession()
        await h.transport.holdNextRead("chat", returning: Harness.chatSnapshot())
        let oldRead = Task { @MainActor in
            do { _ = try await h.service.history(for: h.target); return false }
            catch is CancellationError { return true }
            catch { return false }
        }
        try await h.waitUntil { await h.transport.isReadPaused("chat") }
        await h.transport.setEpoch("control-2")
        await h.transport.setRead("chat", Harness.chatSnapshot(session: "s2"))
        guard case .message(var fresh) = snapshot(sequence: 1, includeNewProject: false, epoch: "stream-2") else { return }
        fresh.controlEpoch = "control-2"
        await h.transport.emit(.message(fresh))
        try await h.waitUntil { h.host?.controlEpoch == "control-2" && h.host?.connection == .connected }
        await h.transport.resumeRead("chat")
        let discarded = await oldRead.value
        #expect(discarded)
        for (sequence, type, data) in [
            (Int64(1), "session_started", [String: AnnexJSON]()),
            (Int64(2), "agent_message_chunk", ["messageId": .string("fresh"), "text": .string("New epoch reply")])
        ] {
            var envelope = AnnexEnvelope(type: "chat:event", payload: .object([
                "agentId": .string("agent"), "event": Harness.chatEvent("s2", sequence: sequence, type: type, data: data)
            ]), seq: sequence + 1, epoch: "stream-2")
            envelope.controlEpoch = "control-2"
            await h.transport.emit(.message(envelope))
        }
        try await h.waitUntil {
            h.store.conversation(for: h.target).items.contains { if case .message(let m) = $0 { m.id == "fresh" } else { false } }
        }
        #expect(h.store.conversation(for: h.target).sessionID == "s2")
    }

    @Test func historyWithoutAHeaderSessionStillKeepsItsSingleSessionTranscript() async throws {
        let h = try await Harness.start()
        defer { h.stop() }
        await h.transport.setRead("chat", .object([
            "readOnly": .bool(true), "state": .string("sleeping"),
            "events": .array([Harness.chatEvent("archived", sequence: 1, type: "agent_message", data: ["messageId": .string("saved"), "text": .string("Saved transcript")])])
        ]))
        let history = try await h.service.history(for: h.target)
        #expect(history.sessionID == "archived")
        #expect(history.items.map(\.id) == ["message:saved"])
    }

    @Test func aRetiredSessionIsIgnoredWhileCurrentHistoryIsHeld() async throws {
        let h = try await Harness.start()
        defer { h.stop() }
        try await h.loadSession()
        let current = Harness.chatSnapshot(session: "s2")
        try await h.loadSession(current)
        await h.transport.holdNextRead("chat", returning: current)
        let loading = Task { try await h.service.history(for: h.target) }
        try await h.waitUntil { await h.transport.isReadPaused("chat") }
        await h.transport.emit(.message(.init(type: "chat:event", payload: .object([
            "agentId": .string("agent"), "event": Harness.chatEvent("s1", sequence: 999,
                type: "session_ended", data: ["reason": .string("idle_timeout")])
        ]), seq: 100, epoch: "epoch")))
        // This connection report drains after the late event, including the history buffer path.
        await h.transport.emit(.connection(.connecting))
        try await h.waitUntil { h.host?.connection == .connecting }
        await h.transport.resumeRead("chat")
        let result = try await loading.value
        #expect(result.sessionID == "s2")
        #expect(result.items.map(\.id) == ["message:hello"])
    }

    private func snapshot(sequence: Int64, includeNewProject: Bool, epoch: String = "epoch") -> AnnexTransportEvent {
        var projects: [AnnexJSON] = [.object(["id": .string("project"), "name": .string("Project")])]
        var agents: [String: AnnexJSON] = ["project": .array([.object(["id": .string("agent"), "name": .string("Agent"), "status": .string("idle")])])]
        if includeNewProject {
            projects.append(.object(["id": .string("new-project"), "name": .string("New project")]))
            agents["new-project"] = .array([])
        }
        return .message(.init(type: "snapshot", payload: .object(["projects": .array(projects), "agents": .object(agents)]), lastSeq: sequence, epoch: epoch))
    }
}
