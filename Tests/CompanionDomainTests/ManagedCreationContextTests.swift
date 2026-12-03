import Foundation
import Testing
@testable import CompanionDomain
@testable import ClubhouseTransport

@Suite struct ManagedCreationContextTests {
    @Test func modelContextChoicesComeFromTheRefreshedDesktop() throws {
        let options = try CompanionCreateOptions(json: ContractFixtures.body("create-options.json"))
        let model = try #require(options.options.orchestrator("claude-code")?.models.first { $0.id == "opus" })
        let context = try #require(model.contextWindow)
        #expect(context.configurable)
        #expect(context.choices.map(\.id) == ["100000", "200000", "300000", "500000", "750000", "1000000"])
        #expect(context.choices.first { $0.id == "300000" }?.label == "300K")
        #expect(context.displayDefaultLabel == "Auto")
    }

    @Test func templateContextIsPreservedWithoutInventingItWhenAbsent() throws {
        guard case .object(var wire) = try ContractFixtures.body("create-options.json"),
              case .object(var managed)? = wire["managed"] else { throw AnnexTransportError.malformedResponse }
        var templates = managed["templates"].arrayValue
        guard case .object(var lead) = templates[1] else { throw AnnexTransportError.malformedResponse }
        lead["contextWindow"] = .string("300000")
        templates[1] = .object(lead); managed["templates"] = .array(templates); wire["managed"] = .object(managed)
        let options = try CompanionCreateOptions(json: .object(wire))
        #expect(options.managed?.userTemplates.first?.contextWindow == "300000")
        #expect(options.managed?.builtinTemplates.first?.contextWindow == nil)
    }
}

extension ManagedCreationContextTests {
    @Test func savedContextEvidenceDoesNotClaimRuntimeConfirmation() {
        let result: AnnexJSON = .object(["savedDesired": .string("300000"), "launchRequested": .null,
            "runtimeEffectiveTokens": .null, "activation": .string("not_confirmed")])
        let evidence = CompanionCreatedContext(json: result, choice: .init(id: "300000", label: "300K"))
        #expect(evidence?.savedDesired == "300000" && evidence?.savedLabel == "300K")
        #expect(evidence?.activation == "not_confirmed" && evidence?.runtimeEffectiveTokens == nil)
        #expect(CompanionCreatedContext(json: result, choice: .init(id: "1000000", label: "1M"))?.savedLabel == "300000")
        #expect(CompanionCreatedContext(json: .object(["savedDesired": .null, "activation": .string("not_confirmed")]))?.savedLabel == "Default")
        #expect(CompanionCreatedContext(json: nil) == nil)
    }
}
