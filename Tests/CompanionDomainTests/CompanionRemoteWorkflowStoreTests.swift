import Foundation
import Testing
@testable import CompanionDomain
@testable import ClubhouseTransport

@Suite @MainActor struct CompanionRemoteWorkflowStoreTests {
    private var scope: CompanionRemoteWorkflow { .groupCreate(LiveServiceHarness.hostID) }
    private var request: AnnexGroupCreate { .init(name: "Planning", projectID: "project") }
    private var result: AnnexJSON { .object(["version": .integer(1), "groupProjectId": .string("created"), "name": .string("Planning"), "scope": .object(["level": .string("project"), "projectId": .string("project"), "reach": .string("local")])]) }
    private func harness() async throws -> LiveServiceHarness {
        let caps = try ContractFixtures.body("capabilities.json")
        return try await LiveServiceHarness.start { transport in
            await transport.setCapability("groupCreate", caps["groupCreate"] ?? .null)
            await transport.setCapability("commandReceipts", caps["commandReceipts"] ?? .null)
            await transport.addCommands(["group.create"])
        }
    }

    @Test func aHeldHumanSaveCannotAdmitASecondCreate() async throws {
        let h = try await harness(); defer { h.stop() }
        await h.transport.enqueue(.heldCompleted(result))
        let first = Task { try await h.store.createGroup(request, hostID: LiveServiceHarness.hostID) }
        try await h.waitUntil { await h.transport.executed.count == 1 }
        #expect(h.store.isRemoteWorkflowBusy(scope) && h.store.hasPendingRemoteWorkflow(scope))
        await #expect(throws: CompanionServiceError.self) { try await h.store.createGroup(request, hostID: LiveServiceHarness.hostID) }
        await h.transport.releaseCommand()
        #expect(try await first.value.groupID == "created")
        #expect(!h.store.isRemoteWorkflowBusy(scope) && !h.store.hasPendingRemoteWorkflow(scope))
        #expect(await h.transport.executed.count == 1)
    }

    @Test func aLostReplySurvivesThePresentationsLifetimeAndChecksOnlyTheOriginalID() async throws {
        let h = try await harness(); defer { h.stop() }
        await h.transport.enqueue(.thrown(.commandOutcomeUnknown(commandID: "lost")))
        await #expect(throws: CompanionServiceError.self) { try await h.store.createGroup(request, hostID: LiveServiceHarness.hostID) }
        #expect(h.store.hasPendingRemoteWorkflow(scope) && !h.store.isRemoteWorkflowBusy(scope))
        await h.transport.enqueueRecovery(.completed(result))
        #expect(try await h.store.checkGroupCreate(hostID: LiveServiceHarness.hostID).groupID == "created")
        #expect(!h.store.hasPendingRemoteWorkflow(scope))
        let posted = await h.transport.executed, recovered = await h.transport.recovered
        #expect(posted.count == 1 && recovered.map(\.commandID) == posted.map(\.commandID))
    }

    @Test func anExplicitRefusalReleasesOnlyItsPendingSave() async throws {
        let h = try await harness(); defer { h.stop() }
        await h.transport.enqueue(.rejected(code: "permission_denied", message: "Not allowed"))
        #expect(await serviceErrorKind { _ = try await h.store.createGroup(request, hostID: LiveServiceHarness.hostID) } == .rejected)
        #expect(!h.store.hasPendingRemoteWorkflow(scope))
        await h.transport.enqueue(.completed(result))
        _ = try await h.store.createGroup(request, hostID: LiveServiceHarness.hostID)
        let posted = await h.transport.executed
        #expect(posted.count == 2 && posted[0].commandID != posted[1].commandID)
    }

    @Test func removingTheDesktopClearsItsPresentationRecoveryRecord() async throws {
        let h = try await harness(); defer { h.stop() }
        await h.transport.enqueue(.thrown(.commandOutcomeUnknown(commandID: "lost")))
        await #expect(throws: CompanionServiceError.self) { try await h.store.createGroup(request, hostID: LiveServiceHarness.hostID) }
        h.service.remove(hostID: LiveServiceHarness.hostID)
        try await h.waitUntil { h.store.hosts.isEmpty }
        #expect(!h.store.hasPendingRemoteWorkflow(scope))
        await #expect(throws: CompanionServiceError.self) { try await h.store.checkGroupCreate(hostID: LiveServiceHarness.hostID) }
        #expect(await h.transport.recovered.isEmpty)
    }

    @Test func aNewEpochCannotCheckOrSilentlyReplaceThePreviousCreate() async throws {
        let h = try await harness(); defer { h.stop() }
        await h.transport.enqueue(.thrown(.commandOutcomeUnknown(commandID: "lost")))
        await #expect(throws: CompanionServiceError.self) { try await h.store.createGroup(request, hostID: LiveServiceHarness.hostID) }
        await h.transport.setEpoch("replacement"); try await h.refreshCatalog()
        await #expect(throws: CompanionServiceError.self) { try await h.store.checkGroupCreate(hostID: LiveServiceHarness.hostID) }
        await #expect(throws: CompanionServiceError.self) { try await h.store.createGroup(request, hostID: LiveServiceHarness.hostID) }
        #expect(h.store.hasPendingRemoteWorkflow(scope))
        #expect(await h.transport.executed.count == 1)
        #expect(await h.transport.recovered.isEmpty)
    }

    @Test func shutdownRetiresPresentationRecordsAndAdmitsNoMoreWrites() async throws {
        let h = try await harness(); defer { h.stop() }
        await h.transport.enqueue(.thrown(.commandOutcomeUnknown(commandID: "lost")))
        await #expect(throws: CompanionServiceError.self) { try await h.store.createGroup(request, hostID: LiveServiceHarness.hostID) }
        h.store.shutdown()
        #expect(!h.store.hasPendingRemoteWorkflow(scope))
        await #expect(throws: CompanionServiceError.self) { try await h.store.createGroup(request, hostID: LiveServiceHarness.hostID) }
        #expect(await h.transport.executed.count == 1)
    }
}

extension CompanionRemoteWorkflowStoreTests {
    private var handoffTarget: CompanionTarget { .init(hostID: LiveServiceHarness.hostID, projectID: "project", agentID: "durable_sleepy") }
    private var groupTarget: CompanionGroupTarget { .init(hostID: LiveServiceHarness.hostID, groupID: "phone_roles") }
    private func remoteHarness() async throws -> LiveServiceHarness {
        let caps = try ContractFixtures.body("capabilities.json")
        guard case .object(var list)? = try ContractFixtures.json("handoffs-v1.json")["list"]?["response"]?["body"],
              case .object(var choices)? = try ContractFixtures.json("handoffs-v1.json")["targets"]?["response"]?["body"] else { throw AnnexTransportError.malformedResponse }
        list["epoch"] = .string("epoch"); choices["epoch"] = .string("epoch"); choices["response"] = nil
        let roles = try #require(try ContractFixtures.json("group-roles-v1.json")["view"]?["response"]?["body"])
        let agents: AnnexJSON = .array([.object(["id": .string("durable_sleepy"), "name": .string("Sleepy"), "status": .string("sleeping")])])
        let h = try await LiveServiceHarness.start { transport in
            await transport.setCapability("handoffs", caps["handoffs"] ?? .null)
            await transport.setCapability("groupRoles", caps["groupRoles"] ?? .null)
            await transport.addCommands(["handoff.offer", "handoff.respond", "handoff.cancel"])
            await transport.setRead("handoffs", .object(list)); await transport.setRead("handoffTargets", .object(choices))
            await transport.setRead("groupRoles", roles); await transport.setAgents(agents)
        }
        await h.transport.emit(h.snapshotEvent(["groupProjects": .array([.object(["id": .string("phone_roles"), "name": .string("Roles"), "host": .object(["machine": .null]), "scope": .object(["level": .string("app"), "reach": .string("local")])])]), "agents": .object(["project": agents])]))
        try await h.waitUntil { h.host?.groupProjects?.first?.id == "phone_roles" }
        return h
    }
    private var handoffIntent: AnnexHandoffIntent { .offer(to: "receiver", task: "Continue task", brief: "Remaining checks", mode: .worktree) }
    private var refusal: AnnexJSON { .object(["isError": .bool(true), "content": .array([.object(["type": .string("text"), "text": .string("Waiting for human review")])])]) }

    @Test func handoffPresentationReadsAndAnAskResultNeverAnswerAGrant() async throws {
        let h = try await remoteHarness(); defer { h.stop() }
        let list = try await h.store.handoffs(for: handoffTarget)
        let choices = try await h.store.handoffTargets(for: handoffTarget)
        #expect(list.page.rows[0].cancellationPending)
        #expect(await h.transport.executed.isEmpty)
        await h.transport.enqueue(.completed(refusal))
        let response = try await h.store.performHandoff(handoffIntent, target: handoffTarget, list: nil, choices: choices)
        #expect(response.isError && response.messages == ["Waiting for human review"])
        #expect(!h.store.hasPendingRemoteWorkflow(.handoff(handoffTarget)))
        #expect(await h.transport.executed.map(\.type) == ["handoff.offer"])
        #expect(await h.transport.recovered.isEmpty)
    }

    @Test func aLostHandoffSurvivesNavigationAndChecksOnlyItsOriginalRequest() async throws {
        let h = try await remoteHarness(); defer { h.stop() }
        let choices = try await h.store.handoffTargets(for: handoffTarget)
        await h.transport.enqueue(.thrown(.commandOutcomeUnknown(commandID: "lost")))
        await #expect(throws: CompanionServiceError.self) {
            try await h.store.performHandoff(handoffIntent, target: handoffTarget, list: nil, choices: choices)
        }
        #expect(h.store.pendingRemoteWorkflowScopes(hostID: handoffTarget.hostID) == [.handoff(handoffTarget)])
        await h.transport.enqueueRecovery(.completed(refusal))
        #expect(try await h.store.checkHandoff(handoffTarget).isError)
        #expect(h.store.pendingRemoteWorkflowScopes(hostID: handoffTarget.hostID).isEmpty)
        let posted = await h.transport.executed, recovered = await h.transport.recovered
        #expect(posted.count == 1 && recovered.map(\.commandID) == posted.map(\.commandID))
    }

    @Test func aPendingRoleSaveRetainsItsOriginalOperationUntilAConfirmedCheck() async throws {
        let h = try await remoteHarness(); defer { h.stop() }
        let read = try await h.store.groupRoles(for: groupTarget)
        await h.transport.pauseNextRead("groupRoleOutcome")
        let save = Task { try await h.store.changeGroupRole(.lead, mode: .ask, agentID: "durable_sleepy", using: read) }
        try await h.waitUntil { await h.transport.isReadPaused("groupRoleOutcome") }
        let original = try #require(await h.transport.groupRolePosts.first?.change)
        func outcome(applied: Bool?) throws -> AnnexJSON {
            var fields: [String: AnnexJSON] = ["version": .integer(1), "operation": .string(original.operation), "change": try original.json,
                "state": .string(applied == nil ? "pending" : "settled"), "applied": applied.map(AnnexJSON.bool) ?? .null]
            if applied == true { fields["observed"] = .object(["lead": .string("ask"), "admin": .string("off"), "revision": .string(String(repeating: "a", count: 64))]) }
            return .object(fields)
        }
        await h.transport.setRead("groupRoleOutcome", try outcome(applied: nil)); await h.transport.resumeRead("groupRoleOutcome")
        #expect(try await save.value.outcome.applied == nil)
        #expect(h.store.pendingRemoteWorkflowScopes(hostID: groupTarget.hostID) == [.groupRole(groupTarget)])
        await #expect(throws: CompanionServiceError.self) { try await h.store.changeGroupRole(.admin, mode: .allow, agentID: "durable_sleepy", using: read) }
        await h.transport.setRead("groupRoleOutcome", try outcome(applied: true))
        let checked = try await h.store.checkGroupRole(groupTarget)
        #expect(checked.outcome.applied == true && checked.current != nil)
        #expect(!h.store.hasPendingRemoteWorkflow(.groupRole(groupTarget)))
        #expect(await h.transport.groupRolePosts.count == 1)
        #expect(await h.transport.executed.isEmpty, "A saved Ask mode never answers a grant")
    }

    @Test func shutdownRejectsRemoteReadsInsteadOfRevivingADismissedPresentation() async throws {
        let h = try await remoteHarness(); defer { h.stop() }
        let before = await h.transport.readRoutes.count
        h.store.shutdown()
        await #expect(throws: CompanionServiceError.self) { try await h.store.handoffs(for: handoffTarget) }
        await #expect(throws: CompanionServiceError.self) { try await h.store.handoffTargets(for: handoffTarget) }
        await #expect(throws: CompanionServiceError.self) { try await h.store.groupRoles(for: groupTarget) }
        #expect(await h.transport.readRoutes.count == before)
        #expect(await h.transport.executed.isEmpty)
    }
}
