import Foundation
import Testing
import AnnexTestSupport
@testable import ClubhouseTransport
@testable import CompanionDomain

/// Wave 1 binding for Domain 20 (`group-project-board-and-authority.feature`,
/// `group-project-membership-and-identity.feature`, `federated-dispatchers.feature`).
/// Fixture: `specs/fixtures/group-projects-and-federation.json` (verbatim from Desktop `origin/main`).
///
/// Desktop owns `@Name` mention ambiguity resolution, offline group board post queues/policy,
/// and federated Dispatcher controller publications. Go enforces machine-qualified agent addresses,
/// native-host-only group role authority, revision-bound role updates, group creation confirmation,
/// and pairing-stamp isolation on network membership/removals.
@Suite struct BehaviorSpec20GroupProjectsFederationTests {
    private static let fixtureName = "group-projects-and-federation.json"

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

        // Plain display-name ambiguity warnings (`ambiguousNames`) are resolved on the Desktop host.
        #expect(BehaviorSpecFixtures.stringArray(expected["ambiguousNames"]) == ["Alex"])
    }

    @Test func groupProjectNativeHostAuthorityBlocksReplicasAndValidatesRoles() throws {
        let fixture = try BehaviorSpecFixtures.json(Self.fixtureName)
        // Offline board post queuing/refusal is Desktop-host-enforced; verify fixture structure
        // alongside Go's native-host authority gating on group projects.
        let boardPosts = try #require(BehaviorSpecFixtures.array(fixture["boardPosts"]))
        #expect(boardPosts.count == 2)
        #expect(boardPosts[0]["expected"]?["afterReconnect"]?.string == "applied")
        #expect(boardPosts[1]["expected"]?["afterReconnect"]?.string == "refused")

        let ownerHostID = "aa:aa:aa:aa:aa:aa:aa:aa:aa:aa:aa:aa:aa:aa:aa:aa"
        let native = try CompanionGroupProject(
            json: .object([
                "id": .string("grp-1"),
                "name": .string("Release"),
                "host": .object(["machine": .null]),
                "scope": .object(["level": .string("app"), "reach": .string("network")]),
                "network": .object(["role": .string("host"), "state": .string("online")])
            ]),
            hostID: ownerHostID
        )
        let replica = try CompanionGroupProject(
            json: .object([
                "id": .string("grp-1"),
                "name": .string("Release"),
                "host": .object(["machine": .string("bb:bb:bb:bb:bb:bb:bb:bb:bb:bb:bb:bb:bb:bb:bb:bb")]),
                "scope": .object(["level": .string("app"), "reach": .string("network")]),
                "network": .object(["role": .string("replica"), "state": .string("online")])
            ]),
            hostID: ownerHostID
        )
        #expect(native.isNativeHost == true)
        #expect(replica.isNativeHost == false)

        let revision = String(repeating: "a", count: 64)
        let change = AnnexGroupRoleChange(
            operation: "00000000-0000-4000-8000-000000000020",
            groupID: "grp-1",
            agentID: "alex",
            role: .lead,
            mode: .allow,
            revision: revision
        )
        let outcome = try CompanionGroupRoleOutcome(
            json: .object([
                "version": .integer(1),
                "operation": .string(change.operation),
                "change": try change.json,
                "state": .string("settled"),
                "applied": .bool(true),
                "observed": .object(["lead": .string("allow"), "admin": .string("off"), "revision": .string(revision)])
            ]),
            original: change
        )
        #expect(outcome.state == .settled)
        #expect(outcome.applied == true)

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
        // Controller publication epoch refusal (`Federation controller epoch mismatch.`) is Desktop-host-enforced.
        #expect(publication["expected"]?["outdatedRefusal"]?.string == "Federation controller epoch mismatch.")
        #expect(publication["expected"]?["learnedControllers"]?.integer == 1)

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
