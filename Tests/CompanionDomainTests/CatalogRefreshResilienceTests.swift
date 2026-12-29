import AnnexTestSupport
import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

/// One failed catalog read on a live connection keeps the loaded catalog and the connection, so a waiting agent can
/// still be answered, and retries by itself without a socket event (#1349). Retries run on a manual clock.
@MainActor @Suite(.timeLimit(.minutes(1))) struct CatalogRefreshResilienceTests {
    typealias H = LiveServiceHarness
    static let failure = AnnexTransportError.rejected(status: 500, code: "internal", message: nil)

    static func rows(_ id: String, name: String, status: String = "idle") -> AnnexJSON {
        .array([.object(["id": .string(id), "name": .string(name), "status": .string(status)])])
    }
    /// Three projects with one agent each: `project`/`agent`, `p2`/`a2`, `p3`/`a3`.
    static func configure(_ transport: ScriptedAnnexTransport) async {
        await transport.setProjects(.array(["project", "p2", "p3"].map { .object(["id": .string($0), "name": .string($0)]) }))
        await transport.setAgents(rows("agent", name: "Agent"), forProject: "project")
        await transport.setAgents(rows("a2", name: "Two"), forProject: "p2")
        await transport.setAgents(rows("a3", name: "Three"), forProject: "p3")
        await transport.setRead("chat", H.chatSnapshot())
    }
    static func start(_ clock: AnnexManualClock, waitForConnection: Bool = true, extra: (ScriptedAnnexTransport) async -> Void = { _ in },
                      prepare: (CompanionLiveService) -> Void = { _ in }) async throws -> H {
        try await H.start(waitForConnection: waitForConnection, configure: { await configure($0); await extra($0) },
                          prepare: { $0.catalogRetryClock = clock.clock; prepare($0) })
    }
    static func passes(_ h: H) async -> Int { await h.transport.readRoutes.filter { $0.name == "projects" }.count }
    static func names(_ h: H) -> [String: [String]] {
        Dictionary(uniqueKeysWithValues: (h.host?.projects ?? []).map { ($0.id, $0.agents.map(\.name)) })
    }
    /// A structural event, which starts a full catalog pass.
    static func refresh(_ h: H) async {
        await h.transport.emit(.message(.init(type: "agent:deleted", payload: .object(["id": .string("gone")]))))
    }
    /// A full pass whose project list fails, with its first retry waiting.
    static func failRefresh(_ h: H, _ clock: AnnexManualClock) async throws {
        await h.transport.failProjects(failure)
        await refresh(h)
        try await h.waitUntil { h.host?.catalogRefreshFailed == true }
        await clock.waitForSleeper(due: .seconds(1))
    }

    // MARK: A loaded catalog on a live socket

    @Test func aFailedReadKeepsSendingAvailableAndRecoversWithoutASocketEvent() async throws {
        let clock = AnnexManualClock()
        let h = try await Self.start(clock)
        defer { h.stop() }
        await h.store.load(h.target, force: true)
        #expect(h.store.canSend(h.target))
        // The chat's answer sets what the row can do; its session details come in the host update after it.
        try await h.waitUntil { h.host?.agent(for: h.target)?.session != nil }
        let loaded = h.host?.projects
        try await Self.failRefresh(h, clock)
        #expect(h.host?.connection == .connected && h.host?.projects == loaded)
        #expect(h.store.canOperate(h.target) && h.store.canSend(h.target))
        h.store.setDraft("Still there?", for: h.target)
        await h.store.sendDraft(to: h.target)
        #expect(await h.transport.executed.count == 1, "the message was sent")

        await h.transport.failProjects(nil)
        await h.transport.setAgents(Self.rows("a2", name: "Two renamed"), forProject: "p2")
        clock.advance(by: .seconds(1))
        try await h.waitUntil { Self.names(h)["p2"] == ["Two renamed"] && h.host?.catalogRefreshFailed == false }
        #expect(h.host?.connection == .connected)
        #expect(clock.sleeperCount == 0, "no retry is left behind")
        #expect(await h.transport.connectCount == 1)
        #expect(await h.transport.subscriptionCount == 1)
    }

    @Test func aFailedReadKeepsAWaitingApprovalAnswerable() async throws {
        let clock = AnnexManualClock()
        let h = try await Self.start(clock) { await $0.setRead("chat", DeadConnectionHistoryDeferralTests.approvalSnapshot) }
        defer { h.stop() }
        await h.store.load(h.target, force: true)
        try await Self.failRefresh(h, clock)
        #expect(h.store.canOperate(h.target))
        let approval = try #require(DeadConnectionHistoryDeferralTests.pendingApproval(h))
        await h.store.respond(approval, option: approval.options[0], target: h.target)
        #expect(await h.transport.executed.map(\.kind) == [.permission(agentID: "agent", sessionID: "s1", requestID: "perm-1", optionID: "allow")])
    }

    /// The refresh after a resync fails: the host still becomes operable on the catalog it had.
    @Test func aFailedReadDuringAResyncStillConnects() async throws {
        let clock = AnnexManualClock()
        let h = try await Self.start(clock)
        defer { h.stop() }
        await h.transport.failProjects(Self.failure)
        await h.transport.emit(.resyncRequired(.reconnected))
        try await h.waitUntil { h.host?.connection == .connected && h.host?.catalogRefreshFailed == true }
        #expect(Self.names(h) == ["project": ["Agent"], "p2": ["Two"], "p3": ["Three"]])
    }

    @Test func retriesBackOffToThirtySecondsAndStartOverAfterASuccess() async throws {
        let clock = AnnexManualClock()
        let h = try await Self.start(clock)
        defer { h.stop() }
        try await Self.failRefresh(h, clock)
        for seconds in [1, 3, 10, 30, 30] {
            await clock.waitForSleeper(due: .seconds(seconds))
            #expect(clock.sleeperCount == 1)
            let before = await Self.passes(h)
            clock.advance(by: Duration.seconds(seconds) - Duration.milliseconds(1))
            #expect(clock.sleeperCount == 1, "not due before \(seconds) s")
            clock.advance(by: .milliseconds(1))
            try await h.waitUntil { await Self.passes(h) == before + 1 }
        }
        await clock.waitForSleeper(due: .seconds(30))
        #expect(h.host?.connection == .connected)
        await h.transport.failProjects(nil)
        clock.advance(by: .seconds(30))
        try await h.waitUntil { h.host?.catalogRefreshFailed == false }
        try await Self.failRefresh(h, clock) // waits for a 1 s retry again
    }

    // MARK: A refused pairing

    enum Refresh: CaseIterable { case full, targeted, cold }
    nonisolated static let refusals: [AnnexTransportError] = [.unauthorized, .forbidden, .identityMismatch, .trustRequired, .credentialMissing,
                                                  .rejected(status: 401, code: "peer_not_paired")]
    /// The desktop refusing this pairing is not a failed read: the host says so, and nothing repeats the read.
    @Test(arguments: refusals, Refresh.allCases)
    func aRefusedPairingIsShownAsFailedAndNotRetried(_ refusal: AnnexTransportError, _ refresh: Refresh) async throws {
        let clock = AnnexManualClock()
        let h = try await Self.start(clock, waitForConnection: refresh != .cold, extra: {
            if refresh == .cold { await $0.failProjects(refusal) }
        }, prepare: { $0.statusRefreshInterval = .zero })
        defer { h.stop() }
        switch refresh {
        case .full:
            await h.transport.failProjects(refusal)
            await Self.refresh(h)
        case .targeted:
            await h.transport.failAgents(refusal, forProject: "p2")
            await h.transport.emit(.message(.init(type: "agent:status", payload: .object(["id": .string("a2"), "status": .string("running")]))))
        case .cold: break
        }
        try await h.waitUntil { h.host?.connection == .failed(CompanionLiveService.readableError(refusal)) }
        #expect(!h.store.canOperate(h.target) && h.host?.catalogRefreshFailed == true)
        let before = await Self.passes(h)
        try await Task.sleep(for: .milliseconds(50))
        #expect(clock.sleeperCount == 0, "a refusal schedules no retry")
        clock.advance(by: .seconds(60))
        try await Task.sleep(for: .milliseconds(50))
        #expect(await Self.passes(h) == before)
    }

    @Test func aFailedReadAfterARefusalDoesNotReconnectTheHost() async throws {
        let clock = AnnexManualClock()
        let h = try await Self.start(clock)
        defer { h.stop() }
        await h.transport.failProjects(.unauthorized)
        await Self.refresh(h)
        try await h.waitUntil { h.host?.connection == .failed(CompanionLiveService.readableError(AnnexTransportError.unauthorized)) }
        await h.transport.failProjects(Self.failure)
        await Self.refresh(h)
        try await h.waitUntil { h.host?.connection == .failed(CompanionLiveService.readableError(Self.failure)) }
        #expect(!h.store.canOperate(h.target))
        // An ordinary failure retries, and a successful read connects.
        await h.transport.failProjects(nil)
        await clock.waitForSleeper(due: .seconds(1))
        clock.advance(by: .seconds(1))
        try await h.waitUntil { h.host?.connection == .connected && h.host?.catalogRefreshFailed == false }
    }

    // MARK: One project

    @Test func aProjectDeletedMidReadIsTheOnlyOneRemoved() async throws {
        let clock = AnnexManualClock()
        let h = try await Self.start(clock)
        defer { h.stop() }
        await h.transport.failAgents(.rejected(status: 404, code: "not_found"), forProject: "p2")
        await Self.refresh(h)
        try await h.waitUntil { h.host?.projects.contains { $0.id == "p2" } == false }
        #expect(Self.names(h) == ["project": ["Agent"], "p3": ["Three"]])
        #expect(h.host?.connection == .connected && h.host?.catalogRefreshFailed == false)
        #expect(clock.sleeperCount == 0, "a deleted project is not a failure to retry")
    }

    @Test func aProjectThatCannotBeReadKeepsItsAgentsWhileTheOthersUpdate() async throws {
        let clock = AnnexManualClock()
        let h = try await Self.start(clock)
        defer { h.stop() }
        await h.transport.failAgents(Self.failure, forProject: "p2")
        await h.transport.setAgents(Self.rows("a2", name: "Two renamed"), forProject: "p2")
        await h.transport.setAgents(Self.rows("a3", name: "Three renamed"), forProject: "p3")
        await Self.refresh(h)
        try await h.waitUntil { h.host?.catalogRefreshFailed == true }
        #expect(Self.names(h) == ["project": ["Agent"], "p2": ["Two"], "p3": ["Three renamed"]])
        #expect(h.host?.connection == .connected)

        await h.transport.failAgents(nil, forProject: "p2")
        await clock.waitForSleeper(due: .seconds(1))
        clock.advance(by: .seconds(1))
        try await h.waitUntil { Self.names(h)["p2"] == ["Two renamed"] && h.host?.catalogRefreshFailed == false }
        #expect(clock.sleeperCount == 0)
    }

    /// The targeted refresh after a status event fails: the row keeps the event's status, and a full pass retries.
    @Test func aFailedTargetedRefreshKeepsTheHostConnectedAndRetriesInFull() async throws {
        let clock = AnnexManualClock()
        let h = try await Self.start(clock, prepare: { $0.statusRefreshInterval = .zero })
        defer { h.stop() }
        let before = await Self.passes(h)
        await h.transport.failAgents(Self.failure, forProject: "p2")
        await h.transport.emit(.message(.init(type: "agent:status", payload: .object([
            "id": .string("a2"), "status": .string("running"), "detailedStatus": .object(["state": .string("working")])]))))
        try await h.waitUntil { h.host?.catalogRefreshFailed == true }
        #expect(h.host?.connection == .connected)
        #expect(h.host?.projects.first { $0.id == "p2" }?.agents.first?.status == .working)
        #expect(await Self.passes(h) == before, "a targeted refresh reads no project list")

        await h.transport.failAgents(nil, forProject: "p2")
        await clock.waitForSleeper(due: .seconds(1))
        clock.advance(by: .seconds(1))
        try await h.waitUntil { h.host?.catalogRefreshFailed == false }
        #expect(await Self.passes(h) == before + 1)
    }

    /// A targeted refresh queued behind one that fails runs as a full pass, without waiting for the retry.
    @Test func aStatusRefreshQueuedBehindAFailedOneRunsInFull() async throws {
        let clock = AnnexManualClock()
        let h = try await Self.start(clock, prepare: { $0.statusRefreshInterval = .zero })
        defer { h.stop() }
        func status(_ id: String) async {
            await h.transport.emit(.message(.init(type: "agent:status", payload: .object(["id": .string(id), "status": .string("running")]))))
        }
        let before = await Self.passes(h), reads = await h.transport.agentsReadOrder.count
        await h.transport.failAgents(Self.failure, forProject: "p2")
        await h.transport.setAgentsDelay(.milliseconds(500), forProject: "p2")
        await status("a2")
        try await h.waitUntil { await h.transport.agentsReadOrder.count > reads }
        await status("a3")
        try await h.waitUntil { await Self.passes(h) == before + 1 }
        #expect(h.host?.connection == .connected)
    }

    @Test func keptRowsKeepTheirSnapshotMetadataAndUnknownProjectsStayUnlisted() throws {
        var read = CompanionLiveService.AgentsRead()
        read.agents = ["p1": .array([])]
        read.missing = ["gone"]
        read.failed = ["p2", "new"]
        let last = AnnexJSON.object([
            "agents": .object(["p1": Self.rows("a1", name: "One"), "p2": Self.rows("a2", name: "Two"), "gone": Self.rows("g", name: "Gone")]),
            "agentsMeta": .object(["a1": .object(["executionMode": .string("pty")]), "a2": .object(["executionMode": .string("chat")])]),
        ])
        let projects = ["p1", "p2", "gone", "new"].map { AnnexJSON.object(["id": .string($0)]) }
        let catalog = CompanionLiveService.catalog(projects: .array(projects), read: read, keeping: last, quickAgents: nil)
        #expect(catalog == .object([
            "projects": .array([projects[0], projects[1], projects[3]]),
            "agents": .object(["p1": .array([]), "p2": Self.rows("a2", name: "Two")]),
            "agentsMeta": .object(["a2": .object(["executionMode": .string("chat")])]),
            "quickAgents": .object([:]),
        ]))
    }

    // MARK: No catalog yet

    @Test(arguments: [false, true]) func aFailureBeforeAnyCatalogLoadedMarksTheHostFailedAndRetries(oneProject: Bool) async throws {
        let clock = AnnexManualClock()
        let h = try await Self.start(clock, waitForConnection: false) {
            if oneProject { await $0.failAgents(Self.failure, forProject: "p2") } else { await $0.failProjects(Self.failure) }
        }
        defer { h.stop() }
        try await h.waitUntil { if case .failed = h.host?.connection { true } else { false } }
        #expect(h.host?.hasLoadedCatalog == false && h.host?.catalogRefreshFailed == true)
        #expect(!h.store.canOperate(h.target))

        await h.transport.failProjects(nil)
        await h.transport.failAgents(nil, forProject: "p2")
        await clock.waitForSleeper(due: .seconds(1))
        clock.advance(by: .seconds(1))
        try await h.waitUntil { h.host?.connection == .connected }
        #expect(Self.names(h).count == 3 && clock.sleeperCount == 0)
    }

    // MARK: Cancelling the retry

    enum Ending: CaseIterable { case disconnected, reconnecting, suspended, reconnected, forgotten }
    @Test(arguments: Ending.allCases) func losingTheConnectionCancelsTheRetry(_ ending: Ending) async throws {
        let clock = AnnexManualClock()
        let h = try await Self.start(clock)
        defer { h.stop() }
        try await Self.failRefresh(h, clock)
        // A user's reconnect starts its own refresh, so let that one succeed; the others start none.
        if ending == .reconnected { await h.transport.failProjects(nil) }
        switch ending {
        case .disconnected: await h.transport.emit(.connection(.disconnected))
        case .reconnecting: await h.transport.emit(.connection(.reconnecting(attempt: 1, delaySeconds: 1)))
        case .suspended: await h.service.suspend()
        case .reconnected: await h.service.reconnect(hostID: H.hostID)
        case .forgotten: h.service.remove(hostID: H.hostID)
        }
        try await h.waitUntil { clock.sleeperCount == 0 && (ending == .forgotten ? h.host == nil : h.host?.catalogRefreshFailed == false) }
        if ending == .reconnected { try await h.waitUntil { h.host?.connection == .connected } }
        let before = await Self.passes(h)
        clock.advance(by: .seconds(60))
        try await Task.sleep(for: .milliseconds(50))
        #expect(await Self.passes(h) == before, "a cancelled retry still read the catalog")
        #expect(clock.sleeperCount == 0)
    }

    @Test(arguments: [false, true]) func aSuccessfulPassCancelsTheRetry(bySnapshot: Bool) async throws {
        let clock = AnnexManualClock()
        let h = try await Self.start(clock)
        defer { h.stop() }
        try await Self.failRefresh(h, clock)
        if bySnapshot {
            await h.transport.emit(h.snapshotEvent([:]))
        } else {
            await h.transport.failProjects(nil)
            await Self.refresh(h)
        }
        try await h.waitUntil { h.host?.catalogRefreshFailed == false && clock.sleeperCount == 0 }
        #expect(h.host?.connection == .connected)
        let before = await Self.passes(h)
        clock.advance(by: .seconds(60))
        try await Task.sleep(for: .milliseconds(50))
        #expect(await Self.passes(h) == before)
    }
}
