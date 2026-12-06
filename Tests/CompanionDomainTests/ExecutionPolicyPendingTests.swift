import Foundation
import Testing
@testable import CompanionDomain
@testable import ClubhouseTransport

@MainActor private final class PolicyOutcomeService: CompanionService {
    var submitted: [(CompanionSettingsChange, String)] = []
    var checked: [String] = []
    var rejectSubmit = false
    var checkIsUncertain = false
    var rejectCheck = false
    var completeSubmit = false
    let saved: CompanionAgentSettings
    init() throws {
        guard case .object(var raw)? = try ContractFixtures.json("execution-policy-v1.json")["view"]?["response"]?["body"] else { throw AnnexTransportError.malformedResponse }
        raw["epoch"] = .string("original-epoch")
        saved = try CompanionAgentSettings(json: .object(raw))
    }
    func events() -> AsyncStream<CompanionEvent> { AsyncStream { $0.finish() } }
    func history(for target: CompanionTarget) async throws -> CompanionHistory { .init(items: []) }
    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt { .init(clientCommandID: request.clientCommandID) }
    func cancel(_ target: CompanionTarget, clientCommandID: String) async throws {}
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws {}
    func spawn(_ request: CompanionSpawnRequest) async throws -> CompanionCommandReceipt { .init(clientCommandID: request.clientCommandID) }
    func reconnect(hostID: String) async {}
    func settings(for target: CompanionTarget) async throws -> CompanionAgentSettings { saved }
    func updateSettings(_ change: CompanionSettingsChange, target: CompanionTarget, clientCommandID: String) async throws -> CompanionAgentSettings {
        submitted.append((change, clientCommandID))
        if rejectSubmit { throw CompanionServiceError.rejected("Read the current policy again.") }
        if completeSubmit { return saved }
        throw CompanionServiceError.uncertain("The reply was lost.")
    }
    func checkExecutionPolicyUpdate(target: CompanionTarget, clientCommandID: String) async throws -> CompanionAgentSettings {
        checked.append(clientCommandID)
        if checkIsUncertain { throw CompanionServiceError.uncertain("Still pending") }
        if rejectCheck { throw CompanionServiceError.rejected("The original edit was refused.") }
        return saved
    }
}

@Suite @MainActor struct ExecutionPolicyPendingTests {
    private let target = CompanionTarget(hostID: "host", projectID: "project", agentID: "agent")
    private func setup() throws -> (CompanionStore, PolicyOutcomeService) {
        let service = try PolicyOutcomeService()
        let store = CompanionStore(service: service)
        let agent = CompanionAgent(id: target, name: "Policy fixture", subtitle: "", status: .sleeping, isSleepingOnDesktop: true, capabilities: [.wake])
        var host = CompanionHost(id: "host", name: "Sample computer", endpoint: "", connection: .connected,
                                 projects: [.init(id: "project", name: "Project", agents: [agent])])
        host.canEditSettings = true; host.controlEpoch = "original-epoch"
        store.apply(.hosts([host]))
        return (store, service)
    }
    private var change: CompanionSettingsChange {
        .init(sandbox: .set("workspace-write"), expectedState: String(repeating: "a", count: 48), executionPolicyEpoch: "original-epoch")
    }
    @Test func anUnknownPolicyOutcomeBlocksAnotherEditAndChecksTheOriginalIDOnly() async throws {
        let (store, service) = try setup()
        await #expect(throws: CompanionServiceError.self) { try await store.updateSettings(change, target: target) }
        #expect(store.hasPendingExecutionPolicyUpdate(target))
        #expect(!store.mayWake(target))
        await #expect(throws: CompanionServiceError.self) { try await store.updateSettings(.init(name: "other edit"), target: target) }
        #expect(service.submitted.count == 1)
        _ = try await store.checkExecutionPolicyUpdate(target)
        #expect(service.checked == [service.submitted[0].1])
        #expect(service.submitted.count == 1 && !store.hasPendingExecutionPolicyUpdate(target))
    }
    @Test func anUnconfirmedLookupRetainsTheSamePendingRequest() async throws {
        let (store, service) = try setup()
        await #expect(throws: CompanionServiceError.self) { try await store.updateSettings(change, target: target) }
        service.checkIsUncertain = true
        await #expect(throws: CompanionServiceError.self) { try await store.checkExecutionPolicyUpdate(target) }
        await #expect(throws: CompanionServiceError.self) { try await store.checkExecutionPolicyUpdate(target) }
        #expect(store.hasPendingExecutionPolicyUpdate(target))
        #expect(service.checked == [service.submitted[0].1, service.submitted[0].1] && service.submitted.count == 1)
    }
    @Test func removingTheDesktopRetiresItsPendingPolicyReceipt() async throws {
        let (store, service) = try setup()
        let desktop = try #require(store.host(for: target))
        await #expect(throws: CompanionServiceError.self) { try await store.updateSettings(change, target: target) }
        #expect(store.hasPendingExecutionPolicyUpdate(target))
        store.apply(.hosts([]))
        #expect(!store.hasPendingExecutionPolicyUpdate(target))
        store.apply(.hosts([desktop]))
        await #expect(throws: CompanionServiceError.self) { try await store.checkExecutionPolicyUpdate(target) }
        #expect(service.checked.isEmpty, "Re-adding a removed desktop cannot recover its retired receipt")
    }
    @Test func aDefinitiveStaleRefusalDoesNotBecomeAPendingMutation() async throws {
        let (store, service) = try setup(); service.rejectSubmit = true
        await #expect(throws: CompanionServiceError.self) { try await store.updateSettings(change, target: target) }
        #expect(!store.hasPendingExecutionPolicyUpdate(target))
    }
}

extension ExecutionPolicyPendingTests {
    @Test func aCompletedPolicySubmissionClearsItsPendingRecord() async throws {
        let (store, service) = try setup(); service.completeSubmit = true
        let saved = try await store.updateSettings(change, target: target)
        #expect(saved.executionPolicy?.epoch == "original-epoch")
        #expect(!store.hasPendingExecutionPolicyUpdate(target))
        #expect(service.submitted.count == 1 && service.checked.isEmpty)
    }
    @Test func aRefusedRecoveryClearsThePendingRecordWithoutAnotherSubmission() async throws {
        let (store, service) = try setup()
        await #expect(throws: CompanionServiceError.self) { try await store.updateSettings(change, target: target) }
        service.rejectCheck = true
        await #expect(throws: CompanionServiceError.self) { try await store.checkExecutionPolicyUpdate(target) }
        #expect(!store.hasPendingExecutionPolicyUpdate(target))
        #expect(service.submitted.count == 1 && service.checked == [service.submitted[0].1])
    }
    @Test func aReplacementEpochCannotLookUpTheOldPolicyReceipt() async throws {
        let (store, service) = try setup()
        await #expect(throws: CompanionServiceError.self) { try await store.updateSettings(change, target: target) }
        var desktop = try #require(store.host(for: target)); desktop.controlEpoch = "replacement"
        store.apply(.hosts([desktop]))
        await #expect(throws: CompanionServiceError.self) { try await store.checkExecutionPolicyUpdate(target) }
        #expect(service.checked.isEmpty && service.submitted.count == 1)
        #expect(store.hasPendingExecutionPolicyUpdate(target), "An epoch change does not prove the old command failed")
    }
    @Test func explicitDesktopReviewRetiresUncertaintyWithoutSendingOrLookingUp() async throws {
        let (store, service) = try setup()
        await #expect(throws: CompanionServiceError.self) { try await store.updateSettings(change, target: target) }
        store.acknowledgeExecutionPolicyOutcome(target)
        #expect(!store.hasPendingExecutionPolicyUpdate(target))
        #expect(service.checked.isEmpty && service.submitted.count == 1)
    }
    @Test func anEditFromAnotherEpochIsRejectedBeforeServiceSubmission() async throws {
        let (store, service) = try setup()
        var stale = change; stale.executionPolicyEpoch = "another-epoch"
        await #expect(throws: CompanionServiceError.self) { try await store.updateSettings(stale, target: target) }
        #expect(service.submitted.isEmpty && !store.hasPendingExecutionPolicyUpdate(target))
    }
}
