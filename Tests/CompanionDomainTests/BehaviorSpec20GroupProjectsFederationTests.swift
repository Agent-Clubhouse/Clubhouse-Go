import Foundation
import Testing
import AnnexTestSupport
@testable import ClubhouseTransport
@testable import CompanionDomain

/// Wave 1 binding for Domain 20 (`group-project-board-and-authority.feature`,
/// `group-project-membership-and-identity.feature`, `federated-dispatchers.feature`).
/// Fixture: `specs/fixtures/group-projects-and-federation.json` (verbatim from Desktop `origin/main`).
///
/// Desktop owns `@Name` mention ambiguity warnings, offline group board post queues/policy,
/// and federated Dispatcher controller publications. Go enforces machine-qualified agent addresses,
/// native-host-only group role authority, revision-bound role updates, group creation confirmation,
/// and pairing-stamp isolation on network membership/removals.
@Suite @MainActor struct BehaviorSpec20GroupProjectsFederationTests {
    private static let fixtureName = "group-projects-and-federation.json"
    private let group = CompanionGroupTarget(hostID: LiveServiceHarness.hostID, groupID: "grp-20")

    private func rolesView(revision: String) -> AnnexJSON {
        .object([
            "version": .integer(1),
            "capability": .string("human-group-roles-v1"),
            "revision": .string(revision),
            "groupProjectId": .string(group.groupID),
            "own": .object(["deliver": .string("allow"), "wake": .string("off"), "actions": .string("off")]),
            "holders": .array([
                .object(["agentId": .string("alex"), "lead": .string("off"), "admin": .string("off")])
            ])
        ])
    }

    private func roleOutcome(change: AnnexGroupRoleChange, revision: String) throws -> AnnexJSON {
        .object([
            "version": .integer(1),
            "operation": .string(change.operation),
            "change": try change.json,
            "state": .string("settled"),
            "applied": .bool(true),
            "observed": .object(["lead": .string(change.mode.rawValue), "admin": .string("off"), "revision": .string(revision)])
        ])
    }

    private func groupSnapshot(_ h: LiveServiceHarness, role: String) -> AnnexTransportEvent {
        let hostMachine: AnnexJSON = role == "host" ? .null : .string("bb:bb:bb:bb:bb:bb:bb:bb:bb:bb:bb:bb:bb:bb:bb:bb")
        return h.snapshotEvent([
            "groupProjects": .array([
                .object([
                    "id": .string(group.groupID),
                    "name": .string("Release"),
                    "host": .object(["machine": hostMachine]),
                    "scope": .object(["level": .string("app"), "reach": .string("network")]),
                    "network": .object(["role": .string(role), "state": .string("online")])
                ])
            ]),
            "agents": .object([
                "project": .array([
                    .object(["id": .string("alex"), "name": .string("Alex"), "status": .string("sleeping")])
                ])
            ])
        ])
    }

    @Test func machineQualifiedAgentAddressesDistinguishSameNamedMembers() throws {
        let fixture = try BehaviorSpecFixtures.json(Self.fixtureName)
        let mention = try #require(BehaviorSpecFixtures.array(fixture["mentions"])?.first)
        let inputs = try #require(mention["inputs"])
        let expected = try #require(mention["expected"])

        let deskHost = try #require(inputs["host"]?.string)
        let plainRecipients = try #require(BehaviorSpecFixtures.stringArray(expected["plainRecipients"]))
        let qualifiedRecipients = try #require(BehaviorSpecFixtures.stringArray(expected["qualifiedRecipients"]))
        try #require(plainRecipients.count == 2)
        try #require(qualifiedRecipients.count == 1)

        let localAlex = AnnexAgentAddress(parsing: plainRecipients[0])
        let studioAlex = AnnexAgentAddress(parsing: qualifiedRecipients[0])

        #expect(localAlex.agentID == "alex")
        #expect(localAlex.machine == nil)
        #expect(localAlex.isElsewhere(than: deskHost) == false)

        #expect(studioAlex.agentID == "alex")
        #expect(studioAlex.machine == "bb:bb:bb:bb:bb:bb:bb:bb:bb:bb:bb:bb:bb:bb:bb:bb")
        #expect(studioAlex.isElsewhere(than: deskHost) == true)
        #expect(studioAlex.formatted == qualifiedRecipients[0])
        #expect(localAlex != studioAlex)
        // Note: `@Alex` display-name ambiguity warnings (`ambiguousNames`) are resolved on the Desktop host.
    }

    @Test func liveServiceBlocksReplicaAndStaleRevisionGroupRoleChanges() async throws {
        // Offline board post queuing/refusal (`boardPosts`) is Desktop-host-enforced.
        let revisionA = String(repeating: "a", count: 64)
        let revisionB = String(repeating: "b", count: 64)
        let caps = try ContractFixtures.body("capabilities.json")

        let h = try await LiveServiceHarness.start { transport in
            await transport.setCapability("groupRoles", caps["groupRoles"] ?? .null)
            await transport.setRead("groupRoles", rolesView(revision: revisionA))
        }
        defer { h.stop() }

        // 1. Replica host cannot read roles or submit role changes (CompanionLiveService.requireGroupRoles).
        await h.transport.emit(groupSnapshot(h, role: "replica"))
        try await h.waitUntil { h.host?.groupProjects?.first?.isNativeHost == false }
        do {
            _ = try await h.service.groupRoles(for: group)
            Issue.record("Expected unavailable error for replica groupRoles read")
        } catch CompanionServiceError.unavailable(let message) {
            #expect(message == "Choose a group hosted on this paired computer and reload its roles.")
        }
        #expect(await h.transport.readRoutes.filter { $0.name == "groupRoles" }.isEmpty)

        // 2. Native owner accepts reading current roles.
        await h.transport.emit(groupSnapshot(h, role: "host"))
        try await h.waitUntil { h.host?.groupProjects?.first?.isNativeHost == true }
        let readA = try await h.service.groupRoles(for: group)
        #expect(readA.view.revision == revisionA)

        // 3. Stale revision mismatch against the live proof witness is rejected before any POST.
        let staleChange = AnnexGroupRoleChange(
            operation: "00000000-0000-4000-8000-000000000021",
            groupID: group.groupID,
            agentID: "alex",
            role: .lead,
            mode: .allow,
            revision: revisionB
        )
        do {
            _ = try await h.service.changeGroupRole(staleChange, using: readA)
            Issue.record("Expected rejected error for stale revision")
        } catch CompanionServiceError.rejected(let message) {
            #expect(message == "Reload the current group roles before saving a change.")
        }
        #expect(await h.transport.groupRolePosts.isEmpty)

        // 4. Refreshing roles supersedes the earlier read so `readA` can no longer authorize a write.
        await h.transport.setRead("groupRoles", rolesView(revision: revisionB))
        let readB = try await h.service.groupRoles(for: group)
        let expiredReadChange = AnnexGroupRoleChange(
            operation: "00000000-0000-4000-8000-000000000022",
            groupID: group.groupID,
            agentID: "alex",
            role: .lead,
            mode: .allow,
            revision: revisionA
        )
        do {
            _ = try await h.service.changeGroupRole(expiredReadChange, using: readA)
            Issue.record("Expected rejected error for superseded role read")
        } catch CompanionServiceError.rejected(let message) {
            #expect(message == "Reload the current group roles before saving a change.")
        }
        #expect(await h.transport.groupRolePosts.isEmpty)

        // 5. Demoting the host to replica also invalidates the previously loaded native read.
        await h.transport.emit(groupSnapshot(h, role: "replica"))
        try await h.waitUntil { h.host?.groupProjects?.first?.isNativeHost == false }
        let replicaChange = AnnexGroupRoleChange(
            operation: "00000000-0000-4000-8000-000000000023",
            groupID: group.groupID,
            agentID: "alex",
            role: .lead,
            mode: .allow,
            revision: revisionB
        )
        do {
            _ = try await h.service.changeGroupRole(replicaChange, using: readB)
            Issue.record("Expected unavailable error after demotion to replica")
        } catch CompanionServiceError.unavailable(let message) {
            #expect(message == "Choose a group hosted on this paired computer and reload its roles.")
        }
        #expect(await h.transport.groupRolePosts.isEmpty)

        // 6. On the native owner with a matching revision witness, the role change submits and settles.
        await h.transport.emit(groupSnapshot(h, role: "host"))
        try await h.waitUntil { h.host?.groupProjects?.first?.isNativeHost == true }
        let freshRead = try await h.service.groupRoles(for: group)
        let validChange = AnnexGroupRoleChange(
            operation: "00000000-0000-4000-8000-000000000024",
            groupID: group.groupID,
            agentID: "alex",
            role: .lead,
            mode: .allow,
            revision: freshRead.view.revision
        )
        await h.transport.setRead("groupRoleOutcome", try roleOutcome(change: validChange, revision: String(repeating: "c", count: 64)))
        let result = try await h.service.changeGroupRole(validChange, using: freshRead)
        #expect(result.outcome.state == .settled)
        #expect(result.outcome.applied == true)
        #expect(await h.transport.groupRolePosts.count == 1)

        // Group creation confirmation decoding matches the submitted scope.
        let create = AnnexGroupCreate(name: "Release", projectID: "proj-1", reach: .network)
        let created = try CompanionGroupCreateResult(
            json: .object([
                "version": .integer(1),
                "groupProjectId": .string("grp-new"),
                "name": .string("Release"),
                "scope": .object(["level": .string("project"), "projectId": .string("proj-1"), "reach": .string("network")])
            ]),
            original: create
        )
        #expect(created.groupID == "grp-new")
        #expect(created.name == "Release")
    }

    @Test func retiredPairingStampCannotStayActiveAfterRejoin() throws {
        let fixture = try BehaviorSpecFixtures.json(Self.fixtureName)
        let publication = try #require(BehaviorSpecFixtures.array(fixture["publications"])?.first)
        // Controller publication epoch refusal (`outdatedRefusal`) and learned controller count are Desktop-host-enforced.
        let oldID = try #require(publication["inputs"]?["oldSenderPairing"]?.string)
        let newID = try #require(publication["inputs"]?["currentSenderPairing"]?.string)

        let retirement = AnnexNetworkRemoval(
            fingerprint: "bb:bb:bb:bb:bb:bb:bb:bb:bb:bb:bb:bb:bb:bb:bb:bb",
            removedAt: "2026-01-05T10:00:00.000Z",
            pairingId: oldID,
            joinedAt: "2026-01-05T09:00:00.000Z"
        )
        #expect(retirement.ends(pairingID: oldID, joinedAt: "2026-01-05T09:00:00.000Z") == true)
        #expect(retirement.ends(pairingID: newID, joinedAt: "2026-01-05T10:05:00.000Z") == false)
    }
}
