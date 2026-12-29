import AnnexTestSupport
import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

/// A snapshot in two tiers and one agent or project at a time (`progressiveSnapshot`): usable from the first tier,
/// whole after the second, and never set back by whichever of them is older.
@MainActor @Suite(.timeLimit(.minutes(1))) struct CompanionProgressiveSnapshotTests {
    private typealias H = LiveServiceHarness

    nonisolated private static func row(_ id: String, _ status: String = "sleeping", name: String? = nil, _ fields: [String: AnnexJSON] = [:]) -> AnnexJSON {
        .object(["id": .string(id), "name": .string(name ?? id), "status": .string(status), "kind": .string("durable")].merging(fields) { _, new in new })
    }
    nonisolated private static func project(_ id: String, name: String? = nil, _ fields: [String: AnnexJSON] = [:]) -> AnnexJSON {
        .object(["id": .string(id), "name": .string(name ?? id)].merging(fields) { _, new in new })
    }
    nonisolated private static func envelope(_ type: String, _ payload: [String: AnnexJSON], epoch: String = "epoch") -> AnnexEnvelope {
        var envelope = AnnexEnvelope(type: type, payload: .object(payload))
        envelope.controlEpoch = epoch
        return envelope
    }
    nonisolated private static func tier1(_ sequence: Int64 = 100, id: String = "snap-1", projects: [AnnexJSON] = [project("project")],
                                          active: [String: [AnnexJSON]] = ["project": [row("agent", "running")]], fields: [String: AnnexJSON] = [:]) -> AnnexEnvelope {
        envelope("snapshot:tier1", ["tier": .integer(1), "snapshotId": .string(id), "epoch": .string("epoch"), "lastSeq": .integer(sequence),
            "protocolVersion": .integer(2), "projects": .array(projects), "activeAgents": .object(active.mapValues { .array($0) }), "quickAgents": .object([:]),
            "agentsMeta": .object([:]), "agentCounts": .object(["totalCount": .integer(3), "activeCount": .integer(1), "sleepingCount": .integer(2)]),
            // Every hash unknown: this phone always takes Tier 2, so they change nothing.
            "tier2Hashes": .object(["sleepingAgents": .string(""), "plugins": .string("")])].merging(fields) { _, new in new })
    }
    nonisolated private static func tier2(id: String = "snap-1", sleeping: [String: [AnnexJSON]]? = ["project": [row("napper"), row("dozer")]],
                                          epoch: String = "epoch", _ fields: [String: AnnexJSON] = [:]) -> AnnexEnvelope {
        var payload: [String: AnnexJSON] = ["tier": .integer(2), "snapshotId": .string(id), "lastSeq": .integer(100), "agentsMeta": .object([:]), "groupProjects": .array([])]
        if let sleeping { payload["sleepingAgents"] = .object(sleeping.mapValues { .array($0) }) }
        return envelope("snapshot:tier2", payload.merging(fields) { _, new in new }, epoch: epoch)
    }
    nonisolated private static func agentPatch(_ sequence: Int64, _ id: String, _ row: AnnexJSON?, project: String = "project") -> AnnexEnvelope {
        .init(type: "agent:updated", payload: .object(["patchVersion": .integer(1), "projectId": .string(project), "agentId": .string(id),
                                                       "agent": row ?? .null, "deleted": .bool(row == nil)]), seq: sequence)
    }
    nonisolated private static func projectPatch(_ sequence: Int64, _ id: String, _ row: AnnexJSON?) -> AnnexEnvelope {
        .init(type: "project:updated", payload: .object(["patchVersion": .integer(1), "projectId": .string(id), "project": row ?? .null, "deleted": .bool(row == nil)]), seq: sequence)
    }
    nonisolated private static func status(_ sequence: Int64, _ id: String, _ status: String, detail: String? = nil) -> AnnexEnvelope {
        var payload: [String: AnnexJSON] = ["id": .string(id), "status": .string(status)]
        if let detail { payload["detailedStatus"] = .object(["state": .string(detail)]) }
        return .init(type: "agent:status", payload: .object(payload), seq: sequence)
    }

    private func start(_ first: AnnexEnvelope = Self.tier1(), configure: (ScriptedAnnexTransport) async -> Void = { _ in },
                       prepare: (CompanionLiveService) -> Void = { _ in }) async throws -> H {
        try await H.start(configure: { transport in
            await transport.setFeature("wsResume", .object(["version": .integer(1)]))
            await transport.setFeature("progressiveSnapshot", .object(["version": .integer(1)]))
            await transport.setProvideConnectCapabilities(true)
            await transport.setSnapshotOnConnect { first }
            await configure(transport)
        }, prepare: prepare)
    }
    private func names(_ h: H, _ project: String = "project") -> [String]? { h.host?.projects.first { $0.id == project }?.agents.map(\.name) }
    private func agent(_ h: H, _ id: String) -> CompanionAgent? { h.host?.allAgents.first { $0.id.agentID == id } }
    private func catalogReads(_ h: H) async -> Int { await h.transport.readRoutes.filter { ["projects", "agents"].contains($0.name) }.count }
    private func send(_ h: H, _ envelopes: AnnexEnvelope...) async { for envelope in envelopes { await h.transport.emit(.message(envelope)) } }
    /// Waits until everything sent before it has been applied.
    private func settle(_ h: H, _ mark: String = UUID().uuidString) async throws {
        await send(h, .init(type: "helper_routing:changed", payload: .object(["revision": .string(mark)])))
        try await h.waitUntil { h.host?.helperRoutingRevision == mark }
        // Row changes are applied together, just after.
        for _ in 0..<5 { await Task.yield() }
    }
    private func whole(_ h: H) async throws { try await h.waitUntil { h.host?.hasLoadedCatalog == true } }

    // MARK: Tiers

    @Test func tier1IsEnoughToWorkWithAndTier2CompletesIt() async throws {
        let h = try await start(); defer { h.stop() }
        #expect(h.host?.connection == .connected && h.store.canOperate(h.target))
        #expect(h.host?.hasLoadedCatalog == false && names(h) == ["agent"], "Absence means nothing yet")
        await send(h, Self.status(101, "agent", "idle"))
        try await settle(h)
        #expect(h.host?.hasLoadedCatalog == false, "Applying a change to it doesn't make it whole")
        await send(h, Self.tier2(["orchestrators": .object(["codex": .object(["displayName": .string("Codex")])]), "ptyHost": .object(["platform": .string("darwin")])]))
        try await whole(h)
        #expect(names(h) == ["agent", "napper", "dozer"])
        #expect(agent(h, "napper")?.isSleepingOnDesktop == true && h.host?.groupProjects == [] && h.host?.providers.map(\.id) == ["codex"])
        #expect(await catalogReads(h) == 0)
        #expect(h.host?.freshensQuietly == true)
    }

    @Test func onlyAWholeSnapshotIsContinuedFrom() async throws {
        let h = try await start(); defer { h.stop() }
        await send(h, Self.status(101, "agent", "idle"))
        try await settle(h)
        // Lost between the tiers: the next connection starts over, and gets everything.
        await h.transport.setSnapshotOnConnect { Self.tier1(101, id: "snap-2", active: ["project": [Self.row("agent", "running", name: "again")]]) }
        await h.service.reconnect(hostID: H.hostID)
        try await h.waitUntil { names(h) == ["again"] }
        #expect(await h.transport.resumePoints == [nil])
        #expect(h.host?.hasLoadedCatalog == false)
        await send(h, Self.status(102, "agent", "idle"), Self.tier2(id: "snap-2"), Self.status(103, "agent", "running", detail: "working"))
        try await whole(h)
        try await h.waitUntil { agent(h, "agent")?.status == .working }
        for _ in 0..<5 { await Task.yield() } // its place is noted just after
        #expect(names(h) == ["again", "napper", "dozer"])
        await h.transport.resumeNextConnect(.init(epoch: "epoch", sinceSequence: 103, lastSequence: 104, events: [Self.agentPatch(104, "napper", nil)]))
        await h.service.reconnect(hostID: H.hostID)
        try await h.waitUntil { h.host?.connection == .connected && names(h) == ["again", "dozer"] }
        #expect(await h.transport.resumePoints.last == .init(epoch: "epoch", sequence: 103))
        #expect(await catalogReads(h) == 0)
    }

    @Test(arguments: [false, true]) func aLostTier2IsReadWhenTheNextSnapshotIsRefused(warm: Bool) async throws {
        let h = try await start(configure: { await $0.setAgents(.array([Self.row("agent", "running"), Self.row("read")])) }); defer { h.stop() }
        if warm {
            await send(h, Self.tier2())
            try await whole(h)
            await send(h, Self.tier1(200, id: "snap-2"))
        }
        await send(h, Self.status(201, "agent", "idle"))
        try await settle(h)
        // Older than what was applied, so it can't replace it, and its Tier 2 has nothing to complete.
        await h.service.reconnect(hostID: H.hostID)
        await send(h, Self.tier2(sleeping: ["project": [Self.row("old")]]))
        try await h.waitUntil { names(h) == ["agent", "read"] }
        #expect(h.host?.hasLoadedCatalog == true)
    }

    @Test(arguments: [false, true]) func theWaitForTier2EndsWithItsConnection(reachable: Bool) async throws {
        let manual = AnnexManualClock(), origin = manual.now, base = ContinuousClock.now
        let h = try await start(prepare: { $0.statusRefreshClock = .init(now: { base + .seconds(manual.now.timeIntervalSince(origin)) }, timer: manual.clock) })
        defer { h.stop() }
        await manual.waitForSleeper(due: CompanionLiveService.tier2WaitBound)
        if !reachable { await h.transport.failProjects(.disconnected) }
        await h.transport.emit(.connection(.reconnecting(attempt: 1, delaySeconds: 1)))
        try await h.waitUntil { h.host?.connection == .reconnecting }
        manual.advance(by: CompanionLiveService.tier2WaitBound)
        try await settle(h)
        #expect(h.host?.connection == .reconnecting && h.host?.catalogRefreshFailed != true, "A read can't stand in for a socket")
        #expect(await catalogReads(h) == 0)
        await h.transport.failProjects(nil)
        for event in [.connection(.connecting), .connection(.connected), .message(Self.tier1(id: "snap-2")), .message(Self.tier2(id: "snap-2"))] as [AnnexTransportEvent] {
            await h.transport.emit(event)
        }
        try await whole(h)
        try await h.waitUntil { h.host?.connection == .connected }
        #expect(names(h) == ["agent", "napper", "dozer"])
        #expect(await catalogReads(h) == 0)
    }

    @Test func aTier2ThatCameBeforeTheDropStillApplies() async throws {
        let h = try await start(); defer { h.stop() }
        await send(h, Self.tier2())
        await h.transport.emit(.connection(.reconnecting(attempt: 1, delaySeconds: 1)))
        try await h.waitUntil { h.host?.connection == .reconnecting }
        #expect(h.host?.hasLoadedCatalog == true && names(h) == ["agent", "napper", "dozer"])
    }

    @Test func aReconnectKeepsSleepingAgentsUntilTier2SaysWhichAreLeft() async throws {
        let h = try await start(); defer { h.stop() }
        await send(h, Self.tier2(sleeping: ["project": [Self.row("first"), Self.row("napper"), Self.row("dozer")]]))
        try await whole(h)
        await h.transport.setSnapshotOnConnect { Self.tier1(200, id: "snap-2", active: ["project": [Self.row("napper", "running"), Self.row("new", "running")]]) }
        await h.service.reconnect(hostID: H.hostID)
        // Shown as connected throughout, so the rows say when it's applied: known agents stay in their places.
        try await h.waitUntil { names(h) == ["agent", "first", "napper", "dozer", "new"] }
        #expect(agent(h, "agent")?.isSleepingOnDesktop == true && agent(h, "napper")?.isSleepingOnDesktop == false)
        #expect(h.host?.hasLoadedCatalog == true)
        await send(h, Self.tier2(id: "snap-2", sleeping: ["project": [Self.row("agent"), Self.row("first", name: "renamed")]]))
        try await h.waitUntil { names(h) == ["agent", "renamed", "napper", "new"] }
        #expect(await catalogReads(h) == 0)
    }

    @Test func whatArrivedBetweenTheTiersWins() async throws {
        let h = try await start(); defer { h.stop() }
        await send(h, Self.status(101, "agent", "idle"),
                   Self.agentPatch(102, "napper", Self.row("napper", "running", name: "woken")),
                   Self.agentPatch(103, "dozer", nil),
                   Self.agentPatch(104, "late", Self.row("late", "running")),
                   Self.status(105, "napper", "idle"),
                   Self.projectPatch(106, "added", Self.project("added")),
                   Self.agentPatch(107, "inside", Self.row("inside", "running"), project: "added"),
                   Self.tier2(["agentsMeta": .object(["napper": .object(["detailedStatus": .object(["state": .string("working")])])])]))
        try await whole(h)
        #expect(Set(names(h) ?? []) == ["agent", "woken", "late"], "Built before the patches, it neither undoes nor revives")
        #expect(agent(h, "agent")?.status == .idle && agent(h, "napper")?.status == .idle && agent(h, "napper")?.detail == nil)
        #expect(names(h, "added") == ["inside"])
    }

    @Test func aRecreatedProjectCannotInheritAgentsFromBeforeItsDeletion() throws {
        var patches = CompanionCatalogPatches()
        let old: AnnexJSON = .object(["projects": .array([Self.project("project")]),
                                     "agents": .object(["project": .array([Self.row("old")])]),
                                     "quickAgents": .object(["project": .array([Self.row("quick")])]),
                                     "agentsMeta": .object(["old": .object([:]), "quick": .object([:])])])
        for envelope in [Self.projectPatch(101, "project", nil), Self.projectPatch(102, "project", Self.project("project", name: "New")),
                         Self.agentPatch(103, "fresh", Self.row("fresh", "running"))] {
            let payload = try #require(envelope.payload)
            let patch = try #require(CompanionEntityPatch(type: envelope.type, payload: payload))
            patches.note(patch, sequence: UInt64(try #require(envelope.seq)))
        }
        let rebuilt = patches.applied(to: old, after: 100)
        #expect(rebuilt["projects"].arrayValue.first?["name"] == .string("New"))
        #expect(rebuilt["agents"]?["project"].arrayValue.map { $0["id"]?.string } == ["fresh"])
        #expect(rebuilt["quickAgents"]?["project"] == nil)
        #expect(rebuilt["agentsMeta"] == .object([:]))
        // A targeted read that already saw the recreation must keep its newly fetched agents.
        patches.settle(through: 103, agents: ["fresh"], projects: ["project"])
        #expect(patches.applied(to: rebuilt)["agents"] == rebuilt["agents"])
    }

    @Test func aRecreatedProjectCannotInheritQuickAgentsFromTheLiveCache() async throws {
        let h = try await H.startForChaos {
            await $0.setProvideConnectCapabilities(true)
            await $0.setFeature("progressiveSnapshot", .object(["version": .integer(1)]))
            await $0.setSnapshotOnConnect {
                Self.tier1(fields: ["quickAgents": .object(["project": .array([Self.row("quick", "running", ["kind": .string("quick")])])])])
            }
        }
        defer { h.stop() }
        let events = h.service.events()
        await send(h, Self.projectPatch(101, "project", nil), Self.projectPatch(102, "project", Self.project("project", name: "New")),
                   Self.agentPatch(103, "fresh", Self.row("fresh", "running")), Self.tier2())
        for await event in events {
            guard case .hosts(let hosts) = event, let host = hosts.first, host.hasLoadedCatalog else { continue }
            #expect(host.projects.first?.name == "New")
            #expect(host.projects.first?.agents.map(\.name) == ["fresh"])
            break
        }
    }

    @Test func aLateTier2CannotUndoNewerLinksOrTheme() async throws {
        let manual = AnnexManualClock()
        let h = try await H.startForChaos(clock: manual) {
            await $0.setProvideConnectCapabilities(true)
            await $0.setFeature("progressiveSnapshot", .object(["version": .integer(1)]))
            await $0.setSnapshotOnConnect { Self.tier1() }
        }
        defer { h.stop() }
        await manual.waitForSleeper(due: CompanionLiveService.tier2WaitBound)
        let theme = AnnexJSON.object(["base": .string("#101010"), "text": .string("#fafafa"), "accent": .string("#7c3aed"),
                                      "terminalColors": .object(["background": .string("#000000")])])
        let oldTheme = AnnexJSON.object(["base": .string("#202020"), "text": .string("#ffffff"), "accent": .string("#112233")])
        let links = AnnexJSON.object(["projectLinks": .array([]), "projectLinksTruncated": .bool(false)])
        let events = h.service.events()
        await send(h, .init(type: "theme:changed", payload: theme, seq: 101),
                   .init(type: "project-links:changed", payload: links, seq: 102),
                   Self.tier2(["theme": oldTheme, "projectLinks": .array([]), "projectLinksTruncated": .bool(true)]))
        for await event in events {
            guard case .hosts(let hosts) = event, let host = hosts.first, host.hasLoadedCatalog else { continue }
            #expect(host.theme == CompanionLiveService.theme(from: theme, terminal: theme["terminalColors"]))
            #expect(host.projectLinks?.projectLinksTruncated == false)
            #expect(host.projects.first?.agents.count == 3)
            break
        }
        #expect(manual.sleeperCount == 0)
    }

    @Test(arguments: ["snapshot", "epoch"]) func anotherSnapshotsTier2IsNeverApplied(fault: String) async throws {
        let h = try await start(); defer { h.stop() }
        await send(h, fault == "epoch" ? Self.tier2(epoch: "other") : Self.tier2(id: "snap-0"))
        try await settle(h)
        #expect(h.host?.hasLoadedCatalog == false && names(h) == ["agent"])
        // A whole snapshot replaces the first tier, and what would have completed it.
        await send(h, Self.envelope("snapshot", ["lastSeq": .integer(110), "projects": .array([Self.project("project")]),
                                                 "agents": .object(["project": .array([Self.row("only", "running")])]), "groupProjects": .array([])]))
        try await whole(h)
        await send(h, Self.tier2())
        try await settle(h)
        #expect(names(h) == ["only"])
    }

    @Test func whatTier2LeavesOutStaysAsItWas() async throws {
        let h = try await start(configure: {
            await $0.setFeature("projectLinks", .object(["version": .integer(1), "snapshotField": .string("projectLinks"), "event": .string("project-links:changed")]))
        }); defer { h.stop() }
        await send(h, Self.tier2(["finishedQuickAgents": .object([:]), "ptyHost": .object(["platform": .string("win32")]),
                                  "projectLinks": .array([]), "projectLinksTruncated": .bool(false)]))
        try await whole(h)
        let before = h.host
        #expect(before?.groupProjects == [] && before?.projectLinks != nil)
        await h.transport.setAgents(.array([Self.row("agent", "running"), Self.row("read")]))
        await h.transport.setSnapshotOnConnect { Self.tier1(200, id: "snap-2") }
        await h.service.reconnect(hostID: H.hostID)
        try await h.waitUntil { h.host?.connection == .connected }
        var left = Self.tier2(id: "snap-2", sleeping: nil)
        guard case .object(var payload)? = left.payload else { return }
        payload["groupProjects"] = nil
        payload["snapshotTruncated"] = .object(["version": .integer(1), "reason": .string("frame_limit"), "omitted": .array([.string("sleepingAgents"), .string("groupProjects")]), "bytes": .integer(1)])
        left = Self.envelope("snapshot:tier2", payload)
        await send(h, left)
        // The agents it couldn't fit are read instead.
        try await h.waitUntil { Set(names(h) ?? []) == ["agent", "read"] }
        #expect(h.host?.groupProjects == [] && h.host?.finishedQuickAgents == before?.finishedQuickAgents && h.host?.projectLinks == before?.projectLinks)
        #expect(await catalogReads(h) == 2)
    }

    @Test func aTier2ThatNeverComesIsReadInstead() async throws {
        let manual = AnnexManualClock(), origin = manual.now, base = ContinuousClock.now
        let h = try await start(configure: { await $0.setAgents(.array([Self.row("agent", "running"), Self.row("napper")])) },
                                prepare: { $0.statusRefreshClock = .init(now: { base + .seconds(manual.now.timeIntervalSince(origin)) }, timer: manual.clock) })
        defer { h.stop() }
        await manual.waitForSleeper(due: CompanionLiveService.tier2WaitBound)
        manual.advance(by: CompanionLiveService.tier2WaitBound)
        try await whole(h)
        #expect(names(h) == ["agent", "napper"])
        // Late after all: what was read is newer, and the rest is still wanted.
        await send(h, Self.tier2(sleeping: ["project": [Self.row("gone")]]))
        try await h.waitUntil { h.host?.groupProjects == [] }
        #expect(names(h) == ["agent", "napper"])
    }

    @Test(arguments: [false, true]) func coldStartShowsUpdatingUntilTier2OrFallbackSurfacesSleepingAgentRequests(usesFallback: Bool) async throws {
        let manual = AnnexManualClock(), origin = manual.now, base = ContinuousClock.now
        let sleepingHelperRequest: AnnexJSON = .object([
            "requestId": .string("hreq-sleeping"),
            "kind": .string("start"),
            "projectId": .string("project"),
            "requester": .object(["agentId": .string("napper"), "name": .string("Napper")]),
            "helper": .object(["name": .string("Scout")]),
            "summary": .string("Wants to start the helper Scout"),
        ])
        let sleepingGrantRequest: AnnexJSON = .object([
            "requestId": .string("greq-sleeping"),
            "kind": .string("call"),
            "projectId": .string("project"),
            "agent": .object(["agentId": .string("napper"), "name": .string("Napper")]),
            "summary": .string("Asks to link a project."),
        ])
        let activeWaiting = Self.row("agent", "running", [
            "detailedStatus": .object(["state": .string("needs_permission"), "toolName": .string("Bash"), "message": .string("Run tests")])
        ])
        let first = Self.tier1(active: ["project": [activeWaiting]], fields: [
            "helperRequests": .array([sleepingHelperRequest]),
            "grantRequests": .array([sleepingGrantRequest]),
        ])
        let h = try await start(first, configure: { transport in
            await transport.setAgents(.array([activeWaiting, Self.row("napper", name: "Napper")]))
        }, prepare: { service in
            if usesFallback {
                service.statusRefreshClock = .init(now: { base + .seconds(manual.now.timeIntervalSince(origin)) }, timer: manual.clock)
            }
        })
        defer { h.stop() }

        #expect(h.host?.connection == .connected)
        #expect(h.host?.hasLoadedCatalog == false)
        #expect(h.host?.isFreshening == false)
        // Even though the active agent already appears in Needs you, the quiet Updating… state stays until Tier 2 or fallback completes.
        #expect(h.store.attentionItems().map(\.agent.id.agentID) == ["agent"])
        #expect(CompanionAttentionAvailability.connectionSummary(in: h.store.hosts) == CompanionHomeSummary.fresheningLabel)
        #expect(!CompanionConnectionNotice(hosts: h.store.hosts).isVisible)

        if usesFallback {
            await manual.waitForSleeper(due: CompanionLiveService.tier2WaitBound)
            manual.advance(by: CompanionLiveService.tier2WaitBound)
        } else {
            await send(h, Self.tier2(sleeping: ["project": [Self.row("napper", name: "Napper")]]))
        }
        try await whole(h)

        #expect(h.host?.hasLoadedCatalog == true)
        #expect(CompanionAttentionAvailability.connectionSummary(in: h.store.hosts) == nil)
        let items = h.store.attentionItems()
        #expect(items.contains { $0.helperRequest?.id == "hreq-sleeping" && $0.agent.id.agentID == "napper" })
        #expect(items.contains { $0.grantRequest?.id == "greq-sleeping" && $0.agent.id.agentID == "napper" })
    }

    // MARK: Patches

    @Test func oneAgentOrProjectChangesInPlace() async throws {
        let h = try await start(Self.tier1(fields: ["projectState": .object(["project": .object(["pinned": .bool(false), "inactive": .bool(false), "idle": .bool(true)])])])); defer { h.stop() }
        await send(h, Self.tier2())
        try await whole(h)
        await send(h, Self.agentPatch(101, "napper", Self.row("napper", name: "Renamed", ["model": .string("opus")])), Self.agentPatch(102, "dozer", nil),
                   Self.projectPatch(103, "project", Self.project("project", name: "Renamed project", ["pinned": .bool(true), "inactive": .bool(false)])),
                   Self.projectPatch(104, "second", Self.project("second")), Self.agentPatch(105, "other", Self.row("other"), project: "second"))
        try await h.waitUntil { names(h, "second") == ["other"] }
        #expect(names(h) == ["agent", "Renamed"] && agent(h, "napper")?.model == "opus")
        #expect(h.host?.projects.map(\.name) == ["Renamed project", "second"])
        #expect(h.host?.projectState?["project"] == .init(pinned: true), "A pinned project is never idle")
        // Seen already, so an old copy of it changes nothing; the next does.
        await send(h, Self.agentPatch(105, "other", nil, project: "second"), Self.projectPatch(106, "project", nil))
        try await h.waitUntil { h.host?.projects.map(\.id) == ["second"] }
        #expect(names(h, "second") == ["other"] && agent(h, "agent") == nil)
        #expect(await catalogReads(h) == 0)
    }

    @Test func aReadInFlightDoesNotUndoAPatch() async throws {
        let h = try await start(); defer { h.stop() }
        await send(h, Self.tier2())
        try await whole(h)
        await h.transport.holdNextRead("agents", returning: .array([Self.row("agent", "running"), Self.row("napper"), Self.row("dozer")]))
        await send(h, .init(type: "agent:deleted", payload: .object(["id": .string("elsewhere")]), seq: 101))
        try await h.waitUntil { await h.transport.isReadPaused("agents") }
        await send(h, Self.agentPatch(102, "dozer", nil), Self.agentPatch(103, "napper", Self.row("napper", name: "Renamed")))
        try await h.waitUntil { names(h) == ["agent", "Renamed"] }
        await h.transport.resumeRead("agents")
        try await h.waitUntil { h.host?.projects.first?.name == "Project" }
        #expect(names(h) == ["agent", "Renamed"])
    }

    @Test func aPatchFromANewerDesktopIsReadInstead() async throws {
        let h = try await start(configure: { await $0.setAgents(.array([Self.row("agent", "running", name: "Read")])) }); defer { h.stop() }
        await send(h, Self.tier2())
        try await whole(h)
        await send(h, .init(type: "agent:updated", payload: .object(["patchVersion": .integer(2), "projectId": .string("project"), "agentId": .string("agent")]), seq: 101))
        try await h.waitUntil { names(h) == ["Read"] }
    }

    @Test func aNetworkPatchCarriesTheWholeView() async throws {
        let h = try await start(); defer { h.stop() }
        var received: [AnnexNetworkSnapshot] = []
        h.service.onNetwork = { _, snapshot in received.append(snapshot) }
        let summary = try #require(try ContractFixtures.json("network-changed.json")["frame"]?["payload"])
        await send(h, .init(type: "network:updated", payload: .object(["patchVersion": .integer(1), "revision": .string("r"), "summary": summary]), seq: 101))
        try await h.waitUntil { !received.isEmpty }
        #expect(received.count == 1)
        h.service.onNetwork = nil
    }

    @Test func malformedPatchesAreRefused() {
        func patch(_ type: String, _ fields: [String: AnnexJSON]) -> CompanionEntityPatch? {
            .init(type: type, payload: .object(["patchVersion": .integer(1), "projectId": .string("p"), "agentId": .string("a")].merging(fields) { _, new in new }))
        }
        #expect(patch("agent:updated", ["agent": Self.row("a")])?.row != nil)
        #expect(patch("agent:updated", ["agent": .null, "deleted": .bool(true)])?.entity == .agent(project: "p", id: "a"))
        #expect(patch("agent:updated", ["agent": .null]) == nil && patch("agent:updated", ["agent": Self.row("b")]) == nil)
        #expect(patch("agent:updated", ["agentId": .string("")]) == nil && patch("project:updated", ["project": Self.project("q")]) == nil)
    }

    // MARK: Freshness

    private func host(_ connection: CompanionConnection, quiet: Bool = true, loaded: Bool = true) -> CompanionHost {
        var asking = CompanionAgent(id: .init(hostID: "mac", projectID: "p", agentID: "asking"), name: "Asking", subtitle: "", status: .approval)
        asking.lastActivity = Date(timeIntervalSince1970: 1)
        var host = CompanionHost(id: "mac", name: "Mac", endpoint: "", connection: connection, projects: [.init(id: "p", name: "App", agents: [asking])])
        host.freshensQuietly = quiet; host.hasLoadedCatalog = loaded
        return host
    }

    @Test(arguments: [CompanionConnection.connecting, .reconnecting, .synchronizing]) func whatWasLoadedStaysWhileItFreshens(connection: CompanionConnection) {
        let warm = host(connection)
        let store = CompanionStore(service: CompanionPreviewService())
        store.hosts = [warm]
        #expect(warm.isFreshening && store.attentionItems().map(\.agent.name) == ["Asking"] && store.needsYouBadgeCount == 1)
        #expect(!store.canOperate(.init(hostID: "mac", projectID: "p", agentID: "asking")), "Shown, but not answerable yet")
        #expect(CompanionHomeSummary(hosts: [warm], needsYou: 1).accessibilityLabel == "0 working, 1 needs you, Updating…")
        #expect(!CompanionConnectionNotice(hosts: [warm]).isVisible)
        #expect(CompanionAttentionAvailability(hosts: [warm]).emptyTitle != "All caught up")
        // Nothing to keep showing, or a desktop that takes its time: as before.
        for other in [host(connection, quiet: false), host(connection, loaded: false)] {
            store.hosts = [other]
            #expect(!other.isFreshening && store.attentionItems().isEmpty && CompanionConnectionNotice(hosts: [other]).isVisible)
            #expect(!CompanionHomeSummary(hosts: [other], needsYou: 0).isFreshening)
        }
    }

    @Test func aSettledConnectionIsNeverFreshening() {
        for connection in [CompanionConnection.connected, .offline, .failed("Refused")] { #expect(!host(connection).isFreshening) }
    }

    // MARK: Older desktops

    @Test func aDesktopWithoutItIsAsBefore() async throws {
        let h = try await H.start { transport in
            await transport.setSnapshotOnConnect { Self.envelope("snapshot", ["lastSeq": .integer(100), "projects": .array([Self.project("project")]),
                "agents": .object(["project": .array([Self.row("agent", "running"), Self.row("napper")])]), "groupProjects": .array([])]) }
        }
        defer { h.stop() }
        #expect(h.host?.hasLoadedCatalog == true && names(h) == ["agent", "napper"] && h.host?.freshensQuietly == false)
        await h.transport.setConnectSilently()
        await h.service.reconnect(hostID: H.hostID)
        await h.transport.emit(.connection(.connecting))
        try await h.waitUntil { h.host?.connection == .connecting }
        #expect(h.host?.isFreshening == false && CompanionConnectionNotice(hosts: h.store.hosts).isVisible)
    }

    // MARK: Size

    /// A busy desktop: 20 projects, 400 agents of which 12 aren't asleep.
    @Test func theFirstTierIsAFractionOfTheSnapshot() throws {
        func size(_ envelope: AnnexEnvelope) throws -> Int { try JSONEncoder().encode(envelope).count }
        let fields: [String: AnnexJSON] = ["color": .string("indigo"), "branch": .string("feature/something-descriptive"), "model": .string("claude-opus"),
            "orchestrator": .string("claude-code"), "access": .string("auto"), "lastActivityAt": .integer(1_797_984_632_596),
            "orchestration": .object(["maxHelpers": .integer(4), "canStartHelpers": .bool(true)])]
        let projects = (0..<20).map { Self.project("project-\($0)", ["path": .string("/Users/someone/source/project-\($0)")]) }
        var active: [String: [AnnexJSON]] = [:], sleeping: [String: [AnnexJSON]] = [:]
        for index in 0..<400 {
            let awake = index < 12
            let row = Self.row("agent-\(index)", awake ? "running" : "sleeping", fields)
            if awake { active["project-\(index % 20)", default: []].append(row) } else { sleeping["project-\(index % 20)", default: []].append(row) }
        }
        let theme: [String: AnnexJSON] = ["theme": .object(["base": .string("#1c1c1e"), "accent": .string("#8b7fff")])]
        let first = Self.tier1(projects: projects, active: active), second = Self.tier2(sleeping: sleeping, theme)
        let whole = Self.envelope("snapshot", ["projects": .array(projects), "agents": .object(active.merging(sleeping) { $0 + $1 }.mapValues { .array($0) }), "groupProjects": .array([])].merging(theme) { $1 })
        let sizes = try (size(first), size(second), size(whole))
        print("snapshot bytes: tier 1 \(sizes.0), tier 2 \(sizes.1), whole \(sizes.2)")
        #expect(sizes.0 * 8 < sizes.2 && sizes.0 + sizes.1 < sizes.2 + 2000)
    }
}
