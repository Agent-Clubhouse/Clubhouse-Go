import Foundation
import Testing
@testable import CompanionDomain
@testable import ClubhouseTransport

@Suite struct HelperBudgetRulesTests {
    private func fixture() throws -> AnnexJSON { try ContractFixtures.body("helper-routing.json", "bare") }
    @Test func currentDesktopFieldsPreserveReportedAndUnknownValues() throws {
        let page = try CompanionHelperRouting(json: fixture())
        let budget = try #require(page.autoBudget)
        #expect(budget.policy == nil && !budget.invalid && budget.editable)
        #expect(page.autoRules?.rules.isEmpty == true)
        #expect(page.providers["claude-code"]?.enabled == true)
        #expect(page.providers["claude-code"]?.available == true)
        guard case .object(var raw) = try fixture(), case .object(var providers)? = raw["providers"],
              case .object(var provider)? = providers["claude-code"] else { throw AnnexTransportError.malformedResponse }
        provider.removeValue(forKey: "enabled"); provider.removeValue(forKey: "available"); provider.removeValue(forKey: "autoCandidate")
        providers["claude-code"] = .object(provider); raw["providers"] = .object(providers)
        raw.removeValue(forKey: "autoBudget"); raw.removeValue(forKey: "autoRules")
        let missing = try CompanionHelperRouting(json: .object(raw))
        #expect(missing.autoBudget == nil && missing.autoRules == nil)
        #expect(missing.providers["claude-code"]?.flagSummary == "Enabled: Not reported · Available: Not reported · Auto candidate: Not reported")
    }
    @Test func budgetAndRulesDecodeWithoutInventingValues() throws {
        guard case .object(var raw) = try fixture() else { throw AnnexTransportError.malformedResponse }
        raw["autoBudget"] = .object(["editable": .bool(true), "invalid": .bool(false), "policy": .object([
            "version": .integer(1), "enabled": .bool(true), "reserves": .object(["claude-code": .integer(20), "codex-cli": .integer(35)])])])
        raw["autoRules"] = .object(["editable": .bool(true), "rules": .array([.object([
            "id": .string("rule-1"), "provider": .string("codex-cli"), "startMs": .integer(1800000000000),
            "endMs": .integer(1800003600000), "createdAtMs": .integer(1799990000000), "zone": .string("America/Los_Angeles")])])])
        let page = try CompanionHelperRouting(json: .object(raw))
        #expect(page.autoBudget?.policy?.reserves == ["claude-code": 20, "codex-cli": 35])
        let rule = try #require(page.autoRules?.rules.first)
        #expect(rule.status(at: rule.start.addingTimeInterval(-1)) == "Scheduled")
        #expect(rule.status(at: rule.start) == "Active")
        #expect(rule.status(at: rule.end) == "Expired")
        #expect(rule.windowDescription(locale: Locale(identifier: "en_US_POSIX")).contains("America/Los_Angeles"))
        #expect(rule.timeZone?.identifier == "America/Los_Angeles")
        raw["autoBudget"] = .object(["editable": .bool(true), "invalid": .bool(true), "policy": .null])
        #expect(try CompanionHelperRouting(json: .object(raw)).autoBudget?.invalid == true)
    }
    @Test func unreadableRulesAndPoliciesAreNotReportedAsEmptyOrDisabled() throws {
        guard case .object(var raw) = try fixture() else { throw AnnexTransportError.malformedResponse }
        raw["autoRules"] = .object(["editable": .bool(false), "rules": .array([.object(["id": .string("broken")])])])
        raw["autoBudget"] = .object(["editable": .bool(true), "invalid": .bool(false), "policy": .object(["enabled": .bool(false)])])
        let page = try CompanionHelperRouting(json: .object(raw))
        #expect(page.autoRules?.unreadableCount == 1)
        #expect(page.autoBudget?.invalid == true && page.autoBudget?.policy == nil)
    }
}

@Suite @MainActor struct HelperBudgetAdmissionTests {
    @Test(arguments: ["no-read", "wrong-revision", "project-scope", "no-auto-mode"])
    func budgetAuthorityCannotBeInferredFromAnotherReadOrScope(_ scenario: String) async throws {
        guard case .object(var raw) = try ContractFixtures.body("helper-routing.json", "bare"),
              case .object(var feature) = try ContractFixtures.body("capabilities.json")["helperRouting"] else {
            throw AnnexTransportError.malformedResponse
        }
        raw["autoBudget"] = .object(["policy": .null, "invalid": .bool(false), "editable": .bool(true)])
        if scenario == "no-auto-mode" { feature["modes"] = .array([.string("preset")]) }
        let page = AnnexJSON.object(raw), capability = AnnexJSON.object(feature)
        var initialRaw = raw
        if scenario == "no-read" {
            // Registration may read helper settings for labels. That is a genuine app read:
            // keep it noneditable, then offer an editable response without reading it.
            initialRaw["autoBudget"] = .object(["policy": .null, "invalid": .bool(false), "editable": .bool(false)])
        }
        let initialPage = AnnexJSON.object(initialRaw)
        let h = try await LiveServiceHarness.start { transport in
            await transport.addCommands(["helperRouting.update"])
            await transport.setFeature("helperRouting", capability)
            await transport.setRead("helperRouting", initialPage)
        }
        defer { h.stop() }
        try await h.waitUntil { h.host?.helperRoutingLabels.isEmpty == false }
        await h.transport.setRead("helperRouting", page)
        if scenario != "no-read" { _ = try await h.service.helperRouting(hostID: LiveServiceHarness.hostID) }
        let policy = AnnexHelperRoutingUpdate.AutoBudgetPolicy(enabled: true, reserves: ["claude-code": 10, "codex-cli": 20])
        let update = AnnexHelperRoutingUpdate(revision: scenario == "wrong-revision" ? "another-reading" : raw["revision"]?.string ?? "",
            scope: scenario == "project-scope" ? "project" : "app", projectId: scenario == "project-scope" ? "project" : nil,
            autoBudgetPolicy: policy)
        await #expect(throws: CompanionServiceError.self) {
            try await h.service.updateHelperRouting(update, hostID: LiveServiceHarness.hostID, clientCommandID: "refused-budget")
        }
        #expect(await h.transport.executed.isEmpty)
    }

    @Test func aBudgetWriteRequiresAnEditableReadAtItsOriginalRevision() async throws {
        for editable in [false, true] {
            guard case .object(var raw) = try ContractFixtures.body("helper-routing.json", "bare") else { throw AnnexTransportError.malformedResponse }
            raw["autoBudget"] = .object(["policy": .null, "invalid": .bool(false), "editable": .bool(editable)])
            let page = AnnexJSON.object(raw)
            let feature = try #require(ContractFixtures.body("capabilities.json")["helperRouting"])
            let h = try await LiveServiceHarness.start { transport in
                await transport.addCommands(["helperRouting.update"])
                await transport.setFeature("helperRouting", feature)
                await transport.setRead("helperRouting", page)
            }
            defer { h.stop() }
            let read = try await h.service.helperRouting(hostID: LiveServiceHarness.hostID)
            let policy = AnnexHelperRoutingUpdate.AutoBudgetPolicy(enabled: true, reserves: ["claude-code": 10, "codex-cli": 20])
            if editable {
                await h.transport.enqueue(.completed(page))
                _ = try await h.service.updateHelperRouting(.init(revision: read.revision, autoBudgetPolicy: policy), hostID: LiveServiceHarness.hostID, clientCommandID: "budget")
                #expect(await h.transport.executed.count == 1)
            } else {
                await #expect(throws: CompanionServiceError.self) {
                    try await h.service.updateHelperRouting(.init(revision: read.revision, autoBudgetPolicy: policy), hostID: LiveServiceHarness.hostID, clientCommandID: "budget")
                }
                #expect(await h.transport.executed.isEmpty)
            }
        }
    }
}
