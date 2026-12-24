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

    @Test func resumingARetiredSessionViaHistoryUnretiresLiveEvents() async throws {
        let h = try await Harness.start(configure: enablePresence)
        defer { h.stop() }
        try await h.loadSession(Harness.chatSnapshot(session: "s1"))
        try await h.loadSession(Harness.chatSnapshot(session: "s2"))
        // Desktop legitimately resumes s1.
        await h.transport.setRead("chat", Harness.chatSnapshot(session: "s1", events: [
            Harness.chatEvent("s1", sequence: 2, type: "agent_message", data: ["messageId": .string("resumed"), "text": .string("Resumed")])
        ]))
        let history = try await h.service.history(for: h.target)
        #expect(history.sessionID == "s1")
        #expect(history.items.map(\.id) == ["message:hello", "message:resumed"])
        await h.transport.emit(.message(.init(type: "chat:event", payload: .object([
            "agentId": .string("agent"),
            "event": Harness.chatEvent("s1", sequence: 3, type: "agent_message_chunk", data: ["messageId": .string("live"), "text": .string("After resume")])
        ]), seq: 30, epoch: "epoch")))
        try await emitBarrier("after-resume", sequence: 31, in: h)
        let messages = h.store.conversation(for: h.target).items.compactMap { if case .message(let m) = $0 { m } else { nil } }
        #expect(messages.contains { $0.id == "live" && $0.text == "After resume" })
    }

    @Test func bufferedResumeOfRetiredSessionKeepsHostSequenceOnReplay() async throws {
        let h = try await Harness.start(configure: enablePresence)
        defer { h.stop() }
        await h.transport.setRead("chat", Harness.chatSnapshot(session: "s1"))
        await h.store.load(h.target)
        try await h.waitUntil { h.store.conversation(for: h.target).sessionID == "s1" }
        await h.transport.emit(.message(.init(type: "chat:event", payload: .object([
            "agentId": .string("agent"),
            "event": Harness.chatEvent("s2", sequence: 1, type: "session_started", data: [:])
        ]), seq: 20, epoch: "epoch")))
        try await h.waitUntil { h.store.conversation(for: h.target).sessionID == "s2" }

        await h.transport.pauseNextRead("chat")
        await h.transport.failRead("chat", .rejected(status: 500, code: "chat_failed"))
        let loading = Task {
            do { _ = try await h.service.history(for: h.target); return false }
            catch { return true }
        }
        try await h.waitUntil { await h.transport.isReadPaused("chat") }
        await h.transport.emit(.message(.init(type: "chat:event", payload: .object([
            "agentId": .string("agent"),
            "event": Harness.chatEvent("s1", sequence: 1, type: "session_started", data: [:])
        ]), seq: 60, epoch: "epoch")))
        await h.transport.emit(.message(.init(type: "chat:event", payload: .object([
            "agentId": .string("agent"),
            "event": Harness.chatEvent("s1", sequence: 2, type: "agent_message_chunk", data: ["messageId": .string("replayed"), "text": .string("Resumed while buffered")])
        ]), seq: 61, epoch: "epoch")))
        try await emitBarrier("after-buffered-resume", sequence: 62, in: h)
        await h.transport.resumeRead("chat")
        #expect(await loading.value)
        try await emitBarrier("after-replay", sequence: 63, in: h)
        let conversation = h.store.conversation(for: h.target)
        #expect(conversation.sessionID == "s1")
        let messages = conversation.items.compactMap { if case .message(let m) = $0 { m } else { nil } }
        #expect(messages.contains { $0.id == "replayed" && $0.text == "Resumed while buffered" })
    }

    @Test func sameEpochServerRestartResetsSequencesAndChats() async throws {
        let h = try await Harness.start(configure: enablePresence)
        defer { h.stop() }
        await h.transport.emit(snapshot(sequence: 50, includeNewProject: false))
        try await emitBarrier("pre-restart", sequence: 51, in: h)
        await h.transport.setRead("chat", Harness.chatSnapshot(session: "s1"))
        await h.store.load(h.target)
        try await h.waitUntil { h.store.conversation(for: h.target).sessionID == "s1" }
        await h.transport.emit(.message(.init(type: "chat:event", payload: .object([
            "agentId": .string("agent"),
            "event": Harness.chatEvent("s2", sequence: 1, type: "session_started", data: [:])
        ]), seq: 55, epoch: "epoch")))
        try await h.waitUntil { h.store.conversation(for: h.target).sessionID == "s2" }

        // The post-restart complete socket snapshot introduces new-project directly without a redundant REST projects read (#1210).
        let projectsBefore = await h.transport.readRoutes.filter { $0.name == "projects" }.count
        await h.transport.emit(.resyncRequired(.serverRestart))
        await h.transport.emit(snapshot(sequence: 1, includeNewProject: true))
        await h.transport.emit(.message(.init(type: "chat:event", payload: .object([
            "agentId": .string("agent"),
            "event": Harness.chatEvent("s1", sequence: 1, type: "session_started", data: [:])
        ]), seq: 2, epoch: "epoch")))
        await h.transport.emit(.message(.init(type: "chat:event", payload: .object([
            "agentId": .string("agent"),
            "event": Harness.chatEvent("s1", sequence: 2, type: "agent_message_chunk", data: ["messageId": .string("post"), "text": .string("After restart")])
        ]), seq: 3, epoch: "epoch")))
        // Verify post-restart snapshot, low-seq presence event, and reused chat session all pass.
        try await emitBarrier("post-restart", sequence: 4, in: h)
        #expect(await h.transport.readRoutes.filter { $0.name == "projects" }.count == projectsBefore)
        #expect(h.host?.projects.map(\.id).sorted() == ["new-project", "project"])
        #expect(h.store.conversation(for: h.target).sessionID == "s1")
        let messages = h.store.conversation(for: h.target).items.compactMap { if case .message(let m) = $0 { m } else { nil } }
        #expect(messages.contains { $0.id == "post" && $0.text == "After restart" })
    }

    @Test func projectsReadAfterEarlierSnapshotStillApplies() async throws {
        let h = try await Harness.start()
        defer { h.stop() }
        // A snapshot applies first; a subsequent structural refresh starts `/projects` after that snapshot
        // and must still apply (its snapshot-revision fence matches the snapshot that preceded it).
        await h.transport.emit(snapshot(sequence: 50, includeNewProject: false))
        try await h.waitUntil { h.host?.projects.map(\.id) == ["project"] }
        await h.transport.pauseNextRead("capabilities")
        await h.transport.emit(.message(.init(type: "agent:deleted", payload: .object(["id": .string("gone")]))))
        try await h.waitUntil { await h.transport.isReadPaused("capabilities") }
        await h.transport.setProjects(.array([
            .object(["id": .string("project"), "name": .string("Project")]),
            .object(["id": .string("after-snapshot"), "name": .string("After snapshot")])
        ]))
        await h.transport.resumeRead("capabilities")
        try await h.waitUntil { h.host?.projects.map(\.id).sorted() == ["after-snapshot", "project"] }
        #expect(h.host?.projects.map(\.id).sorted() == ["after-snapshot", "project"])
    }

    @Test func tokenRotationDuringNetworkReadSkipsStaleDestructiveResets() async throws {
        let grantRequests = try #require(try ContractFixtures.json("snapshot-grant-requests.json")["value"])
        let h = try await Harness.start(configure: { transport in
            await transport.setEpoch("epoch-0")
            await transport.setFeature("network", .object([
                "version": .integer(1),
                "path": .string("/api/v1/mobile/network"),
                "membersPath": .string("/api/v1/mobile/network/members"),
                "event": .string("network:changed"),
                "pairField": .string("network"),
            ]))
            await transport.setFeature("grantRequests", .object(["version": .integer(1), "snapshotField": .string("grantRequests")]))
            await transport.addCommands(["grant.answer"])
            await transport.setRead("network", .object(["version": .integer(1), "network": .null, "members": .array([])]))
        })
        defer { h.stop() }
        #expect(h.host?.controlEpoch == "epoch-0")

        // Next refresh reads epoch-1 capabilities, then pauses on /network.
        await h.transport.setEpoch("epoch-1")
        await h.transport.pauseNextRead("network")
        await h.transport.emit(.resyncRequired(.reconnected))
        try await h.waitUntil { await h.transport.isReadPaused("network") }

        // While /network is paused, a newer epoch-2 snapshot arrives with epoch-2 grant requests.
        await h.transport.setEpoch("epoch-2")
        var fresh = AnnexEnvelope(type: "snapshot", payload: .object([
            "projects": .array([.object(["id": .string("project"), "name": .string("Project")])]),
            "agents": .object(["project": .array([.object(["id": .string("agent"), "name": .string("Agent"), "status": .string("idle")])])]),
            "grantRequests": grantRequests,
        ]), lastSeq: 1, epoch: "stream-2")
        fresh.controlEpoch = "epoch-2"
        await h.transport.emit(.message(fresh))
        try await h.waitUntil { h.host?.grantRequests.count == 2 }

        await h.transport.resumeRead("network")
        try await h.waitUntil { h.host?.controlEpoch == "epoch-2" && h.host?.connection == .connected }
        #expect(h.host?.grantRequests.count == 2, "Stale epoch-1 refresh must not wipe epoch-2 grant requests after /network")
        #expect(h.host?.controlEpoch == "epoch-2")
    }

    @Test func tokenRotationDuringCatchUpDoesNotMarkHostConnected() async throws {
        let h = try await Harness.start(configure: { transport in
            await transport.setFeature("agentState", .object(["version": .integer(1)]))
            await transport.setRead("agentState", .object(["agents": .array([])]))
        })
        defer { h.stop() }
        try await h.loadSession()

        await h.transport.pauseNextRead("agentState")
        await h.transport.emit(.resyncRequired(.reconnected))
        try await h.waitUntil { await h.transport.isReadPaused("agentState") }
        try await h.waitUntil { h.host?.connection == .synchronizing }

        // Hold the follow-up refresh's capabilities read so we can observe connection state right after catchUp returns.
        await h.transport.setEpoch("epoch-2")
        await h.transport.pauseNextRead("capabilities")
        guard case .message(var fresh) = snapshot(sequence: 1, includeNewProject: true, epoch: "stream-2") else { return }
        fresh.controlEpoch = "epoch-2"
        await h.transport.emit(.message(fresh))
        try await h.waitUntil { h.host?.projects.contains { $0.id == "new-project" } == true }

        let stream = h.service.events()
        let sawConnected = Task { @MainActor () -> Bool in
            for await event in stream {
                if case .hosts(let hosts) = event,
                   hosts.first(where: { $0.id == Harness.hostID })?.connection == .connected {
                    return true
                }
            }
            return false
        }
        await h.transport.resumeRead("agentState")
        try await h.waitUntil { await h.transport.isReadPaused("capabilities") }
        sawConnected.cancel()
        let prematurelyConnected = await sawConnected.value
        #expect(!prematurelyConnected, "A refresh whose token rotated during catchUp must not emit .connected")
        #expect(h.host?.connection == .synchronizing)

        await h.transport.resumeRead("capabilities")
        try await h.waitUntil { h.host?.connection == .connected }
    }

    @Test(arguments: [false, true])
    func foreignNeverSeenOldSessionEventWhileBufferedDoesNotFailHistoryLoad(warm: Bool) async throws {
        let h = try await Harness.start(configure: enablePresence)
        defer { h.stop() }
        let current = Harness.chatSnapshot(session: "s2")
        if warm { try await h.loadSession(current) }
        await h.transport.holdNextRead("chat", returning: current)
        let loading = Task { try await h.service.history(for: h.target) }
        try await h.waitUntil { await h.transport.isReadPaused("chat") }
        await h.transport.emit(.message(.init(type: "chat:event", payload: .object([
            "agentId": .string("agent"),
            "event": Harness.chatEvent("foreign-never-seen", sequence: 999, type: "session_ended", data: ["reason": .string("idle_timeout")])
        ]), seq: 100, epoch: "epoch")))
        try await emitBarrier("after-foreign", sequence: 101, in: h)
        await h.transport.resumeRead("chat")
        let result = try await loading.value
        #expect(result.sessionID == "s2")
        #expect(result.items.map(\.id) == ["message:hello"])
    }

    @Test func canInstallHistoryRefusalAllowsStoreRereadRetryWithoutHostResync() async throws {
        let h = try await Harness.start(configure: { transport in
            await enablePresence(transport)
            await transport.setAgents(.array([
                .object(["id": .string("agent"), "name": .string("Agent"), "status": .string("idle")]),
                .object(["id": .string("other"), "name": .string("Other"), "status": .string("idle")]),
            ]))
        })
        defer { h.stop() }
        let other = CompanionTarget(hostID: Harness.hostID, projectID: "project", agentID: "other")
        await h.transport.setRead("chat", Harness.chatSnapshot(session: "s1"))
        await h.store.load(h.target)
        await h.store.load(other)
        try await h.waitUntil {
            h.store.conversation(for: h.target).sessionID == "s1" && h.store.conversation(for: other).sessionID == "s1"
        }

        // Hold first read with stale s1; the store's automatic reread will receive fresh s2.
        await h.transport.holdNextRead("chat", returning: Harness.chatSnapshot(session: "s1"))
        let fresh = Harness.chatSnapshot(session: "s2", events: [
            Harness.chatEvent("s2", sequence: 2, type: "agent_message", data: ["messageId": .string("retried"), "text": .string("Fresh s2")])
        ])
        await h.transport.setRead("chat", fresh)
        // The new session's start also reads its starting model in the background. Unanswered, that read fails and asks
        // for a host resync whenever it finishes before the reread begins.
        await h.transport.setRead("chatHistory", fresh)
        let load = Task { await h.store.load(h.target, force: true) }
        try await h.waitUntil { await h.transport.isReadPaused("chat") }
        await h.transport.emit(.message(.init(type: "chat:event", payload: .object([
            "agentId": .string("agent"),
            "event": Harness.chatEvent("s2", sequence: 1, type: "session_started", data: [:])
        ]), seq: 20, epoch: "epoch")))
        try await emitBarrier("after-switch", sequence: 21, in: h)
        await h.transport.resumeRead("chat")
        await load.value

        let conversation = h.store.conversation(for: h.target)
        #expect(conversation.sessionID == "s2")
        #expect(conversation.error == nil)
        #expect(!conversation.requiresResync)
        #expect(conversation.items.contains { if case .message(let m) = $0 { m.id == "retried" } else { false } })
        #expect(!h.store.conversation(for: other).requiresResync, "Per-chat refusal must not emit a host-wide resyncRequired")
    }

    @Test func readOnlyFallbackKeepsSleepingStatusAndWakeCapability() async throws {
        let h = try await Harness.start()
        defer { h.stop() }
        await h.transport.setRead("chat", Harness.chatSnapshot(session: "s1", events: [
            Harness.chatEvent("s1", sequence: 2, type: "agent_message", data: ["messageId": .string("m2"), "text": .string("Two")]),
            Harness.chatEvent("s1", sequence: 3, type: "agent_message", data: ["messageId": .string("m3"), "text": .string("Three")]),
        ]))
        await h.store.load(h.target)
        try await h.waitUntil { h.store.conversation(for: h.target).lastSequence == 3 }

        // Agent sleeps and returns a readOnly snapshot for the same session with a shorter/older tail sequence.
        await h.transport.setRead("chat", .object([
            "sessionId": .string("s1"),
            "state": .string("sleeping"),
            "readOnly": .bool(true),
            "canStart": .bool(true),
            "events": .array([Harness.chatEvent("s1", sequence: 1, type: "agent_message", data: ["messageId": .string("hello"), "text": .string("Hello")])]),
        ]))
        let history = try await h.service.history(for: h.target)
        #expect(history.capabilities?.contains(.wake) == true)
        try await h.waitUntil { h.store.agent(for: h.target)?.status == .sleeping }
        #expect(h.store.agent(for: h.target)?.capabilities.contains(.wake) == true)
        try await h.service.wake(h.target, resume: true, clientCommandID: "wake-1")
    }

    @Test func olderRealWireSnapshotWithoutEpochCannotReplaceANewerCatalog() async throws {
        let controlEpoch = try #require(try ContractFixtures.body("capabilities.json")["epoch"]?.string)
        let h = try await Harness.start(configure: { transport in
            await transport.setEpoch(controlEpoch)
            await enablePresence(transport)
        })
        defer { h.stop() }
        await h.transport.emit(try realWireSnapshot(lastSeq: 50, controlEpoch: controlEpoch, extraProjectID: "proj_newer"))
        try await h.waitUntil { h.host?.projects.contains { $0.id == "proj_newer" } == true }
        await h.transport.emit(try realWireSnapshot(lastSeq: 40, controlEpoch: controlEpoch, extraProjectID: nil))
        try await emitBarrier("real-wire-snap-barrier", sequence: 51, epoch: nil, in: h)
        #expect(h.host?.projects.contains { $0.id == "proj_newer" } == true,
                "An older snapshot with payload.lastSeq + controlEpoch and epoch == nil must not replace a newer catalog")
    }

    @Test func staleRealWireEventsWithoutEpochAreRejected() async throws {
        let controlEpoch = try #require(try ContractFixtures.body("capabilities.json")["epoch"]?.string)
        let h = try await Harness.start(configure: { transport in
            await transport.setEpoch(controlEpoch)
            await enablePresence(transport)
        })
        defer { h.stop() }
        await h.transport.emit(try realWireSnapshot(lastSeq: 10, controlEpoch: controlEpoch, extraProjectID: nil))
        try await h.waitUntil { h.host?.projects.contains { $0.id == "proj_app" } == true }
        await h.transport.emit(try realWireHelperRoutingChanged(seq: 20, revision: "r2.0"))
        try await h.waitUntil { h.host?.helperRoutingRevision == "r2.0" }
        await h.transport.emit(try realWireHelperRoutingChanged(seq: 19, revision: "r1.3"))
        await h.transport.emit(try realWireHelperRoutingChanged(seq: 20, revision: "r1.9"))
        try await emitBarrier("real-wire-event-barrier", sequence: 21, epoch: nil, in: h)
        #expect(h.host?.helperRoutingRevision == "r2.0",
                "Stale WS events with seq and epoch == nil must not overwrite newer state")
    }

    @Test func historyAfterRealWireEventsSeedsHostSequenceAgainstReplayedSessionStart() async throws {
        let controlEpoch = try #require(try ContractFixtures.body("capabilities.json")["epoch"]?.string)
        let h = try await Harness.start(configure: { transport in
            await transport.setEpoch(controlEpoch)
            await enablePresence(transport)
        })
        defer { h.stop() }
        await h.transport.emit(try realWireSnapshot(lastSeq: 50, controlEpoch: controlEpoch, extraProjectID: nil))
        await h.transport.emit(try realWireHelperRoutingChanged(seq: 100, revision: "r2.0"))
        try await h.waitUntil {
            h.host?.projects.contains { $0.id == "proj_app" } == true && h.host?.helperRoutingRevision == "r2.0"
        }

        let target = CompanionTarget(hostID: Harness.hostID, projectID: "proj_app", agentID: "durable_chat")
        await h.transport.setRead("chat", try ContractFixtures.body("chat-snapshot.json"))
        await h.store.load(target)
        try await h.waitUntil { h.store.conversation(for: target).sessionID == "sess_live" }

        // Deliver an older replayed session_started + chunk (seq 90..91, epoch == nil) from before history was read.
        await h.transport.emit(try realWireChatEvent(agentID: "durable_chat", session: "sess_old", chatSeq: 1, outerSeq: 90, type: "session_started", replayed: true))
        await h.transport.emit(try realWireChatEvent(agentID: "durable_chat", session: "sess_old", chatSeq: 2, outerSeq: 91, type: "agent_message_chunk", data: [
            "messageId": .string("stale-replay"), "text": .string("Stale replay")
        ], replayed: true))
        try await emitBarrier("real-wire-history-barrier", sequence: 101, epoch: nil, in: h)

        let conversation = h.store.conversation(for: target)
        #expect(conversation.sessionID == "sess_live",
                "History installed after real-wire events must seed hostSequence so an older replayed session_started cannot reclaim the timeline")
        let hasStale = conversation.items.contains { if case .message(let m) = $0 { m.id == "stale-replay" || m.text.contains("Stale replay") } else { false } }
        #expect(!hasStale)
    }

    private func realWireSnapshot(lastSeq: Int64, controlEpoch: String, extraProjectID: String?) throws -> AnnexTransportEvent {
        guard case .object(var frame)? = try ContractFixtures.json("snapshot.json")["frame"],
              case .object(var payload)? = frame["payload"] else {
            throw AnnexTransportError.malformedResponse
        }
        payload["lastSeq"] = .integer(lastSeq)
        if let extraProjectID {
            var projects = payload["projects"].arrayValue
            projects.append(.object(["id": .string(extraProjectID), "name": .string("Newer")]))
            payload["projects"] = .array(projects)
            if case .object(var agents)? = payload["agents"] {
                agents[extraProjectID] = .array([])
                payload["agents"] = .object(agents)
            }
        }
        frame["payload"] = .object(payload)
        var envelope = try JSONDecoder().decode(AnnexEnvelope.self, from: JSONEncoder().encode(AnnexJSON.object(frame)))
        #expect(envelope.epoch == nil && envelope.lastSeq == nil && envelope.snapshotSequence == lastSeq)
        envelope.controlEpoch = controlEpoch
        return .message(envelope)
    }

    private func realWireHelperRoutingChanged(seq: Int64, revision: String) throws -> AnnexTransportEvent {
        guard case .object(var frame)? = try ContractFixtures.json("helper-routing-changed.json")["frames"].arrayValue.first,
              case .object(var payload)? = frame["payload"] else {
            throw AnnexTransportError.malformedResponse
        }
        frame["seq"] = .integer(seq)
        payload["revision"] = .string(revision)
        frame["payload"] = .object(payload)
        let envelope = try JSONDecoder().decode(AnnexEnvelope.self, from: JSONEncoder().encode(AnnexJSON.object(frame)))
        #expect(envelope.epoch == nil && envelope.controlEpoch == nil && envelope.seq == seq)
        return .message(envelope)
    }

    private func realWireChatEvent(agentID: String, session: String, chatSeq: Int64, outerSeq: Int64, type: String, data: [String: AnnexJSON]? = nil, replayed: Bool = false) throws -> AnnexTransportEvent {
        guard case .object(var frame)? = try ContractFixtures.json("chat-events.json")["frames"].arrayValue.first,
              case .object(var payload)? = frame["payload"],
              case .object(var chatEvent)? = payload["event"] else {
            throw AnnexTransportError.malformedResponse
        }
        chatEvent["agentId"] = .string(agentID)
        chatEvent["sessionId"] = .string(session)
        chatEvent["seq"] = .integer(chatSeq)
        chatEvent["type"] = .string(type)
        if let data { chatEvent["data"] = .object(data) }
        payload["agentId"] = .string(agentID)
        payload["event"] = .object(chatEvent)
        frame["payload"] = .object(payload)
        frame["seq"] = .integer(outerSeq)
        frame["replayed"] = .bool(replayed)
        let envelope = try JSONDecoder().decode(AnnexEnvelope.self, from: JSONEncoder().encode(AnnexJSON.object(frame)))
        #expect(envelope.epoch == nil && envelope.controlEpoch == nil && envelope.seq == outerSeq)
        return .message(envelope)
    }

    private func enablePresence(_ transport: ScriptedAnnexTransport) async {
        await transport.setFeature("dispatcher", .object([
            "version": .integer(1), "enabled": .bool(true), "flagOn": .bool(true),
            "presence": .object(["version": .integer(1), "snapshotField": .string("dispatcherPresence"), "event": .string("dispatcher:presence")])
        ]))
    }

    private func emitBarrier(_ id: String, sequence: Int64, epoch: String? = "epoch", in h: Harness) async throws {
        await h.transport.emit(.message(.init(type: "dispatcher:presence", payload: .object(["remotes": .array([
            .object(["machineId": .string(id), "machineName": .string(id), "label": .string(id),
                     "state": .string("online"), "link": .object(["state": .string("active")])])
        ])]), seq: sequence, epoch: epoch)))
        try await h.waitUntil { h.host?.dispatcherPresence?.remotes.first?.machineId == id }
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
