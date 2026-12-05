import Foundation
import Testing
@testable import CompanionDomain
@testable import ClubhouseTransport

@Suite struct ExecutionPolicyContractTests {
    @Test func aFreshSettingsReadCarriesTheIndependentPoliciesAndOriginalEpoch() throws {
        let raw = try #require(ContractFixtures.json("execution-policy-v1.json")["view"]?["response"]?["body"])
        let settings = try CompanionAgentSettings(json: raw)
        let policy = try #require(settings.executionPolicy)
        #expect(policy.epoch == raw["epoch"]?.string)
        #expect(policy.expectedState == String(repeating: "0", count: 47) + "1")
        #expect(policy.provider == "codex-cli" && policy.runtime == "terminal" && policy.cliVersion == nil)
        #expect(policy.sandbox.value == .readOnly && policy.sandbox.editable == .sleeping)
        #expect(policy.approvalPolicy.value == .onRequest && policy.approvalPolicy.editable == .sleeping)
        #expect(settings.access?.value == .fullAccess, "Full Access does not replace the explicit read-only sandbox or on-request policy")
    }

    @Test(arguments: ["missing", "version", "provider", "runtime", "handle", "epoch", "dispatcher", "sandbox", "approvalPolicy"])
    func missingOrUnusableReadEvidenceOffersNoPolicyEdit(damage: String) throws {
        guard case .object(var raw)? = try ContractFixtures.json("execution-policy-v1.json")["view"]?["response"]?["body"],
              case .object(var metadata)? = raw["executionPolicy"],
              case .object(var settings)? = raw["settings"] else { throw AnnexTransportError.malformedResponse }
        switch damage {
        case "missing": raw["executionPolicy"] = nil
        case "version": metadata["version"] = .integer(2)
        case "provider": metadata["provider"] = .string("claude-code")
        case "runtime": metadata["runtime"] = .string("unverified-runtime")
        case "handle": metadata["expectedState"] = .string("not-a-read-handle")
        case "epoch": raw["epoch"] = nil
        case "dispatcher": raw["isDispatcher"] = .bool(true)
        case "sandbox": settings["sandbox"] = .object(["editable": .string("always"), "value": .string("bypass")])
        case "approvalPolicy": settings["approvalPolicy"] = .object(["editable": .string("always"), "value": .string("sometimes")])
        default: break
        }
        if damage != "missing" { raw["executionPolicy"] = .object(metadata) }
        raw["settings"] = .object(settings)
        let decoded = try CompanionAgentSettings(json: .object(raw))
        #expect(decoded.name.value == "brave-otter", "Ordinary settings remain readable")
        #expect(decoded.executionPolicy == nil)
    }

    @Test func anUpdateReceiptCannotReuseTheConsumedReadHandle() throws {
        let fixture = try ContractFixtures.json("execution-policy-v1.json")
        let before = try CompanionAgentSettings(json: try #require(fixture["view"]?["response"]?["body"]))
        let result = try CompanionAgentSettings(json: try #require(fixture["clear"]?["response"]?["body"]?["result"]))
        #expect(result.keepingOptions(of: before).executionPolicy == nil)
    }
}

extension ExecutionPolicyContractTests {
    @Test(arguments: ["nulls", "non-string", "missing-value", "unknown-editability", "missing-editability", "uppercase-handle", "empty-epoch", "missing-sleep-state", "resolved-provider", "cli-version"])
    func policyReadsKeepNullDefaultsButRefuseUnverifiableAxes(damage: String) throws {
        guard case .object(var raw)? = try ContractFixtures.json("execution-policy-v1.json")["view"]?["response"]?["body"],
              case .object(var metadata)? = raw["executionPolicy"], case .object(var settings)? = raw["settings"] else {
            throw AnnexTransportError.malformedResponse
        }
        switch damage {
        case "nulls":
            for key in ["sandbox", "approvalPolicy"] { settings[key] = .object(["value": .null, "editable": .string("always")]) }
        case "non-string": settings["sandbox"] = .object(["value": .integer(1), "editable": .string("always")])
        case "missing-value": settings["approvalPolicy"] = .object(["editable": .string("always")])
        case "unknown-editability": settings["approvalPolicy"] = .object(["value": .null, "editable": .string("future-state")])
        case "missing-editability": settings["sandbox"] = .object(["value": .string("read-only")])
        case "uppercase-handle": metadata["expectedState"] = .string(String(repeating: "A", count: 48))
        case "empty-epoch": raw["epoch"] = .string("")
        case "missing-sleep-state": raw["sleeping"] = nil
        case "resolved-provider": settings["orchestrator"] = .object(["resolved": .string("claude-code")])
        case "cli-version": metadata["cliVersion"] = .string("fixture-version")
        default: break
        }
        raw["settings"] = .object(settings); raw["executionPolicy"] = .object(metadata)
        let decoded = try CompanionAgentSettings(json: .object(raw))
        if damage == "nulls" {
            let policy = try #require(decoded.executionPolicy)
            #expect(policy.sandbox.value == nil && policy.approvalPolicy.value == nil)
            #expect(policy.sandbox.canEdit(sleeping: false) && policy.approvalPolicy.canEdit(sleeping: false))
        } else if damage == "cli-version" {
            #expect(decoded.executionPolicy?.cliVersion == "fixture-version")
        } else { #expect(decoded.executionPolicy == nil) }
    }
}
