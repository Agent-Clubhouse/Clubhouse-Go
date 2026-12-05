import Foundation
import Testing
@testable import CompanionDomain
@testable import ClubhouseTransport

@Suite struct CompanionRemoteWorkflowDecodingTests {
    private let epoch = "00000000-0000-4000-8000-000000000001"
    private func replacing(_ value: AnnexJSON, key: String, with replacement: AnnexJSON) throws -> AnnexJSON {
        guard case .object(var fields) = value else { throw AnnexTransportError.malformedResponse }
        fields[key] = replacement; return .object(fields)
    }
    private func body(_ file: String, _ exchange: String) throws -> AnnexJSON {
        try #require(try ContractFixtures.json(file)[exchange]?["response"]?["body"])
    }

    @Test func handoffRowsKeepNativeStateAndCancellationPendingSeparate() throws {
        let page = try CompanionHandoffPage(json: body("handoffs-v1.json", "list"), agentID: "durable_sleepy", epoch: epoch)
        #expect(page.rows.count == 2)
        #expect(page.rows[0].state == .offered && page.rows[0].cancellationPending)
        #expect(page.rows[1].direction == .incoming && !page.rows[1].cancellationPending)
        #expect(page.rows[0].transfer?.fileCount == 2 && page.rows[0].transfer?.totalBytes == 50)
        #expect(page.review?.secretExceptionCount == 1 && page.review?.limits.totalBytes == 1_073_741_824)
        #expect(page.nextCursor == nil)
    }

    @Test func aHandoffReadCannotBeReboundToAnotherAgentEpochOrMalformedPage() throws {
        let original = try body("handoffs-v1.json", "list")
        for (agent, currentEpoch) in [("other-agent", epoch), ("durable_sleepy", "replacement")] {
            #expect(throws: AnnexTransportError.self) {
                try CompanionHandoffPage(json: original, agentID: agent, epoch: currentEpoch)
            }
        }
        let row = try #require(original["handoffs"].arrayValue.first)
        for rows in [Array(repeating: row, count: 2), Array(repeating: row, count: 51)] {
            #expect(throws: AnnexTransportError.self) {
                try CompanionHandoffPage(json: replacing(original, key: "handoffs", with: .array(rows)), agentID: "durable_sleepy", epoch: epoch)
            }
        }
        #expect(throws: AnnexTransportError.self) {
            try CompanionHandoffPage(json: replacing(original, key: "handoffs", with: .null), agentID: "durable_sleepy", epoch: epoch)
        }
    }

    @Test func handoffTargetsKeepAdvisoryApprovalAndUnavailableChoices() throws {
        let json = try body("handoffs-v1.json", "targets")
        let id = "00000000-0000-4000-8000-900000000001"
        let choices = try CompanionHandoffTargets(json: json, agentID: "durable_sleepy", epoch: epoch, responseID: id)
        #expect(choices.offers[0].available && choices.offers[0].requiresApproval)
        #expect(!choices.offers[1].available && choices.offers[1].reason == "connection_required")
        #expect(choices.agents.map(\.value) == ["durable_sleepy"] && choices.projects.isEmpty)
        #expect(throws: AnnexTransportError.self) {
            try CompanionHandoffTargets(json: json, agentID: "durable_sleepy", epoch: epoch,
                responseID: "00000000-0000-4000-8000-900000000002")
        }
    }

    @Test func aCompletedToolReceiptCanStillBeAnAskOrAPendingCancellation() throws {
        let offer = try ContractFixtures.json("commands/handoff.offer.json")["cases"].arrayValue
        let ask = try CompanionHandoffToolResult(json: #require(offer[1]["response"]?["body"]?["result"]))
        #expect(ask.isError && ask.messages.joined().contains("needs_approval"))
        let cancel = try #require(try ContractFixtures.json("commands/handoff.cancel.json")["cases"].arrayValue.first?["response"]?["body"]?["result"])
        let result = try CompanionHandoffToolResult(json: cancel)
        #expect(!result.isError && result.messages.joined().contains("cancellation_pending"))
    }

    @Test func groupRoleReadsAreBoundToTheGroupAndKeepOwnPermissionsReadOnly() throws {
        let json = try body("group-roles-v1.json", "view")
        let view = try CompanionGroupRolesView(json: json, groupID: "phone_roles")
        #expect(view.own.deliver == .off && view.own.wake == .off && view.own.actions == .off)
        #expect(view.holders.count == 1 && view.holders[0].agentID == "durable_sleepy")
        #expect(view.holders[0].lead == .off && view.holders[0].admin == .off)
        #expect(throws: AnnexTransportError.self) { try CompanionGroupRolesView(json: json, groupID: "other-group") }
        let invalid = try replacing(json, key: "own", with: .object(["deliver": .string("ask"), "wake": .string("off"), "actions": .string("off")]))
        #expect(throws: AnnexTransportError.self) { try CompanionGroupRolesView(json: invalid, groupID: "phone_roles") }
    }

    @Test func groupRoleChangeContainsExactlyTheOriginalReviewedIntent() throws {
        let fixture = try ContractFixtures.json("group-roles-v1.json")
        let expected = try #require(fixture["acknowledgement"]?["request"]?["body"])
        let change = AnnexGroupRoleChange(operation: "00000000-0000-4000-8000-000000000001", groupID: "phone_roles",
            agentID: "durable_sleepy", role: .lead, mode: .ask, revision: String(repeating: "a", count: 64))
        #expect(try change.json == expected)
        let outcome = try CompanionGroupRoleOutcome(json: body("group-roles-v1.json", "outcome"), original: change)
        #expect(outcome.state == .settled && outcome.applied == true && outcome.observed?.lead == .ask)
        #expect(throws: AnnexTransportError.self) {
            try CompanionGroupRoleOutcome(json: body("group-roles-v1.json", "acknowledgement"), original: change)
        }
    }

    @Test func aGroupRoleOutcomeCannotSubstituteItsOperationIntentOrObservedMode() throws {
        let original = AnnexGroupRoleChange(operation: "00000000-0000-4000-8000-000000000001", groupID: "phone_roles",
            agentID: "durable_sleepy", role: .lead, mode: .ask, revision: String(repeating: "a", count: 64))
        let json = try body("group-roles-v1.json", "outcome")
        for (key, value) in [("operation", AnnexJSON.string("00000000-0000-4000-8000-000000000002")),
                             ("change", .object([:])),
                             ("observed", .object(["lead": .string("allow"), "admin": .string("off"), "revision": .string("native-v2")]))] {
            #expect(throws: AnnexTransportError.self) {
                try CompanionGroupRoleOutcome(json: replacing(json, key: key, with: value), original: original)
            }
        }
        let stale = AnnexGroupRoleChange(operation: "00000000-0000-4000-8000-000000000002", groupID: "phone_roles",
            agentID: "durable_sleepy", role: .lead, mode: .allow, revision: String(repeating: "a", count: 64))
        let refused = try CompanionGroupRoleOutcome(json: body("group-roles-v1.json", "staleOutcome"), original: stale)
        #expect(refused.applied == false && refused.error == "group_roles_stale")
    }
}


extension CompanionRemoteWorkflowDecodingTests {
    @Test func roleRevisionsUseTheDeclaredRawHexHandle() throws {
        for revision in ["sha256:" + String(repeating: "a", count: 64), String(repeating: "A", count: 64), "short"] {
            let change = AnnexGroupRoleChange(operation: "00000000-0000-4000-8000-000000000001", groupID: "phone_roles",
                agentID: "durable_sleepy", role: .lead, mode: .ask, revision: revision)
            #expect(throws: AnnexTransportError.self) { try change.json }
            let invalid = try replacing(body("group-roles-v1.json", "view"), key: "revision", with: .string(revision))
            #expect(throws: AnnexTransportError.self) { try CompanionGroupRolesView(json: invalid, groupID: "phone_roles") }
        }
    }
}
