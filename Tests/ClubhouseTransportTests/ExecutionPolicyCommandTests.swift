import Foundation
import Testing
@testable import ClubhouseTransport

@Suite struct ExecutionPolicyCommandTests {
    @Test func clearingAnAxisMatchesTheCurrentDesktopContract() throws {
        let expected = try #require(try AnnexContract.json("execution-policy-v1.json")["clear"]?["request"]?["body"])
        let command = AnnexCommand(commandID: try #require(expected["commandId"]?.string), epoch: try #require(expected["epoch"]?.string),
            kind: .update(.init(agentID: "durable_policy_fixture", name: "phone-policy-name", access: "full_access",
                approvalPolicy: .clear, expectedState: String(repeating: "0", count: 47) + "1")))
        let encoded = try JSONDecoder().decode(AnnexJSON.self, from: command.encoded())
        #expect(encoded == expected)
        #expect(encoded["sandbox"] == nil, "Clearing Approval policy leaves Sandbox alone")
    }

    @Test func bothAxesKeepTheirSeparateValuesAndReadHandle() throws {
        let state = String(repeating: "a", count: 48)
        let command = AnnexCommand(epoch: "e", kind: .update(.init(agentID: "agent", access: "auto",
            sandbox: .set("read-only"), approvalPolicy: .set("never"), expectedState: state)))
        let encoded = try JSONDecoder().decode(AnnexJSON.self, from: command.encoded())
        #expect(encoded["sandbox"] == .string("read-only"))
        #expect(encoded["approvalPolicy"] == .string("never"))
        #expect(encoded["expectedState"] == .string(state) && encoded["access"] == .string("auto"))
    }

    @Test func policyAxesNeedValidReadEvidenceAndKnownValues() throws {
        for update in [
            AnnexAgentUpdate(agentID: "agent", sandbox: .set("read-only")),
            AnnexAgentUpdate(agentID: "agent", sandbox: .clear, expectedState: "not-a-handle"),
            AnnexAgentUpdate(agentID: "agent", sandbox: .set("bypass"), expectedState: String(repeating: "0", count: 48)),
            AnnexAgentUpdate(agentID: "agent", approvalPolicy: .set("sometimes"), expectedState: String(repeating: "0", count: 48))
        ] {
            #expect(throws: AnnexTransportError.malformedResponse) { try AnnexCommand(epoch: "e", kind: .update(update)).encoded() }
        }
    }
}
