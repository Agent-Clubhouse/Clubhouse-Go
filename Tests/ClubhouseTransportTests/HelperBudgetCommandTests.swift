import Foundation
import Testing
@testable import ClubhouseTransport

@Suite struct HelperBudgetCommandTests {
    @Test func budgetOnlyWritesOnExplicitChangeWithRevisionAndNeverIncludesRuleWrites() throws {
        let policy = AnnexHelperRoutingUpdate.AutoBudgetPolicy(enabled: true, reserves: ["claude-code": 20, "codex-cli": 35])
        func wire(_ update: AnnexHelperRoutingUpdate) throws -> AnnexJSON {
            try JSONDecoder().decode(AnnexJSON.self, from: AnnexCommand(epoch: "epoch", kind: .updateHelperRouting(update)).encoded())
        }
        let unchanged = try wire(.init(revision: "current", copilotAuto: false))
        #expect(unchanged["autoBudgetPolicy"] == nil && unchanged["autoRule"] == nil)
        let changed = try wire(.init(revision: "current", autoBudgetPolicy: policy))
        #expect(changed["revision"] == .string("current"))
        #expect(changed["autoBudgetPolicy"]?["reserves"]?["claude-code"] == .integer(20))
        #expect(changed["autoBudgetPolicy"]?["version"] == .integer(1) && changed["autoRule"] == nil)
        for reserves in [["claude-code": -1, "codex-cli": 10], ["claude-code": 101, "codex-cli": 10], ["claude-code": 10], ["claude-code": 10, "codex-cli": 10, "extra": 10]] {
            #expect(throws: AnnexTransportError.malformedResponse) {
                try wire(.init(revision: "current", autoBudgetPolicy: .init(enabled: true, reserves: reserves)))
            }
        }
    }
}
