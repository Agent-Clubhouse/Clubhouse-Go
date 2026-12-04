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
