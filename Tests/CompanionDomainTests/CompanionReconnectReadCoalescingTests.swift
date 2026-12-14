import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

/// Reconnect and status-refresh read coalescing (#1210):
/// - A complete WebSocket snapshot delivered on connect/reconnect satisfies the catalog without
///   issuing redundant `projects` + per-project `agents` REST reads.
/// - `agentState` reads across `snapshot`, `catchUp`, and `dispatcherHelpers` coalesce to one read.
/// - `takeConnectCapabilities()` is preserved if a snapshot bumps `projectionOrder.token` mid-pass.
/// - Status safety refreshes read only the dirty projects instead of every project on the host.
@MainActor @Suite struct CompanionReconnectReadCoalescingTests {
    private nonisolated static func makeSnapshot(_ payload: AnnexJSON, lastSeq: Int64, epoch: String = "stream-1", controlEpoch: String = "epoch") -> AnnexEnvelope {
        var envelope = AnnexEnvelope(type: "snapshot", payload: payload, lastSeq: lastSeq, epoch: epoch)
        envelope.controlEpoch = controlEpoch
        return envelope
    }

    private static func multiProjectCatalog(projectCount: Int, agentsPerProject: Int = 2,
                                            status: String = "idle", prefix: String = "") -> (projects: AnnexJSON, agents: [String: AnnexJSON], snapshotPayload: AnnexJSON) {
        var projects: [AnnexJSON] = []
        var agentsMap: [String: AnnexJSON] = [:]
        for p in 1...projectCount {
            let pid = "\(prefix)proj-\(p)"
            projects.append(.object(["id": .string(pid), "name": .string("Project \(p)")]))
            var rows: [AnnexJSON] = []
            for a in 1...agentsPerProject {
                let aid = "\(prefix)agent-\(p)-\(a)"
                rows.append(.object([
                    "id": .string(aid),
                    "name": .string("Agent \(p)-\(a)"),
                    "status": .string(status),
                ]))
            }
            agentsMap[pid] = .array(rows)
        }
        let payload: AnnexJSON = .object([
            "projects": .array(projects),
            "agents": .object(agentsMap),
            "quickAgents": .object([:]),
        ])
        return (.array(projects), agentsMap, payload)
    }

    private static func helperState(agentID: String, status: String = "running",
                                    helperRequestID: String? = "req-1") -> AnnexJSON {
        var rows: [AnnexJSON] = [
            .object([
                "agentId": .string(agentID),
                "status": .string(status),
                "sessionState": .string(status == "sleeping" ? "sleeping" : "idle"),
                "pendingPermission": .bool(false),
                "pendingQuestion": .bool(false),
            ]),
        ]
        if let helperRequestID {
            let event: AnnexJSON = .object([
                "type": .string("permission_request"),
                "agentId": .string("helper-1"),
                "sessionId": .null,
                "ts": .integer(1_765_000_000_000),
                "data": .object([
                    "requestId": .string(helperRequestID),
                    "title": .string("Run tests"),
                    "toolName": .string("Bash"),
                    "rawInput": .object(["command": .string("swift test")]),
                    "options": .array([
                        .object(["optionId": .string("allow"), "label": .string("Allow"), "kind": .string("allow_once")]),
                        .object(["optionId": .string("deny"), "label": .string("Deny"), "kind": .string("reject_once")]),
                    ]),
                ]),
            ])
            rows.append(.object([
                "agentId": .string("helper-1"),
                "projectId": .string("__dispatcher__"),
                "kind": .string("durable"),
                "status": .string("running"),
                "controllerHelper": .bool(true),
                "agentLabel": .string("Dispatcher helper"),
                "detailedStatus": .object(["state": .string("needs_permission"), "toolName": .string("Bash")]),
                "pendingPermission": .bool(true),
                "pendingQuestion": .bool(false),
                "lastActivityAt": .integer(1_765_000_000_000),
                "pendingPermissionEvent": event,
            ]))
        }
        return .object(["agents": .array(rows)])
    }

    private static func count(_ routeName: String, in transport: ScriptedAnnexTransport) async -> Int {
        await transport.readRoutes.filter { $0.name == routeName }.count
    }

    private static func waitUntil(_ condition: () async -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<1000 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Timed out waiting for condition", sourceLocation: sourceLocation)
        throw AnnexTransportError.disconnected
    }

    @Test func completeSnapshotOnConnectAndReconnectSkipsRestCatalogAndCoalescesAgentState() async throws {
        let catalog = Self.multiProjectCatalog(projectCount: 16, agentsPerProject: 2)
        let seqCounter = AtomicSeqCounter()
        let h = try await LiveServiceHarness.start(configure: { transport in
            await transport.setProvideConnectCapabilities(true)
            await transport.setProjects(catalog.projects)
            for (pid, rows) in catalog.agents { await transport.setAgents(rows, forProject: pid) }
            await transport.setFeature("agentState", .object([
                "version": .integer(1),
                "dispatcherHelpers": .object(["version": .integer(1)]),
            ]))
            await transport.setRead("agentState", Self.helperState(agentID: "agent-1-1", status: "running", helperRequestID: "req-1"))
            await transport.setSnapshotOnConnect {
                Self.makeSnapshot(catalog.snapshotPayload, lastSeq: seqCounter.next())
            }
        })
        defer { h.stop() }

        try await h.waitUntil {
            h.host?.connection == .connected
                && h.host?.projects.count == 16
                && h.host?.dispatcherHelperPermissions.count == 1
        }
        // Settle any asynchronous follow-up tasks.
        try await Task.sleep(for: .milliseconds(50))

        #expect(await Self.count("projects", in: h.transport) == 0, "Complete snapshot must skip REST projects read")
        #expect(await Self.count("agents", in: h.transport) == 0, "Complete snapshot must skip per-project agents reads")
        #expect(await Self.count("capabilities", in: h.transport) == 0, "Initial pass reuses takeConnectCapabilities()")
        #expect(await Self.count("agentState", in: h.transport) == 1, "Snapshot + refresh coalesce to one agentState read")

        // Open a conversation so a cached chat projection exists and catchUp runs on reconnect.
        let target = CompanionTarget(hostID: LiveServiceHarness.hostID, projectID: "proj-1", agentID: "agent-1-1")
        await h.transport.setRead("chat", LiveServiceHarness.chatSnapshot(events: [
            LiveServiceHarness.chatEvent("s1", sequence: 2, type: "session_started", data: [:]),
            LiveServiceHarness.chatEvent("s1", sequence: 3, type: "user_message", data: ["messageId": .string("u1"), "text": .string("hi")]),
        ], fields: ["state": .string("running")]))
        await h.store.load(target, force: true)
        try await h.waitUntil { h.store.agent(for: target)?.status == .working }

        // Simulate a reconnect with a new agentState (agent slept + new helper request) and a new complete snapshot.
        await h.transport.setRead("agentState", Self.helperState(agentID: "agent-1-1", status: "sleeping", helperRequestID: "req-2"))
        let projectsBefore = await Self.count("projects", in: h.transport)
        let agentsBefore = await Self.count("agents", in: h.transport)
        let agentStateBefore = await Self.count("agentState", in: h.transport)

        await h.transport.emit(AnnexTransportEvent.connection(.reconnecting(attempt: 1, delaySeconds: 0.5)))
        try await h.waitUntil { h.host?.connection == .reconnecting }
        await h.service.reconnect(hostID: LiveServiceHarness.hostID)

        try await h.waitUntil {
            h.host?.connection == .connected
                && h.host?.dispatcherHelperPermissions.first?.requestID == "req-2"
                && h.store.agent(for: target)?.status == .sleeping
        }
        try await Task.sleep(for: .milliseconds(50))

        #expect(await Self.count("projects", in: h.transport) == projectsBefore, "Reconnect complete snapshot skips projects read")
        #expect(await Self.count("agents", in: h.transport) == agentsBefore, "Reconnect complete snapshot skips per-project agents reads")
        #expect(await Self.count("agentState", in: h.transport) - agentStateBefore == 1,
                "catchUp and dispatcherHelpers reuse a single agentState read on reconnect")
    }

    @Test func incompleteSnapshotFallsBackToRestCatalogRead() async throws {
        let catalog = Self.multiProjectCatalog(projectCount: 3, agentsPerProject: 1)
        // Missing agents entry for proj-3 makes the snapshot incomplete.
        let incompletePayload: AnnexJSON = .object([
            "projects": catalog.projects,
            "agents": .object(["proj-1": catalog.agents["proj-1"]!, "proj-2": catalog.agents["proj-2"]!]),
        ])
        let h = try await LiveServiceHarness.start(configure: { transport in
            await transport.setProjects(catalog.projects)
            for (pid, rows) in catalog.agents { await transport.setAgents(rows, forProject: pid) }
            await transport.setSnapshotOnConnect {
                Self.makeSnapshot(incompletePayload, lastSeq: 1)
            }
        })
        defer { h.stop() }

        try await h.waitUntil {
            h.host?.connection == .connected
                && h.host?.projects.flatMap(\.agents).contains(where: { $0.id.agentID == "agent-3-1" }) == true
        }
        #expect(await Self.count("projects", in: h.transport) >= 1)
        #expect(await Self.count("agents", in: h.transport) >= 3)
    }

    @Test func statusSafetyRefreshReadsOnlyDirtyProjectsInsteadOfAllProjects() async throws {
        let catalog = Self.multiProjectCatalog(projectCount: 16, agentsPerProject: 2, status: "running")
        let manual = AnnexManualClock()
        let base = ContinuousClock.now, origin = manual.now
        let h = try await LiveServiceHarness.start(configure: { transport in
            await transport.setProvideConnectCapabilities(true)
            await transport.setProjects(catalog.projects)
            for (pid, rows) in catalog.agents { await transport.setAgents(rows, forProject: pid) }
            await transport.setSnapshotOnConnect {
                Self.makeSnapshot(catalog.snapshotPayload, lastSeq: 1)
            }
        }, prepare: { service in
            service.statusRefreshInterval = .seconds(30)
            service.statusRefreshClock = .init(now: { base + .seconds(manual.now.timeIntervalSince(origin)) }, timer: manual.clock)
        })
        defer { h.stop() }

        try await h.waitUntil { h.host?.connection == .connected && h.host?.projects.count == 16 }
        let capsBefore = await Self.count("capabilities", in: h.transport)
        let projectsBefore = await Self.count("projects", in: h.transport)
        let agentsBefore = await Self.count("agents", in: h.transport)
        let agentStateBefore = await Self.count("agentState", in: h.transport)

        // Update the server's rows for proj-3 and proj-11 so we can verify the targeted read applied them.
        await h.transport.setAgents(.array([
            .object(["id": .string("agent-3-1"), "name": .string("Agent 3-1 Refreshed"), "status": .string("idle")]),
            .object(["id": .string("agent-3-2"), "name": .string("Agent 3-2"), "status": .string("running")]),
        ]), forProject: "proj-3")
        await h.transport.setAgents(.array([
            .object(["id": .string("agent-11-1"), "name": .string("Agent 11-1 Refreshed"), "status": .string("idle")]),
            .object(["id": .string("agent-11-2"), "name": .string("Agent 11-2"), "status": .string("running")]),
        ]), forProject: "proj-11")

        // Emit non-lifecycle running->idle status events in only 2 of the 16 projects.
        await h.transport.emit(.message(.init(type: "agent:status", payload: .object([
            "id": .string("agent-3-1"), "status": .string("idle"),
        ]))))
        await h.transport.emit(.message(.init(type: "agent:status", payload: .object([
            "id": .string("agent-11-1"), "status": .string("idle"),
        ]))))
        try await h.waitUntil {
            h.host?.agent(for: .init(hostID: LiveServiceHarness.hostID, projectID: "proj-3", agentID: "agent-3-1"))?.status == .idle
                && h.host?.agent(for: .init(hostID: LiveServiceHarness.hostID, projectID: "proj-11", agentID: "agent-11-1"))?.status == .idle
        }
        #expect(await Self.count("agents", in: h.transport) == agentsBefore, "No reads before the safety interval elapses")

        // Advance past statusRefreshInterval: only proj-3 and proj-11 should be read.
        try await h.waitUntil { manual.sleeperCount == 1 }
        manual.advance(by: .seconds(31))
        try await h.waitUntil {
            h.host?.agent(for: .init(hostID: LiveServiceHarness.hostID, projectID: "proj-3", agentID: "agent-3-1"))?.name == "Agent 3-1 Refreshed"
                && h.host?.agent(for: .init(hostID: LiveServiceHarness.hostID, projectID: "proj-11", agentID: "agent-11-1"))?.name == "Agent 11-1 Refreshed"
        }
        try await Task.sleep(for: .milliseconds(30))

        let readProjects = await h.transport.agentsReadOrder
        #expect(Set(readProjects) == Set(["proj-3", "proj-11"]), "Only dirty projects should be read")
        #expect(await Self.count("agents", in: h.transport) - agentsBefore == 2)
        #expect(await Self.count("projects", in: h.transport) == projectsBefore)
        #expect(await Self.count("capabilities", in: h.transport) == capsBefore)
        #expect(await Self.count("agentState", in: h.transport) == agentStateBefore)
        #expect(h.host?.projects.count == 16, "All 14 untouched projects remain intact")
    }

    @Test func structuralEventAfterCompleteSnapshotStillRunsRestCatalogRefresh() async throws {
        let catalog = Self.multiProjectCatalog(projectCount: 3, agentsPerProject: 1)
        let h = try await LiveServiceHarness.start(configure: { transport in
            await transport.setProjects(catalog.projects)
            for (pid, rows) in catalog.agents { await transport.setAgents(rows, forProject: pid) }
            await transport.setSnapshotOnConnect {
                Self.makeSnapshot(catalog.snapshotPayload, lastSeq: 1)
            }
        })
        defer { h.stop() }

        try await h.waitUntil { h.host?.connection == .connected && h.host?.projects.count == 3 }
        #expect(await Self.count("projects", in: h.transport) == 0)

        await h.transport.setAgents(.array([]), forProject: "proj-2")
        await h.transport.emit(.message(.init(type: "agent:deleted", payload: .object(["id": .string("agent-2-1")]))))
        try await h.waitUntil {
            h.host?.projects.first(where: { $0.id == "proj-2" })?.agents.isEmpty == true
        }
        #expect(await Self.count("projects", in: h.transport) == 1)
        #expect(await Self.count("agents", in: h.transport) == 3)
    }

    @Test func midSessionSnapshotWithoutActiveRefreshStillReadsHelperPermissions() async throws {
        let catalog = Self.multiProjectCatalog(projectCount: 2, agentsPerProject: 1)
        let h = try await LiveServiceHarness.start(configure: { transport in
            await transport.setProjects(catalog.projects)
            for (pid, rows) in catalog.agents { await transport.setAgents(rows, forProject: pid) }
            await transport.setFeature("agentState", .object([
                "version": .integer(1),
                "dispatcherHelpers": .object(["version": .integer(1)]),
            ]))
            await transport.setRead("agentState", Self.helperState(agentID: "agent-1-1", helperRequestID: nil))
            await transport.setSnapshotOnConnect {
                Self.makeSnapshot(catalog.snapshotPayload, lastSeq: 1)
            }
        })
        defer { h.stop() }

        try await h.waitUntil { h.host?.connection == .connected && h.host?.projects.count == 2 }
        try await Task.sleep(for: .milliseconds(30))
        let stateReadsBefore = await Self.count("agentState", in: h.transport)

        await h.transport.setRead("agentState", Self.helperState(agentID: "agent-1-1", helperRequestID: "req-mid"))
        await h.transport.emit(.message(Self.makeSnapshot(catalog.snapshotPayload, lastSeq: 2)))
        try await h.waitUntil { h.host?.dispatcherHelperPermissions.first?.requestID == "req-mid" }
        #expect(await Self.count("agentState", in: h.transport) - stateReadsBefore == 1)
    }

    /// Replays a realistic two-desktop session (30 + 15 projects, `dispatcherHelpers` v1, cached open chats,
    /// initial connect + 3 foreground suspend/resume reconnect cycles + two 30 s active-status cadence passes).
    @Test func twoDesktopReconnectAndStatusReplayAvoidsAgentReadBursts() async throws {
        let hostA = "aa:bb:cc:dd:ee:ff:00:11:22:33:44:55:66:77:88:99"
        let hostB = "11:22:33:44:55:66:77:88:99:aa:bb:cc:dd:ee:ff:00"
        let catalogA = Self.multiProjectCatalog(projectCount: 30, agentsPerProject: 2, status: "running", prefix: "a-")
        let catalogB = Self.multiProjectCatalog(projectCount: 15, agentsPerProject: 2, status: "running", prefix: "b-")
        let seqA = AtomicSeqCounter()
        let seqB = AtomicSeqCounter()
        let transportA = await ScriptedAnnexTransport()
        let transportB = await ScriptedAnnexTransport()

        for (transport, catalog, seq, prefix) in [
            (transportA, catalogA, seqA, "a-"),
            (transportB, catalogB, seqB, "b-"),
        ] {
            await transport.setProvideConnectCapabilities(true)
            await transport.setProjects(catalog.projects)
            for (pid, rows) in catalog.agents { await transport.setAgents(rows, forProject: pid) }
            await transport.setFeature("agentState", .object([
                "version": .integer(1),
                "dispatcherHelpers": .object(["version": .integer(1)]),
            ]))
            await transport.setRead("agentState", Self.helperState(agentID: "\(prefix)agent-1-1", status: "running", helperRequestID: "req-init"))
            await transport.setRead("chat", LiveServiceHarness.chatSnapshot(events: [
                LiveServiceHarness.chatEvent("s1", sequence: 2, type: "session_started", data: [:]),
                LiveServiceHarness.chatEvent("s1", sequence: 3, type: "user_message", data: ["messageId": .string("u1"), "text": .string("hi")]),
            ], fields: ["state": .string("running")]))
            await transport.setSnapshotOnConnect {
                Self.makeSnapshot(catalog.snapshotPayload, lastSeq: seq.next())
            }
        }

        let manual = AnnexManualClock()
        let base = ContinuousClock.now, origin = manual.now
        let iconRoot = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("replay-icons-\(UUID().uuidString)")
        let service = CompanionLiveService(iconStore: CompanionIconStore(directory: iconRoot))
        service.statusRefreshInterval = .seconds(30)
        service.statusRefreshClock = .init(now: { base + .seconds(manual.now.timeIntervalSince(origin)) }, timer: manual.clock)
        let store = CompanionStore(service: service)
        store.start()
        defer {
            store.stop()
            service.remove(hostID: hostA)
            service.remove(hostID: hostB)
            try? FileManager.default.removeItem(at: iconRoot)
        }

        let trustedA = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "127.0.0.1", port: 8443), verifiedHostID: hostA,
                                            verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "01", count: 32)))
        let trustedB = try TrustedAnnexHost(endpoint: AnnexEndpoint(host: "127.0.0.1", port: 8444), verifiedHostID: hostB,
                                            verifiedCertificatePin: AnnexCertificatePin(sha256: String(repeating: "02", count: 32)))
        await service.register(.init(host: trustedA, alias: "Desktop A", transport: transportA))
        await service.register(.init(host: trustedB, alias: "Desktop B", transport: transportB))

        try await Self.waitUntil {
            store.hosts.count == 2
                && store.hosts.allSatisfy { $0.connection == .connected && $0.dispatcherHelperPermissions.count == 1 }
        }
        // Populate cached chat projections on both desktops so catchUp runs on every reconnect.
        await store.load(.init(hostID: hostA, projectID: "a-proj-1", agentID: "a-agent-1-1"), force: true)
        await store.load(.init(hostID: hostB, projectID: "b-proj-1", agentID: "b-agent-1-1"), force: true)

        // 3 foreground suspend/resume reconnect cycles (4 total connects per desktop).
        for cycle in 1...3 {
            let reqID = "req-cycle-\(cycle)"
            await transportA.setRead("agentState", Self.helperState(agentID: "a-agent-1-1", status: "running", helperRequestID: reqID))
            await transportB.setRead("agentState", Self.helperState(agentID: "b-agent-1-1", status: "running", helperRequestID: reqID))
            await service.suspend()
            try await Self.waitUntil { store.hosts.allSatisfy { $0.connection == .offline } }
            await service.resume()
            try await Self.waitUntil {
                store.hosts.allSatisfy { $0.connection == .connected && $0.dispatcherHelperPermissions.first?.requestID == reqID }
            }
        }

        // Two 30 s active-status cadence passes with status events on 1 project on Desktop A.
        for pass in 1...2 {
            let nextStatus = pass % 2 == 1 ? "idle" : "running"
            await transportA.emit(.message(.init(type: "agent:status", payload: .object([
                "id": .string("a-agent-4-1"), "status": .string(nextStatus),
            ]))))
            try await Self.waitUntil { manual.sleeperCount >= 1 }
            let before = await Self.count("agents", in: transportA)
            manual.advance(by: .seconds(31))
            try await Self.waitUntil { await Self.count("agents", in: transportA) > before }
        }
        try await Task.sleep(for: .milliseconds(50))

        let projA = await Self.count("projects", in: transportA), projB = await Self.count("projects", in: transportB)
        let agentsA = await Self.count("agents", in: transportA), agentsB = await Self.count("agents", in: transportB)
        let stateA = await Self.count("agentState", in: transportA), stateB = await Self.count("agentState", in: transportB)
        let capsA = await Self.count("capabilities", in: transportA), capsB = await Self.count("capabilities", in: transportB)
        print("RECONNECT_REPLAY_COUNTS projects=\(projA + projB) agents=\(agentsA + agentsB) agentState=\(stateA + stateB) capabilities=\(capsA + capsB)")

        #expect(projA + projB == 0, "Complete snapshots + dirty-project status passes need 0 REST projects reads")
        #expect(agentsA == 2 && agentsB == 0, "Only the 2 dirty-project status passes read agents (1 project each)")
        #expect(stateA == 4 && stateB == 4, "Exactly 1 agentState read per desktop per connect/reconnect")
        #expect(capsA + capsB == 0, "Connect capabilities reused across all 4 connects per desktop")
    }

    @Test func dirtyProject404FallsBackToFullCatalogRefresh() async throws {
        let catalog = Self.multiProjectCatalog(projectCount: 3, agentsPerProject: 1, status: "running")
        let manual = AnnexManualClock()
        let base = ContinuousClock.now, origin = manual.now
        let h = try await LiveServiceHarness.start(configure: { transport in
            await transport.setProjects(catalog.projects)
            for (pid, rows) in catalog.agents { await transport.setAgents(rows, forProject: pid) }
            await transport.setSnapshotOnConnect {
                Self.makeSnapshot(catalog.snapshotPayload, lastSeq: 1)
            }
        }, prepare: { service in
            service.statusRefreshInterval = .seconds(30)
            service.statusRefreshClock = .init(now: { base + .seconds(manual.now.timeIntervalSince(origin)) }, timer: manual.clock)
        })
        defer { h.stop() }

        try await h.waitUntil { h.host?.connection == .connected && h.host?.projects.count == 3 }
        // Remove proj-2 on the server so its targeted agents read returns 404.
        await h.transport.setProjects(.array([
            .object(["id": .string("proj-1"), "name": .string("Project 1")]),
            .object(["id": .string("proj-3"), "name": .string("Project 3")]),
        ]))
        await h.transport.failAgents(.rejected(status: 404, code: "not_found"), forProject: "proj-2")

        await h.transport.emit(.message(.init(type: "agent:status", payload: .object([
            "id": .string("agent-2-1"), "status": .string("idle"),
        ]))))
        try await h.waitUntil { manual.sleeperCount == 1 }
        manual.advance(by: .seconds(31))

        try await h.waitUntil { h.host?.projects.map(\.id) == ["proj-1", "proj-3"] }
        #expect(h.host?.connection == .connected)
        #expect(await Self.count("projects", in: h.transport) == 1)
    }
}

private final class AtomicSeqCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int64 = 0
    func next() -> Int64 {
        lock.withLock {
            value += 1
            return value
        }
    }
}
