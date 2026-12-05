import Foundation
import Testing
@testable import CompanionDomain
@testable import ClubhouseTransport

@Suite @MainActor struct CompanionGroupRoleServiceTests {
    private var group: CompanionGroupTarget { .init(hostID: LiveServiceHarness.hostID, groupID: "phone_roles") }
    private func view() throws -> AnnexJSON { try #require(try ContractFixtures.json("group-roles-v1.json")["view"]?["response"]?["body"]) }
    private func outcome(pending: Bool = false) throws -> AnnexJSON {
        let value = try #require(try ContractFixtures.json("group-roles-v1.json")["outcome"]?["response"]?["body"])
        guard pending, case .object(var fields) = value else { return value }
        fields["state"] = .string("pending"); fields["applied"] = .null; fields["observed"] = nil
        return .object(fields)
    }
    private func groupRow(replica: Bool = false) -> AnnexJSON {
        .object(["id": .string("phone_roles"), "name": .string("Phone roles"), "host": .object(["machine": .null]),
            "scope": .object(["level": .string("app"), "reach": .string("local")]),
            "network": .object(["role": .string(replica ? "replica" : "host"), "state": .string("online")])])
    }
    private func snapshot(_ h: LiveServiceHarness, replica: Bool = false) -> AnnexTransportEvent {
        h.snapshotEvent(["groupProjects": .array([groupRow(replica: replica)]), "agents": .object(["project": .array([
            .object(["id": .string("durable_sleepy"), "name": .string("Sleepy"), "status": .string("sleeping")])
        ])])])
    }
    private func harness(pending: Bool = false) async throws -> LiveServiceHarness {
        let caps = try ContractFixtures.body("capabilities.json")
        let read = try view(), result = try outcome(pending: pending)
        let h = try await LiveServiceHarness.start { transport in
            await transport.setCapability("groupRoles", caps["groupRoles"] ?? .null)
            await transport.setRead("groupRoles", read)
            await transport.setRead("groupRoleOutcome", result)
        }
        await h.transport.emit(snapshot(h))
        try await h.waitUntil { h.host?.groupProjects?.first?.id == "phone_roles" }
        return h
    }
    private func change(_ read: CompanionGroupRoleRead, operation: String = "00000000-0000-4000-8000-000000000001", mode: AnnexGroupRoleChange.Mode = .ask) -> AnnexGroupRoleChange {
        .init(operation: operation, groupID: read.target.groupID, agentID: "durable_sleepy", role: .lead, mode: mode, revision: read.view.revision)
    }

    @Test func openingAndRefreshingRolesCannotWriteOrAnswerAGrant() async throws {
        let h = try await harness(); defer { h.stop() }
        _ = try await h.service.groupRoles(for: group)
        _ = try await h.service.groupRoles(for: group)
        #expect(await h.transport.groupRolePosts.isEmpty)
        #expect(await h.transport.executed.isEmpty)
    }

    @Test func aLostRoleReplyUsesOnlyTheOriginalOutcomeAndFreshView() async throws {
        let h = try await harness(); defer { h.stop() }
        let read = try await h.service.groupRoles(for: group), intent = change(read)
        await h.transport.failNextGroupRolePost(.commandOutcomeUnknown(commandID: intent.operation))
        let result = try await h.service.changeGroupRole(intent, using: read)
        #expect(result.outcome.applied == true && result.outcome.observed?.lead == .ask)
        #expect(result.current?.target == group)
        _ = try await h.service.checkGroupRole(group, operation: intent.operation)
        let posts = await h.transport.groupRolePosts
        #expect(posts.count == 1 && posts[0].change == intent && posts[0].epoch == h.host?.controlEpoch)
        #expect(await h.transport.executed.isEmpty, "Saving Ask never answers a grant request")
    }

    @Test func aPendingRoleAcknowledgementCannotAuthorizeAnotherSave() async throws {
        let h = try await harness(pending: true); defer { h.stop() }
        let read = try await h.service.groupRoles(for: group), intent = change(read)
        let pending = try await h.service.changeGroupRole(intent, using: read)
        #expect(pending.outcome.state == .pending && pending.outcome.applied == nil && pending.current == nil)
        let refreshed = try await h.service.groupRoles(for: group)
        await #expect(throws: CompanionServiceError.self) {
            try await h.service.changeGroupRole(change(refreshed, operation: "00000000-0000-4000-8000-000000000002"), using: refreshed)
        }
        #expect(await h.transport.groupRolePosts.count == 1)
        await h.transport.setRead("groupRoleOutcome", try outcome())
        #expect(try await h.service.checkGroupRole(group, operation: intent.operation).outcome.applied == true)
        #expect(await h.transport.groupRolePosts.count == 1)
    }

    @Test func aFailedReloadRetiresAnEarlierRoleRead() async throws {
        let h = try await harness(); defer { h.stop() }
        let original = try await h.service.groupRoles(for: group)
        await h.transport.setRead("groupRoles", .object([:]))
        await #expect(throws: CompanionServiceError.self) { try await h.service.groupRoles(for: group) }
        await #expect(throws: CompanionServiceError.self) { try await h.service.changeGroupRole(change(original), using: original) }
        #expect(await h.transport.groupRolePosts.isEmpty)
    }

    @Test func aSupersededRoleReadCannotRestoreAuthorityAfterANewerFailure() async throws {
        let h = try await harness(); defer { h.stop() }
        let original = try await h.service.groupRoles(for: group)
        await h.transport.holdNextRead("groupRoles", returning: try view())
        let older = Task { try await h.service.groupRoles(for: group) }
        try await h.waitUntil { await h.transport.isReadPaused("groupRoles") }
        await #expect(throws: CompanionServiceError.self) { try await h.service.changeGroupRole(change(original), using: original) }
        await h.transport.setRead("groupRoles", .object([:]))
        await #expect(throws: CompanionServiceError.self) { try await h.service.groupRoles(for: group) }
        await h.transport.resumeRead("groupRoles")
        await #expect(throws: CompanionServiceError.self) { try await older.value }
        #expect(await h.transport.groupRolePosts.isEmpty)
    }

    @Test func aRoleOutcomeNeverTransfersToANewEpoch() async throws {
        let h = try await harness(pending: true); defer { h.stop() }
        let read = try await h.service.groupRoles(for: group), intent = change(read)
        _ = try await h.service.changeGroupRole(intent, using: read)
        await h.transport.setEpoch("restarted")
        try await h.refreshCatalog()
        let before = await h.transport.readRoutes.filter { $0.name == "groupRoleOutcome" }.count
        await #expect(throws: CompanionServiceError.self) { try await h.service.checkGroupRole(group, operation: intent.operation) }
        #expect(await h.transport.readRoutes.filter { $0.name == "groupRoleOutcome" }.count == before)
        #expect(await h.transport.groupRolePosts.count == 1)
    }

    @Test func aReplicaCannotUseAnEarlierNativeRoleRead() async throws {
        let h = try await harness(); defer { h.stop() }
        let original = try await h.service.groupRoles(for: group)
        await h.transport.emit(snapshot(h, replica: true))
        try await h.waitUntil { h.host?.groupProjects?.first?.isNativeHost == false }
        await #expect(throws: CompanionServiceError.self) { try await h.service.changeGroupRole(change(original), using: original) }
        #expect(await h.transport.groupRolePosts.isEmpty)
    }

    @Test func theSameRoleOperationCannotChangeItsIntentOrPostTwice() async throws {
        let h = try await harness(pending: true); defer { h.stop() }
        let read = try await h.service.groupRoles(for: group), intent = change(read)
        _ = try await h.service.changeGroupRole(intent, using: read)
        _ = try await h.service.changeGroupRole(intent, using: read)
        await #expect(throws: CompanionServiceError.self) {
            try await h.service.changeGroupRole(change(read, mode: .allow), using: read)
        }
        #expect(await h.transport.groupRolePosts.count == 1)
    }
    @Test func removingTheDesktopRetiresOriginalRoleRecoveryWithoutAnotherRequest() async throws {
        let h = try await harness(pending: true); defer { h.stop() }
        let read = try await h.service.groupRoles(for: group), intent = change(read)
        _ = try await h.service.changeGroupRole(intent, using: read)
        let before = await h.transport.readRoutes.count
        h.service.remove(hostID: group.hostID)
        await #expect(throws: CompanionServiceError.self) { try await h.service.checkGroupRole(group, operation: intent.operation) }
        #expect(await h.transport.readRoutes.count == before)
        #expect(await h.transport.groupRolePosts.count == 1)
    }

    @Test func anUnreadableGroupCatalogRetiresAnEarlierRoleRead() async throws {
        let h = try await harness(); defer { h.stop() }
        let original = try await h.service.groupRoles(for: group)
        await h.transport.emit(h.snapshotEvent(["groupProjects": .object([:])]))
        try await h.waitUntil { h.host?.groupProjectsError != nil }
        await #expect(throws: CompanionServiceError.self) { try await h.service.changeGroupRole(change(original), using: original) }
        #expect(await h.transport.groupRolePosts.isEmpty)
    }

    @Test func aBusyRoleAdmissionIsARefusalWithoutAnOutcomeLookup() async throws {
        let h = try await harness(); defer { h.stop() }
        let read = try await h.service.groupRoles(for: group), intent = change(read)
        await h.transport.failNextGroupRolePost(.rateLimited(code: "group_roles_busy", retryAfterSeconds: nil))
        let before = await h.transport.readRoutes.count
        #expect(await serviceErrorKind { _ = try await h.service.changeGroupRole(intent, using: read) } == .rejected)
        #expect(await h.transport.readRoutes.count == before)
        #expect(await h.transport.groupRolePosts.count == 1)
    }

    @Test func anOlderOutcomeReadCannotOverwriteANewerConfirmedResult() async throws {
        let h = try await harness(pending: true); defer { h.stop() }
        let read = try await h.service.groupRoles(for: group), intent = change(read)
        _ = try await h.service.changeGroupRole(intent, using: read)
        await h.transport.holdNextRead("groupRoleOutcome", returning: try outcome(pending: true))
        let older = Task { try await h.service.checkGroupRole(group, operation: intent.operation) }
        try await h.waitUntil { await h.transport.isReadPaused("groupRoleOutcome") }
        await h.transport.setRead("groupRoleOutcome", try outcome())
        let confirmed = try await h.service.checkGroupRole(group, operation: intent.operation)
        #expect(confirmed.outcome.applied == true)
        await h.transport.resumeRead("groupRoleOutcome")
        await #expect(throws: CompanionServiceError.self) { try await older.value }
        #expect(await h.transport.groupRolePosts.count == 1)
    }

    @Test func aReplacementTransportNeedsANewGroupSnapshotBeforeRoleReads() async throws {
        let h = try await harness(); defer { h.stop() }
        _ = try await h.service.groupRoles(for: group)
        let replacement = await ScriptedAnnexTransport()
        let caps = try ContractFixtures.body("capabilities.json")
        await replacement.setCapability("groupRoles", caps["groupRoles"] ?? .null)
        await replacement.setRead("groupRoles", try view())
        await h.service.register(.init(host: try LiveServiceHarness.trustedHost(), alias: "Replacement", transport: replacement))
        try await h.waitUntil { h.host?.name == "Replacement" && h.host?.connection == .connected }
        await #expect(throws: CompanionServiceError.self) { try await h.service.groupRoles(for: group) }
        #expect(await replacement.readRoutes.filter { $0.name == "groupRoles" }.isEmpty)
    }

    @Test func aTypedNotSentRoleRefusalRetiresItsReservationWithoutAReceiptRead() async throws {
        let h = try await harness(); defer { h.stop() }
        let read = try await h.store.groupRoles(for: group)
        await h.transport.failNextGroupRolePost(.commandNotSent)
        let before = await h.transport.readRoutes.count
        #expect(await serviceErrorKind { _ = try await h.store.changeGroupRole(.lead, mode: .ask, agentID: "durable_sleepy", using: read) } == .rejected)
        #expect(!h.store.hasPendingRemoteWorkflow(.groupRole(group)))
        #expect(await h.transport.readRoutes.count == before)
        #expect(await h.transport.groupRolePosts.count == 1)
    }

}
