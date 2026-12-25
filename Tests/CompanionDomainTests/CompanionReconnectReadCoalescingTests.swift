import Foundation
import AnnexTestSupport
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

    /// An incomplete snapshot whose one project has a name the reads don't return.
    private nonisolated static let renamed: AnnexJSON = .object([
        "projects": .array([.object(["id": .string("proj-1"), "name": .string("Renamed")])]), "agents": .object([:]),
    ])

    @Test func incompleteSnapshotFallsBackToRestCatalogRead() async throws {
        let catalog = Self.multiProjectCatalog(projectCount: 3, agentsPerProject: 1)
        // Missing agents entry for proj-3 makes the snapshot incomplete.
        let incompletePayload: AnnexJSON = .object([
            "projects": catalog.projects,
            "agents": .object(["proj-1": catalog.agents["proj-1"]!, "proj-2": catalog.agents["proj-2"]!]),
        ])
        let h = try await LiveServiceHarness.start(configure: { transport in
            await transport.setProvideConnectCapabilities(true)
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
        try await Task.sleep(for: .milliseconds(50))
        // One pass, on the document the connect read (#1253).
        #expect(await Self.count("capabilities", in: h.transport) == 0)
        #expect(await Self.count("projects", in: h.transport) == 1)
        #expect(await Self.count("agents", in: h.transport) == 3)

        // This snapshot comes while a pass is already reading the catalog, so it needs a pass of its own.
        await h.transport.pauseNextRead("projects")
        await h.transport.emit(.message(.init(type: "agent:deleted", payload: .object(["id": .string("gone")]))))
        try await waitUntil { await h.transport.isReadPaused("projects") }
        await h.transport.emit(.message(Self.makeSnapshot(Self.renamed, lastSeq: 2)))
        try await h.waitUntil { h.host?.projects.first?.name == "Renamed" }
        await h.transport.resumeRead("projects")
        try await h.waitUntil { h.host?.projects.first?.name == "Project 1" }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await Self.count("projects", in: h.transport) == 3)
        #expect(await Self.count("agents", in: h.transport) == 9)
    }

    @Test func incompleteSnapshotIsReadAfterAPassThatEndsEarly() async throws {
        let catalog = Self.multiProjectCatalog(projectCount: 2, agentsPerProject: 1)
        let retries = AnnexManualClock()
        let h = try await LiveServiceHarness.start(configure: { transport in
            await transport.setProjects(catalog.projects)
            for (pid, rows) in catalog.agents { await transport.setAgents(rows, forProject: pid) }
        }, prepare: { $0.catalogRetryClock = retries.clock }) // A retry would read it too, a second later.
        defer { h.stop() }
        try await h.waitUntil { h.host?.connection == .connected && h.host?.projects.count == 2 }
        await h.transport.setEpoch("epoch-2")
        await h.transport.emit(.message(.init(type: "agent:deleted", payload: .object(["id": .string("gone")]))))
        try await h.waitUntil { h.host?.controlEpoch == "epoch-2" && h.host?.connection == .connected }
        let before = await Self.count("projects", in: h.transport)

        // A pass that gets a capabilities document from before the restart stops there.
        await h.transport.holdNextRead("capabilities", returning: .object(["controlAvailable": .bool(true), "epoch": .string("epoch")]))
        await h.transport.emit(.message(.init(type: "agent:deleted", payload: .object(["id": .string("gone")]))))
        try await waitUntil { await h.transport.isReadPaused("capabilities") }
        await h.transport.emit(.message(Self.makeSnapshot(Self.renamed, lastSeq: 1, epoch: "stream-2", controlEpoch: "epoch-2")))
        try await h.waitUntil { h.host?.projects.first?.name == "Renamed" }
        await h.transport.resumeRead("capabilities")
        try await h.waitUntil { h.host?.projects.first?.name == "Project 1" }
        #expect(await Self.count("projects", in: h.transport) == before + 1)
    }

    /// A forced refresh ends with its caller, so it doesn't take on the read.
    @Test func incompleteSnapshotDuringAForcedRefreshGetsItsOwnPass() async throws {
        let catalog = Self.multiProjectCatalog(projectCount: 2, agentsPerProject: 1)
        let h = try await LiveServiceHarness.start(configure: { transport in
            await transport.setProjects(catalog.projects)
            for (pid, rows) in catalog.agents { await transport.setAgents(rows, forProject: pid) }
        })
        defer { h.stop() }
        try await h.waitUntil { h.host?.connection == .connected && h.host?.projects.count == 2 }
        await h.transport.pauseNextRead("capabilities")
        let forced = Task { try? await h.service.refreshSleepState(.init(hostID: LiveServiceHarness.hostID, projectID: "proj-1", agentID: "agent-1-1")) }
        try await waitUntil { await h.transport.isReadPaused("capabilities") }
        let before = await Self.count("projects", in: h.transport)
        await h.transport.emit(.message(Self.makeSnapshot(Self.renamed, lastSeq: 1)))
        try await waitUntil { await Self.count("projects", in: h.transport) > before }
        #expect(await h.transport.isReadPaused("capabilities"), "The forced refresh is still waiting")
        try await h.waitUntil { h.host?.projects.first?.name == "Project 1" }
        forced.cancel()
        await h.transport.resumeRead("capabilities")
        await forced.value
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

    @Test func safetyRefreshWaitsOutTheBackgroundGraceWindow() async throws {
        let catalog = Self.multiProjectCatalog(projectCount: 2, agentsPerProject: 1, status: "running")
        let manual = AnnexManualClock()
        let base = ContinuousClock.now, origin = manual.now
        let h = try await LiveServiceHarness.start(configure: { transport in
            await transport.setProjects(catalog.projects)
            for (pid, rows) in catalog.agents { await transport.setAgents(rows, forProject: pid) }
            await transport.setSnapshotOnConnect { Self.makeSnapshot(catalog.snapshotPayload, lastSeq: 1) }
        }, prepare: { service in
            service.statusRefreshInterval = .seconds(30)
            service.statusRefreshClock = .init(now: { base + .seconds(manual.now.timeIntervalSince(origin)) }, timer: manual.clock)
        })
        defer { h.stop() }
        try await h.waitUntil { h.host?.connection == .connected && h.host?.projects.count == 2 }
        func finish(_ index: Int) async throws {
            await h.transport.emit(.message(.init(type: "agent:status", payload: .object([
                "id": .string("agent-\(index)-1"), "status": .string("idle"),
            ]))))
            try await h.waitUntil {
                h.host?.agent(for: .init(hostID: LiveServiceHarness.hostID, projectID: "proj-\(index)", agentID: "agent-\(index)-1"))?.status == .idle
            }
        }
        let before = await Self.count("agents", in: h.transport)
        try await finish(1)
        try await h.waitUntil { manual.sleeperCount == 1 }

        h.service.beginGrace()
        try await h.waitUntil { manual.sleeperCount == 0 }
        manual.advance(by: .seconds(31))
        try await finish(2) // Overdue by now, so in the foreground this would read at once.
        try await Task.sleep(for: .milliseconds(50))
        #expect(await Self.count("agents", in: h.transport) == before, "Status patches still apply; nothing is polled")

        await h.service.returnFromGrace()
        try await h.waitUntil { await Self.count("agents", in: h.transport) == before + 2 }
        #expect(Set(await h.transport.agentsReadOrder.suffix(2)) == ["proj-1", "proj-2"], "Both waiting projects, once each")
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

        try await waitUntil {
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
            try await waitUntil { store.hosts.allSatisfy { $0.connection == .offline } }
            await service.resume()
            try await waitUntil {
                store.hosts.allSatisfy { $0.connection == .connected && $0.dispatcherHelperPermissions.first?.requestID == reqID }
            }
        }

        // Two 30 s active-status cadence passes with status events on 1 project on Desktop A.
        for pass in 1...2 {
            let nextStatus = pass % 2 == 1 ? "idle" : "running"
            await transportA.emit(.message(.init(type: "agent:status", payload: .object([
                "id": .string("a-agent-4-1"), "status": .string(nextStatus),
            ]))))
            try await waitUntil { manual.sleeperCount >= 1 }
            let before = await Self.count("agents", in: transportA)
            manual.advance(by: .seconds(31))
            try await waitUntil { await Self.count("agents", in: transportA) > before }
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

    @Test func slowPendingSnapshotHoldsConnectedAndPreservesRecentsAndCollapsePrefs() async throws {
        let suite = "companion.test.slow-snapshot.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let hostID = LiveServiceHarness.hostID
        let recentTarget = CompanionTarget(hostID: hostID, projectID: "proj-1", agentID: "agent-1-1")
        let collapsedTarget = CompanionTarget(hostID: hostID, projectID: "proj-2", agentID: "agent-2-1")
        let seedPrefs = CompanionPreferences(defaults: defaults, systemDeviceName: "Test Phone")
        seedPrefs.recordOpenedAgent(recentTarget)
        seedPrefs.toggleAgentCollapsed(collapsedTarget)

        // Simulate a cold launch loading previously persisted recents and collapse prefs.
        let prefs = CompanionPreferences(defaults: defaults, systemDeviceName: "Test Phone")
        #expect(prefs.recentAgents == [recentTarget])
        #expect(prefs.isAgentCollapsed(collapsedTarget))

        let catalog = Self.multiProjectCatalog(projectCount: 6, agentsPerProject: 2)
        let transport = await ScriptedAnnexTransport()
        await transport.setProvideConnectCapabilities(true)
        await transport.setProjects(catalog.projects)
        for (pid, rows) in catalog.agents { await transport.setAgents(rows, forProject: pid) }

        let iconRoot = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("slow-snap-icons-\(UUID().uuidString)")
        let service = CompanionLiveService(iconStore: CompanionIconStore(directory: iconRoot))
        defer {
            service.remove(hostID: hostID)
            try? FileManager.default.removeItem(at: iconRoot)
        }

        // Hold the serial event drain queue ahead of the complete snapshot using `network:changed` -> `onNetwork`.
        var networkGate: CheckedContinuation<Void, Never>?
        var networkPaused = false
        service.onNetwork = { _, _ in
            networkPaused = true
            await withCheckedContinuation { networkGate = $0 }
        }

        var sawPrematureConnected = false
        var sawConnectedWithCatalog = false
        var latestHost: CompanionHost?
        let stream = service.events()
        let observer = Task { @MainActor in
            for await event in stream {
                guard case .hosts(let hosts) = event else { continue }
                // Mirror CompanionRootView's cold-launch preference pruning on every hosts emission.
                prefs.pruneAgentCollapse(hosts: hosts)
                prefs.pruneRecentAgents(hosts: hosts)
                if let host = hosts.first(where: { $0.id == hostID }) {
                    latestHost = host
                    if host.connection == .connected {
                        if !host.hasLoadedCatalog || host.projects.count != 6 {
                            sawPrematureConnected = true
                        } else {
                            sawConnectedWithCatalog = true
                        }
                    }
                }
            }
        }
        defer { observer.cancel() }

        let networkPayload: AnnexJSON = .object([
            "version": .integer(1),
            "joined": .bool(false),
            "members": .array([]),
            "removals": .array([]),
        ])
        await transport.setSnapshotOnConnect {
            Self.makeSnapshot(catalog.snapshotPayload, lastSeq: 1)
        }
        let trusted = try LiveServiceHarness.trustedHost()
        await service.register(.init(host: trusted, alias: "Desktop", transport: transport))
        // Immediately queue a blocking `network:changed` ahead of a second snapshot on a fresh connect cycle
        // AND verify the initial connect also never emitted `.connected` before `hasLoadedCatalog`.
        try await waitUntil { sawConnectedWithCatalog }
        #expect(!sawPrematureConnected, "Initial connect must never emit .connected before catalog loads")

        // Force a fresh cold-launch service where `capabilities` is held while `network:changed` + `snapshot` arrive
        // and `onNetwork` deterministically blocks the drain queue ahead of the snapshot. Once `capabilities` resumes,
        // `refresh(hostID:)` runs straight into the pending-snapshot wait before `applyCatalog` can run.
        let coldTransport = await ScriptedAnnexTransport()
        await coldTransport.setProvideConnectCapabilities(false)
        await coldTransport.pauseNextRead("capabilities")
        await coldTransport.setProjects(catalog.projects)
        for (pid, rows) in catalog.agents { await coldTransport.setAgents(rows, forProject: pid) }
        let coldService = CompanionLiveService(iconStore: CompanionIconStore(directory: iconRoot))
        defer { coldService.remove(hostID: hostID) }
        // The bound never passes here, however slow the machine: this is the snapshot that arrives in time.
        let coldClock = AnnexManualClock(), coldOrigin = coldClock.now, coldBase = ContinuousClock.now
        coldService.statusRefreshClock = .init(now: { coldBase + .seconds(coldClock.now.timeIntervalSince(coldOrigin)) }, timer: coldClock.clock)

        var coldGate: CheckedContinuation<Void, Never>?
        var coldPaused = false
        coldService.onNetwork = { _, _ in
            coldPaused = true
            await withCheckedContinuation { coldGate = $0 }
        }
        var coldPrematureConnected = false
        var coldConnectedWithCatalog = false
        var coldHost: CompanionHost?
        let coldStream = coldService.events()
        let coldObserver = Task { @MainActor in
            for await event in coldStream {
                guard case .hosts(let hosts) = event else { continue }
                prefs.pruneAgentCollapse(hosts: hosts)
                prefs.pruneRecentAgents(hosts: hosts)
                if let host = hosts.first(where: { $0.id == hostID }) {
                    coldHost = host
                    if host.connection == .connected {
                        if !host.hasLoadedCatalog || host.projects.count != 6 {
                            coldPrematureConnected = true
                        } else {
                            coldConnectedWithCatalog = true
                        }
                    }
                }
            }
        }
        defer { coldObserver.cancel() }

        await coldService.register(.init(host: trusted, alias: "Cold Desktop", transport: coldTransport))
        try await waitUntil { await coldTransport.isReadPaused("capabilities") }
        await coldTransport.emit(.message(.init(type: "network:changed", payload: networkPayload)))
        await coldTransport.emit(.message(Self.makeSnapshot(catalog.snapshotPayload, lastSeq: 1)))

        try await waitUntil { coldPaused }
        await coldTransport.resumeRead("capabilities")
        // refresh(hostID:) reached the pending-snapshot wait while the snapshot is still blocked.
        await coldClock.waitForSleeper(due: CompanionLiveService.pendingSnapshotWaitBound)
        #expect(coldHost?.connection != .connected, "Must not emit .connected while connect snapshot is still pending")
        #expect(!coldPrematureConnected)
        #expect(prefs.recentAgents == [recentTarget])
        #expect(prefs.isAgentCollapsed(collapsedTarget))

        // Release the blocked drain queue so the pending snapshot applies its catalog.
        coldGate?.resume()
        coldGate = nil
        try await waitUntil { coldConnectedWithCatalog }
        try await Task.sleep(for: .milliseconds(30))

        #expect(!coldPrematureConnected, "Cold launch must never emit .connected before applyCatalog finishes")
        #expect(coldHost?.hasLoadedCatalog == true)
        #expect(coldHost?.projects.count == 6)
        #expect(await Self.count("projects", in: coldTransport) == 0, "Still skips REST projects once pending snapshot applies")
        #expect(await Self.count("agents", in: coldTransport) == 0, "Still skips REST agents once pending snapshot applies")
        _ = (latestHost, networkPaused, networkGate)

        // Verify persisted preferences in UserDefaults survived intact across cold launch.
        let reloaded = CompanionPreferences(defaults: defaults, systemDeviceName: "Test Phone")
        #expect(reloaded.recentAgents == [recentTarget], "Saved recent agents must survive cold launch")
        #expect(reloaded.isAgentCollapsed(collapsedTarget), "Saved collapsed agents must survive cold launch")
    }

    @Test func stalledSnapshotPastBoundFallsBackToRestPreservesPrefsAndLateSnapshotDoesNotRegress() async throws {
        let suite = "companion.test.stalled-snapshot.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let hostID = LiveServiceHarness.hostID
        let recentTarget = CompanionTarget(hostID: hostID, projectID: "proj-1", agentID: "agent-1-1")
        let collapsedTarget = CompanionTarget(hostID: hostID, projectID: "proj-2", agentID: "agent-2-1")
        let seedPrefs = CompanionPreferences(defaults: defaults, systemDeviceName: "Test Phone")
        seedPrefs.recordOpenedAgent(recentTarget)
        seedPrefs.toggleAgentCollapsed(collapsedTarget)

        let prefs = CompanionPreferences(defaults: defaults, systemDeviceName: "Test Phone")
        #expect(prefs.recentAgents == [recentTarget])
        #expect(prefs.isAgentCollapsed(collapsedTarget))

        // Build a stalled snapshot with older proj-1 data + snapshot-only `idleDays: 14`, while REST serves fresher rows.
        let catalog = Self.multiProjectCatalog(projectCount: 6, agentsPerProject: 2)
        var staleAgentsMap = catalog.agents
        staleAgentsMap["proj-1"] = .array([
            .object(["id": .string("agent-1-1"), "name": .string("Agent 1-1 Stale"), "status": .string("running")]),
            .object(["id": .string("agent-1-2"), "name": .string("Agent 1-2"), "status": .string("idle")]),
        ])
        let staleSnapshotPayload: AnnexJSON = .object([
            "projects": catalog.projects,
            "agents": .object(staleAgentsMap),
            "quickAgents": .object([:]),
            "idleDays": .integer(14),
        ])

        let transport = await ScriptedAnnexTransport()
        await transport.setProvideConnectCapabilities(false)
        await transport.pauseNextRead("capabilities")
        await transport.setProjects(catalog.projects)
        for (pid, rows) in catalog.agents { await transport.setAgents(rows, forProject: pid) }
        // Fresher REST catalog for proj-1: updated name + an extra agent not in the stalled snapshot.
        await transport.setAgents(.array([
            .object(["id": .string("agent-1-1"), "name": .string("Agent 1-1 Fresh"), "status": .string("idle")]),
            .object(["id": .string("agent-1-2"), "name": .string("Agent 1-2"), "status": .string("idle")]),
            .object(["id": .string("agent-1-3"), "name": .string("Agent 1-3 Fresh"), "status": .string("running")]),
        ]), forProject: "proj-1")

        let iconRoot = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("stalled-snap-icons-\(UUID().uuidString)")
        let service = CompanionLiveService(iconStore: CompanionIconStore(directory: iconRoot))
        defer {
            service.remove(hostID: hostID)
            try? FileManager.default.removeItem(at: iconRoot)
        }

        var networkGate: CheckedContinuation<Void, Never>?
        var networkPaused = false
        service.onNetwork = { _, _ in
            networkPaused = true
            await withCheckedContinuation { networkGate = $0 }
        }

        var sawPrematureConnected = false
        var latestHost: CompanionHost?
        let stream = service.events()
        let observer = Task { @MainActor in
            for await event in stream {
                guard case .hosts(let hosts) = event else { continue }
                prefs.pruneAgentCollapse(hosts: hosts)
                prefs.pruneRecentAgents(hosts: hosts)
                if let host = hosts.first(where: { $0.id == hostID }) {
                    latestHost = host
                    if host.connection == .connected, (!host.hasLoadedCatalog || host.projects.count != 6) {
                        sawPrematureConnected = true
                    }
                }
            }
        }
        defer { observer.cancel() }

        let networkPayload: AnnexJSON = .object([
            "version": .integer(1),
            "joined": .bool(false),
            "members": .array([]),
            "removals": .array([]),
        ])
        let trusted = try LiveServiceHarness.trustedHost()
        await service.register(.init(host: trusted, alias: "Stalled Desktop", transport: transport))
        try await waitUntil { await transport.isReadPaused("capabilities") }
        await transport.emit(.message(.init(type: "network:changed", payload: networkPayload)))
        await transport.emit(.message(Self.makeSnapshot(staleSnapshotPayload, lastSeq: 1)))

        try await waitUntil { networkPaused }
        await transport.resumeRead("capabilities")

        // Keep `onNetwork` blocked past `pendingSnapshotWaitBound` (500 ms) so `refresh(hostID:)` falls back
        // to REST, applies the REST catalog before `.connected`, and preserves pre-seeded preferences.
        try await waitUntil { latestHost?.connection == .connected }
        #expect(!sawPrematureConnected, "REST fallback after bound must never emit .connected with an empty catalog")
        #expect(latestHost?.hasLoadedCatalog == true)
        #expect(latestHost?.projects.count == 6)
        #expect(latestHost?.agent(for: recentTarget)?.name == "Agent 1-1 Fresh")
        #expect(latestHost?.agent(for: .init(hostID: hostID, projectID: "proj-1", agentID: "agent-1-3"))?.name == "Agent 1-3 Fresh")
        let projectsAfterFallback = await Self.count("projects", in: transport)
        let agentsAfterFallback = await Self.count("agents", in: transport)
        #expect(projectsAfterFallback == 1)
        #expect(agentsAfterFallback == 6)
        #expect(prefs.recentAgents == [recentTarget])
        #expect(prefs.isAgentCollapsed(collapsedTarget))

        // Now release the stalled snapshot late: it must apply snapshot-only metadata (`idleDays`) without
        // regressing fresher REST rows or triggering a duplicate REST refresh.
        networkGate?.resume()
        networkGate = nil
        try await waitUntil { latestHost?.idleDays == 14 }
        try await Task.sleep(for: .milliseconds(40))

        #expect(latestHost?.agent(for: recentTarget)?.name == "Agent 1-1 Fresh",
                "Late snapshot must not regress fresher REST agent rows")
        #expect(latestHost?.agent(for: .init(hostID: hostID, projectID: "proj-1", agentID: "agent-1-3"))?.name == "Agent 1-3 Fresh",
                "Late snapshot must not drop agents returned by the fresher REST fallback")
        #expect(await Self.count("projects", in: transport) == projectsAfterFallback,
                "Late snapshot must not trigger a duplicate REST projects read")
        #expect(await Self.count("agents", in: transport) == agentsAfterFallback,
                "Late snapshot must not trigger duplicate REST agents reads")

        // A stale snapshot below revision R (`lastSeq: 0` < `1`) must be rejected and never overwrite the REST catalog.
        var olderAgentsMap = catalog.agents
        olderAgentsMap["proj-1"] = .array([
            .object(["id": .string("agent-1-1"), "name": .string("Agent 1-1 Older"), "status": .string("running")]),
        ])
        let olderSnapshotPayload: AnnexJSON = .object([
            "projects": catalog.projects,
            "agents": .object(olderAgentsMap),
            "quickAgents": .object([:]),
        ])
        await transport.emit(.message(Self.makeSnapshot(olderSnapshotPayload, lastSeq: 0)))
        try await Task.sleep(for: .milliseconds(40))
        #expect(latestHost?.agent(for: recentTarget)?.name == "Agent 1-1 Fresh",
                "A stale snapshot below revision R must not overwrite the REST catalog")

        // A newer WS snapshot at revision > R (`lastSeq: 2`) must still apply cleanly over the REST catalog.
        var newerAgentsMap = catalog.agents
        newerAgentsMap["proj-1"] = .array([
            .object(["id": .string("agent-1-1"), "name": .string("Agent 1-1 Newer WS"), "status": .string("running")]),
            .object(["id": .string("agent-1-2"), "name": .string("Agent 1-2"), "status": .string("idle")]),
        ])
        let newerSnapshotPayload: AnnexJSON = .object([
            "projects": catalog.projects,
            "agents": .object(newerAgentsMap),
            "quickAgents": .object([:]),
        ])
        await transport.emit(.message(Self.makeSnapshot(newerSnapshotPayload, lastSeq: 2)))
        try await waitUntil { latestHost?.agent(for: recentTarget)?.name == "Agent 1-1 Newer WS" }
        #expect(await Self.count("projects", in: transport) == projectsAfterFallback,
                "Newer complete WS snapshot > R applies without issuing a REST projects read")

        let reloaded = CompanionPreferences(defaults: defaults, systemDeviceName: "Test Phone")
        #expect(reloaded.recentAgents == [recentTarget], "Saved recent agents must survive REST fallback + late/newer snapshots")
        #expect(reloaded.isAgentCollapsed(collapsedTarget), "Saved collapsed agents must survive REST fallback + late/newer snapshots")
    }

    @Test func nilPayloadSnapshotFallsBackToRestCatalogRead() async throws {
        let catalog = Self.multiProjectCatalog(projectCount: 3, agentsPerProject: 1)
        let h = try await LiveServiceHarness.start(configure: { transport in
            await transport.setProvideConnectCapabilities(true)
            await transport.setProjects(catalog.projects)
            for (pid, rows) in catalog.agents { await transport.setAgents(rows, forProject: pid) }
            await transport.setSnapshotOnConnect {
                var envelope = AnnexEnvelope(type: "snapshot", payload: nil, lastSeq: 1, epoch: "stream-1")
                envelope.controlEpoch = "epoch"
                return envelope
            }
        })
        defer { h.stop() }

        try await h.waitUntil {
            h.host?.connection == .connected
                && h.host?.hasLoadedCatalog == true
                && h.host?.projects.count == 3
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await Self.count("projects", in: h.transport) == 1, "Nil-payload snapshot must fall back to REST projects, once")
        #expect(await Self.count("agents", in: h.transport) == 3, "Nil-payload snapshot must fall back to REST agents, once")
    }

    @Test func directRefreshCallersForceRestCatalogReadAfterCompleteSnapshot() async throws {
        let catalog = Self.multiProjectCatalog(projectCount: 2, agentsPerProject: 1, status: "running")
        let h = try await LiveServiceHarness.start(configure: { transport in
            await transport.setProvideConnectCapabilities(true)
            await transport.addCommands(["agent.create", "agent.spawn", "agent.stop"])
            await transport.setFeature("createOptions", .object(["version": .integer(1)]))
            await transport.setProjects(catalog.projects)
            for (pid, rows) in catalog.agents { await transport.setAgents(rows, forProject: pid) }
            await transport.setSnapshotOnConnect {
                Self.makeSnapshot(catalog.snapshotPayload, lastSeq: 1)
            }
        })
        defer { h.stop() }

        try await h.waitUntil { h.host?.connection == .connected && h.host?.projects.count == 2 }
        #expect(await Self.count("projects", in: h.transport) == 0, "Complete snapshot active with 0 initial REST catalog reads")

        let proj1 = CompanionProjectTarget(hostID: LiveServiceHarness.hostID, projectID: "proj-1")
        let agent1 = CompanionTarget(hostID: LiveServiceHarness.hostID, projectID: "proj-1", agentID: "agent-1-1")

        // 1. create() must force a REST catalog read so the new durable agent exists before create returns.
        await h.transport.setAgents(.array([
            .object(["id": .string("agent-1-1"), "name": .string("Agent 1-1"), "status": .string("running")]),
            .object(["id": .string("agent-created"), "name": .string("Created"), "status": .string("sleeping")]),
        ]), forProject: "proj-1")
        await h.transport.enqueue(.completed(.object([
            "agentId": .string("agent-created"),
            "projectId": .string("proj-1"),
            "state": .string("sleeping"),
        ])))
        let beforeCreate = await Self.count("projects", in: h.transport)
        let created = try await h.service.create(.init(
            project: proj1, name: "Created", color: "indigo", orchestrator: nil, model: nil,
            useWorktree: false, mcpIDs: nil, clientCommandID: "cmd-create-1"
        ))
        #expect(await Self.count("projects", in: h.transport) == beforeCreate + 1, "create() must force REST catalog read")
        try await h.waitUntil { h.host?.agent(for: created.target)?.name == "Created" }

        // 2. spawn() must force a REST catalog read so the spawned quick agent is reconciled from REST.
        await h.transport.setAgents(.array([
            .object(["id": .string("agent-1-1"), "name": .string("Agent 1-1"), "status": .string("running")]),
            .object(["id": .string("agent-created"), "name": .string("Created"), "status": .string("sleeping")]),
            .object(["id": .string("quick-1"), "name": .string("Quick 1"), "kind": .string("quick"), "status": .string("running")]),
        ]), forProject: "proj-1")
        await h.transport.enqueue(.completed(.object([
            "id": .string("quick-1"), "name": .string("Quick 1"), "state": .string("running"),
        ])))
        let beforeSpawn = await Self.count("projects", in: h.transport)
        let spawned = try await h.service.spawn(.init(project: proj1, prompt: "Inspect", clientCommandID: "cmd-spawn-1"))
        #expect(await Self.count("projects", in: h.transport) == beforeSpawn + 1, "spawn() must force REST catalog read")
        let spawnedTarget = try #require(spawned.agentTarget)
        try await h.waitUntil { h.host?.agent(for: spawnedTarget) != nil }

        // 3. wake() must force a REST catalog read so the woken agent's running status is reflected immediately.
        await h.transport.setRead("chat", LiveServiceHarness.chatSnapshot(
            fields: ["state": .string("sleeping"), "readOnly": .bool(true), "canStart": .bool(true)]
        ))
        _ = try await h.service.history(for: agent1)
        await h.transport.setAgents(.array([
            .object(["id": .string("agent-1-1"), "name": .string("Agent 1-1"), "status": .string("running")]),
        ]), forProject: "proj-1")
        await h.transport.enqueue(.completed(nil))
        let beforeWake = await Self.count("projects", in: h.transport)
        try await h.service.wake(agent1, resume: true, clientCommandID: "cmd-wake-1")
        #expect(await Self.count("projects", in: h.transport) == beforeWake + 1, "wake() must force REST catalog read")
        try await h.waitUntil { h.host?.agent(for: agent1)?.isSleepingOnDesktop == false }

        // 4. refreshSleepState() must force a REST catalog read so fresh sleep state is observed.
        await h.transport.setAgents(.array([
            .object(["id": .string("agent-1-1"), "name": .string("Agent 1-1"), "status": .string("sleeping")]),
        ]), forProject: "proj-1")
        let beforeSleep = await Self.count("projects", in: h.transport)
        try await h.service.refreshSleepState(agent1)
        #expect(await Self.count("projects", in: h.transport) == beforeSleep + 1, "refreshSleepState() must force REST catalog read")
        try await h.waitUntil { h.host?.agent(for: agent1)?.isSleepingOnDesktop == true }
    }

    @Test func forcedRefreshWhileSnapshotPendingAppliesNewAgentAndStaleSnapshotDoesNotRemoveIt() async throws {
        let catalog = Self.multiProjectCatalog(projectCount: 2, agentsPerProject: 1, status: "running")
        var networkGate: CheckedContinuation<Void, Never>?
        var networkPaused = false
        let h = try await LiveServiceHarness.start(configure: { transport in
            await transport.setProvideConnectCapabilities(true)
            await transport.addCommands(["agent.create"])
            await transport.setFeature("createOptions", .object(["version": .integer(1)]))
            await transport.setProjects(catalog.projects)
            for (pid, rows) in catalog.agents { await transport.setAgents(rows, forProject: pid) }
            await transport.setSnapshotOnConnect {
                Self.makeSnapshot(catalog.snapshotPayload, lastSeq: 1)
            }
        }, prepare: { service in
            service.onNetwork = { _, _ in
                networkPaused = true
                await withCheckedContinuation { networkGate = $0 }
            }
        })
        defer {
            networkGate?.resume()
            h.stop()
        }

        try await h.waitUntil { h.host?.connection == .connected && h.host?.hasLoadedCatalog == true && h.host?.projects.count == 2 }
        #expect(await Self.count("projects", in: h.transport) == 0)

        let proj1 = CompanionProjectTarget(hostID: LiveServiceHarness.hostID, projectID: "proj-1")
        let networkPayload: AnnexJSON = .object([
            "version": .integer(1),
            "joined": .bool(false),
            "members": .array([]),
            "removals": .array([]),
        ])

        // Sub-case A: Pre-command snapshot is queued behind a stalled drain (> 500 ms bound) when create() runs.
        // REST catalog containing `agent-created-1` must still be applied, and the stale pre-command snapshot
        // must not remove `agent-created-1` when it later finishes draining.
        let preCommandSnapshot1: AnnexJSON = .object([
            "projects": catalog.projects,
            "agents": .object(catalog.agents),
            "quickAgents": .object([:]),
            "idleDays": .integer(9),
        ])
        await h.transport.emit(.message(.init(type: "network:changed", payload: networkPayload)))
        await h.transport.emit(.message(Self.makeSnapshot(preCommandSnapshot1, lastSeq: 2)))
        try await h.waitUntil { networkPaused }

        await h.transport.setAgents(.array([
            .object(["id": .string("agent-1-1"), "name": .string("Agent 1-1"), "status": .string("running")]),
            .object(["id": .string("agent-created-1"), "name": .string("Created One"), "status": .string("sleeping")]),
        ]), forProject: "proj-1")
        await h.transport.enqueue(.completed(.object([
            "agentId": .string("agent-created-1"),
            "projectId": .string("proj-1"),
            "state": .string("sleeping"),
        ])))
        let created1 = try await h.service.create(.init(
            project: proj1, name: "Created One", color: "indigo", orchestrator: nil, model: nil,
            useWorktree: false, mcpIDs: nil, clientCommandID: "cmd-create-pending-1"
        ))
        try await h.waitUntil { h.host?.agent(for: created1.target)?.name == "Created One" }

        // Release the stale pre-command snapshot after create() applied REST; it must not remove `agent-created-1`.
        networkPaused = false
        networkGate?.resume()
        networkGate = nil
        try await h.waitUntil { h.host?.idleDays == 9 }
        try await Task.sleep(for: .milliseconds(40))
        #expect(h.host?.agent(for: created1.target)?.name == "Created One",
                "Stale pre-command snapshot draining after forced REST refresh must not remove the newly created agent")

        // Sub-case B: Pre-command snapshot is pending (< 500 ms) when create() runs; forced refresh waits for
        // it to drain for ordering, then still runs and applies the REST catalog containing `agent-created-2`.
        let preCommandSnapshot2: AnnexJSON = .object([
            "projects": catalog.projects,
            "agents": .object(catalog.agents),
            "quickAgents": .object([:]),
            "idleDays": .integer(12),
        ])
        await h.transport.emit(.message(.init(type: "network:changed", payload: networkPayload)))
        await h.transport.emit(.message(Self.makeSnapshot(preCommandSnapshot2, lastSeq: 3)))
        try await h.waitUntil { networkPaused }

        await h.transport.setAgents(.array([
            .object(["id": .string("agent-1-1"), "name": .string("Agent 1-1"), "status": .string("running")]),
            .object(["id": .string("agent-created-1"), "name": .string("Created One"), "status": .string("sleeping")]),
            .object(["id": .string("agent-created-2"), "name": .string("Created Two"), "status": .string("sleeping")]),
        ]), forProject: "proj-1")
        await h.transport.enqueue(.completed(.object([
            "agentId": .string("agent-created-2"),
            "projectId": .string("proj-1"),
            "state": .string("sleeping"),
        ])))
        let createTask = Task { @MainActor in
            try await h.service.create(.init(
                project: proj1, name: "Created Two", color: "teal", orchestrator: nil, model: nil,
                useWorktree: false, mcpIDs: nil, clientCommandID: "cmd-create-pending-2"
            ))
        }
        try await Task.sleep(for: .milliseconds(50))
        networkPaused = false
        networkGate?.resume()
        networkGate = nil
        let created2 = try await createTask.value
        try await h.waitUntil { h.host?.idleDays == 12 && h.host?.agent(for: created2.target)?.name == "Created Two" }
        try await Task.sleep(for: .milliseconds(40))
        #expect(h.host?.agent(for: created2.target)?.name == "Created Two",
                "Forced refresh after brief pending snapshot must apply the REST catalog containing the new agent")
    }

    @Test func agentStateFailureAndLivePermissionRequestRacingCatchUp() async throws {
        let catalog = Self.multiProjectCatalog(projectCount: 2, agentsPerProject: 1, status: "running")
        let seq = AtomicSeqCounter()
        let h = try await LiveServiceHarness.start(configure: { transport in
            await transport.setProvideConnectCapabilities(true)
            await transport.setProjects(catalog.projects)
            for (pid, rows) in catalog.agents { await transport.setAgents(rows, forProject: pid) }
            await transport.setFeature("agentState", .object([
                "version": .integer(1),
                "dispatcherHelpers": .object(["version": .integer(1)]),
            ]))
            await transport.setRead("agentState", Self.helperState(agentID: "agent-1-1", status: "running", helperRequestID: "req-initial"))
            await transport.setSnapshotOnConnect {
                Self.makeSnapshot(catalog.snapshotPayload, lastSeq: seq.next())
            }
        })
        defer { h.stop() }

        try await h.waitUntil {
            h.host?.connection == .connected && h.host?.dispatcherHelperPermissions.first?.requestID == "req-initial"
        }
        // Load chat history so cached projection exists and `catchUp` runs on every reconnect.
        let target = CompanionTarget(hostID: LiveServiceHarness.hostID, projectID: "proj-1", agentID: "agent-1-1")
        await h.transport.setRead("chat", LiveServiceHarness.chatSnapshot(events: [
            LiveServiceHarness.chatEvent("s1", sequence: 2, type: "session_started", data: [:]),
        ], fields: ["state": .string("running")]))
        await h.store.load(target, force: true)
        try await h.waitUntil { h.store.agent(for: target)?.status == .working }

        // Part A: `agentState` failure during reconnect keeps the host connected, avoids a redundant second read
        // in the same pass, preserves prior helper permissions, and retries `needsCatchUp` on the next reconnect.
        let stateReadsBeforeFail = await Self.count("agentState", in: h.transport)
        await h.transport.failNextRead("agentState", .disconnected)
        await h.service.suspend()
        try await h.waitUntil { h.host?.connection == .offline }
        await h.service.resume()
        try await h.waitUntil { h.host?.connection == .connected }
        try await Task.sleep(for: .milliseconds(40))
        #expect(await Self.count("agentState", in: h.transport) - stateReadsBeforeFail == 1,
                "Failed catchUp agentState read must not double-fail with a second read in the same pass")
        #expect(h.host?.dispatcherHelperPermissions.first?.requestID == "req-initial",
                "Failed agentState read must not wipe prior helper permissions")

        // Next reconnect succeeds and retries catch-up cleanly.
        await h.transport.setRead("agentState", Self.helperState(agentID: "agent-1-1", status: "running", helperRequestID: "req-recovered"))
        await h.service.suspend()
        try await h.waitUntil { h.host?.connection == .offline }
        await h.service.resume()
        try await h.waitUntil {
            h.host?.connection == .connected && h.host?.dispatcherHelperPermissions.first?.requestID == "req-recovered"
        }

        // Part B: A live `permission:request` read racing an in-flight `catchUp` agentState read must win and
        // never be overwritten or cleared when `catchUp`'s older read later finishes.
        await h.transport.holdNextRead(
            "agentState",
            returning: Self.helperState(agentID: "agent-1-1", status: "running", helperRequestID: "req-stale")
        )
        await h.service.suspend()
        try await h.waitUntil { h.host?.connection == .offline }
        await h.service.resume()
        try await h.waitUntil { await h.transport.isReadPaused("agentState") }

        // While catchUp's read is suspended with `"req-stale"`, a live `permission:request` arrives and reads `"req-live"`.
        await h.transport.setRead("agentState", Self.helperState(agentID: "agent-1-1", status: "running", helperRequestID: "req-live"))
        await h.transport.emit(.message(.init(type: "permission:request", payload: .object([
            "agentId": .string("helper-1"),
        ]))))
        try await h.waitUntil { h.host?.dispatcherHelperPermissions.first?.requestID == "req-live" }

        // Now resume catchUp's stale read; its stale token must not overwrite or clear `"req-live"`.
        await h.transport.resumeRead("agentState")
        try await h.waitUntil { h.host?.connection == .connected }
        try await Task.sleep(for: .milliseconds(40))
        #expect(h.host?.dispatcherHelperPermissions.first?.requestID == "req-live",
                "Stale catchUp agentState must not overwrite a newer live permission:request read")
    }

    @Test func dispatcherOnlyNonConnectedAndAgentsMetaPruneStatusFallbacks() async throws {
        let catalog = Self.multiProjectCatalog(projectCount: 2, agentsPerProject: 1, status: "running")
        let seq = AtomicSeqCounter()
        let snapshotWithDispatcherAndMeta: AnnexJSON = .object([
            "projects": catalog.projects,
            "agents": .object(catalog.agents),
            "quickAgents": .object([:]),
            "agentsMeta": .object([
                "agent-1-1": .object(["executionMode": .string("pty")]),
            ]),
            "dispatcher": .object([
                "enabled": .bool(true),
                "projectId": .string("__dispatcher__"),
                "agent": .object([
                    "id": .string("disp-1"),
                    "name": .string("Dispatcher"),
                    "status": .string("running"),
                ]),
            ]),
        ])
        let manual = AnnexManualClock()
        let base = ContinuousClock.now, origin = manual.now
        let h = try await LiveServiceHarness.start(configure: { transport in
            await transport.setProvideConnectCapabilities(true)
            await transport.setFeature("dispatcher", .object(["version": .integer(1), "enabled": .bool(true)]))
            await transport.setProjects(catalog.projects)
            for (pid, rows) in catalog.agents { await transport.setAgents(rows, forProject: pid) }
            await transport.setSnapshotOnConnect {
                Self.makeSnapshot(snapshotWithDispatcherAndMeta, lastSeq: seq.next())
            }
        }, prepare: { service in
            service.statusRefreshInterval = .seconds(30)
            service.statusRefreshClock = .init(now: { base + .seconds(manual.now.timeIntervalSince(origin)) }, timer: manual.clock)
            service.catalogRetryClock = AnnexManualClock().clock // Part C's failure is not retried on its own
        })
        defer { h.stop() }

        let agent1 = CompanionTarget(hostID: LiveServiceHarness.hostID, projectID: "proj-1", agentID: "agent-1-1")
        try await h.waitUntil {
            h.host?.connection == .connected
                && h.host?.dispatcher?.agent?.id.agentID == "disp-1"
                && h.host?.agent(for: agent1)?.executionMode == "pty"
        }
        #expect(await Self.count("projects", in: h.transport) == 0)

        // Part A: Targeted dirty-project refresh prunes stale snapshot `agentsMeta` for refreshed projects.
        await h.transport.setAgents(.array([
            .object(["id": .string("agent-1-1"), "name": .string("Agent 1-1"), "status": .string("idle")]),
        ]), forProject: "proj-1")
        await h.transport.emit(.message(.init(type: "agent:status", payload: .object([
            "id": .string("agent-1-1"), "status": .string("idle"),
        ]))))
        try await h.waitUntil { manual.sleeperCount == 1 }
        manual.advance(by: .seconds(31))
        try await h.waitUntil { h.host?.agent(for: agent1)?.executionMode == nil }
        #expect(await Self.count("projects", in: h.transport) == 0, "Targeted refresh must not read projects")
        #expect(await h.transport.agentsReadOrder == ["proj-1"], "Only dirty proj-1 should be read")

        // Part B: Dispatcher-only patched status event falls back to a full REST catalog refresh.
        let projectsBeforeDisp = await Self.count("projects", in: h.transport)
        await h.transport.emit(.message(.init(type: "agent:status", payload: .object([
            "id": .string("disp-1"), "status": .string("idle"),
        ]))))
        try await h.waitUntil { manual.sleeperCount == 1 }
        manual.advance(by: .seconds(31))
        try await h.waitUntil { await Self.count("projects", in: h.transport) > projectsBeforeDisp }
        #expect(await Self.count("projects", in: h.transport) == projectsBeforeDisp + 1,
                "Dispatcher-only status event must fall back to full REST refresh")

        // Part C: After a failed full refresh the host stays `.connected` on its loaded catalog (#1349), and the next
        // status refresh must be a full REST pass instead of a targeted dirty-project read, clearing the failure.
        await h.transport.failNextRead("projects", .disconnected)
        await h.transport.emit(.message(.init(type: "agent:status", payload: .object([
            "id": .string("disp-1"), "status": .string("running"),
        ]))))
        try await h.waitUntil { manual.sleeperCount == 1 }
        manual.advance(by: .seconds(31))
        try await h.waitUntil { h.host?.catalogRefreshFailed == true }
        #expect(h.host?.connection == .connected)
        // Emit a patched agent status event for proj-2 and advance past statusRefreshInterval.
        // `triggerStatusRefresh` must see the failed refresh and fall back to a full REST pass.
        let projectsBeforeFallback = await Self.count("projects", in: h.transport)
        await h.transport.emit(.message(.init(type: "agent:status", payload: .object([
            "id": .string("agent-2-1"), "status": .string("idle"),
        ]))))
        try await h.waitUntil { manual.sleeperCount == 1 }
        manual.advance(by: .seconds(31))
        try await h.waitUntil { h.host?.catalogRefreshFailed == false }
        #expect(h.host?.connection == .connected)
        #expect(await Self.count("projects", in: h.transport) == projectsBeforeFallback + 1,
                "The status refresh after a failed pass must run a full REST catalog refresh")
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
