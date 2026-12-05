import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

@MainActor @Suite struct CompanionDispatcherResetLifetimeTests {
    private func fixture() -> (CompanionStore, ResetLifetimeService, CompanionHost) {
        let service = ResetLifetimeService()
        var host = CompanionPreviewService.hosts(now: .now, dispatcher: true)[0]
        host.canEditDispatcherSettings = true; host.controlEpoch = "original-epoch"
        host.dispatcherSettings = service.settings
        let store = CompanionStore(service: service); store.apply(.hosts([host]))
        return (store, service, host)
    }
    private func wait(_ predicate: () -> Bool) async throws {
        for _ in 0..<500 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("The synthetic service never reached its held request")
        throw CancellationError()
    }
    @Test(arguments: [false, true], [false, true])
    func lateStaleAndOffResultsCannotPresentAfterShutdownOrEpochChange(off: Bool, shutdown: Bool) async throws {
        let (store, service, original) = fixture()
        defer { service.release(); store.shutdown() }
        await store.askDispatcherReset(.forgetEverything, hostID: original.id)
        let prompt = try #require(store.dispatcherResetPrompt)
        let sending = Task { await store.confirmDispatcherReset(prompt) }
        try await wait { service.pending != nil }
        if shutdown { store.shutdown() }
        else { var changed = original; changed.controlEpoch = "replacement-epoch"; store.apply(.hosts([changed])) }
        service.release(off: off)
        await sending.value
        #expect(store.dispatcherResetPrompt == nil, "An old result cannot restore a destructive question into a retired context")
        #expect(!store.dispatcherResetting.contains(original.id))
        await store.confirmDispatcherReset(prompt)
        #expect(service.resetCalls == 1, "The original reset is never automatically sent again")
    }
    @Test(arguments: [false, true])
    func aCurrentStaleOrOffResultStillAsksForANewHumanConfirmation(off: Bool) async throws {
        let (store, service, host) = fixture()
        defer { service.release(); store.shutdown() }
        await store.askDispatcherReset(.forgetEverything, hostID: host.id)
        let first = try #require(store.dispatcherResetPrompt)
        let sending = Task { await store.confirmDispatcherReset(first) }
        try await wait { service.pending != nil }
        service.release(off: off)
        await sending.value
        let again = try #require(store.dispatcherResetPrompt)
        #expect(again.id != first.id && again.expectedState == "fresh-state")
        #expect(again.message.contains("changed since you were asked"))
        #expect(service.resetCalls == 1, "Re-presentation is not a resend")
    }
}

/// No network, credentials or live hosts. The post-await error is held independently of Store lifetime.
@MainActor private final class ResetLifetimeService: CompanionService {
    var settings = CompanionPreviewService.previewDispatcherSettings
    var pending: CheckedContinuation<Void, Never>?
    var resetCalls = 0
    private var off = false
    func release(off: Bool = false) { self.off = off; pending?.resume(); pending = nil }
    func dispatcherSettings(hostID: String) async throws -> CompanionDispatcherSettings { settings }
    func resetDispatcher(_ prompt: CompanionDispatcherResetPrompt, clientCommandID: String) async throws -> CompanionDispatcherResetOutcome {
        resetCalls += 1
        await withCheckedContinuation { pending = $0 }
        if off { throw CompanionDispatcherSettingsError.off(expectedState: "fresh-state") }
        var fresh = settings; fresh.forgetEverything.expectedState = "fresh-state"
        throw CompanionDispatcherSettingsError.stale(fresh)
    }
    func events() -> AsyncStream<CompanionEvent> { AsyncStream { $0.finish() } }
    func history(for target: CompanionTarget) async throws -> CompanionHistory { throw CancellationError() }
    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt { throw CancellationError() }
    func cancel(_ target: CompanionTarget, clientCommandID: String) async throws { throw CancellationError() }
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws { throw CancellationError() }
    func spawn(_ request: CompanionSpawnRequest) async throws -> CompanionCommandReceipt { throw CancellationError() }
    func reconnect(hostID: String) async {}
}
