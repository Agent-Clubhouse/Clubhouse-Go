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

    private func snapshot(sequence: Int64, includeNewProject: Bool) -> AnnexTransportEvent {
        var projects: [AnnexJSON] = [.object(["id": .string("project"), "name": .string("Project")])]
        var agents: [String: AnnexJSON] = ["project": .array([.object(["id": .string("agent"), "name": .string("Agent"), "status": .string("idle")])])]
        if includeNewProject {
            projects.append(.object(["id": .string("new-project"), "name": .string("New project")]))
            agents["new-project"] = .array([])
        }
        return .message(.init(type: "snapshot", payload: .object(["projects": .array(projects), "agents": .object(agents)]), lastSeq: sequence, epoch: "epoch"))
    }
}
