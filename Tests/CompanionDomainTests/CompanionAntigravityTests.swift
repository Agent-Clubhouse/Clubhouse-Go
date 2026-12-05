import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

@Suite struct CompanionAntigravityTests {
    @Test func providerChoicesNameAntigravityWithoutDroppingDynamicProvidersOrCopilot() {
        let options = CompanionAgentOptions(json: .object(["orchestrators": .array([
            .object(["id": .string("antigravity-cli"), "chat": .bool(true)]),
            .object(["id": .string("copilot-cli"), "displayName": .string("Copilot CLI")]),
            .object(["id": .string("sample-provider"), "displayName": .string("Sample custom provider")])
        ])]))
        #expect(options.orchestrators.map(\.id) == ["antigravity-cli", "copilot-cli", "sample-provider"])
        #expect(options.orchestrators[0].displayName == "Antigravity CLI")
        #expect(options.orchestrators[0].shortName == "Antigravity")
        #expect(options.orchestrators[0].chat)
        #expect(options.orchestrators[1].displayName == "Copilot CLI")
        #expect(options.orchestrators[2].displayName == "Sample custom provider")
    }

    @Test func agentDetailsNamesAntigravityWhenTheProviderCatalogIsAbsent() {
        var agent = CompanionPreviewService.hosts(now: .now)[0].projects[0].agents[0]
        agent.orchestrator = "antigravity-cli"
        let details = CompanionAgentDetails(agent: agent)
        #expect(details.runsOn == "Antigravity CLI")
    }
    @Test func nativeSessionHistorySupportOverridesOnlyTheProviderFallback() {
        var agent = CompanionPreviewService.hosts(now: .now)[0].projects[0].agents[0]
        agent.orchestrator = "antigravity-cli"
        #expect(agent.nativeSessionHistoryUnavailable)
        #expect(agent.nativeSessionHistoryMessage?.contains("Clubhouse chat records") == true)
        agent.sessionHistory = .supported
        #expect(!agent.nativeSessionHistoryUnavailable)
        agent.orchestrator = "sample-provider"
        agent.sessionHistory = .unsupported
        #expect(agent.nativeSessionHistoryUnavailable)
        agent.sessionHistory = nil
        #expect(!agent.nativeSessionHistoryUnavailable)
    }

    @Test func desktopCustomLabelsStillWinAndUnknownChoicesSurvive() {
        #expect(CompanionProviderIdentity.label("antigravity-cli", reported: "Other") == "Antigravity CLI")
        #expect(CompanionProviderIdentity.label("antigravity-cli", reported: "Sample agy install") == "Sample agy install")
        #expect(CompanionProviderIdentity.label("sample-provider", reported: "Sample custom CLI") == "Sample custom CLI")
    }
}
