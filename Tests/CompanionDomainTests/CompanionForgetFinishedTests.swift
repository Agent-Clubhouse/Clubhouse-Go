import Foundation
import Testing
@testable import CompanionDomain

/// "Forget computer" also drops that computer's saved finished-runs list, and nothing else's (#823).
@Suite @MainActor struct CompanionForgetFinishedTests {
    private func target(_ host: String, _ agent: String) -> CompanionTarget {
        .init(hostID: host, projectID: "project", agentID: agent)
    }
    private func finished(_ host: String, _ agent: String) -> CompanionAgent {
        .init(id: target(host, agent), name: agent, subtitle: "Fix the build", status: .completed,
              lastActivity: Date(timeIntervalSince1970: 1_800_000_000), isQuick: true, hasExited: true, exitCode: 0)
    }
    private func host(_ id: String, _ agents: [CompanionAgent]) -> CompanionHost {
        .init(id: id, name: id, endpoint: "", connection: .connected, projects: [.init(id: "project", name: "Project", agents: agents)])
    }

    @Test func forgetDropsOnlyThatComputersFinishedRunsAndTheyStayGone() async throws {
        let suite = "forget-finished-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = CompanionStore(service: NoSendService(), finishedPersistence: CompanionLocalFinished(defaults: defaults))
        defer { store.shutdown() }
        // "mac" is a prefix of "mac-mini": neither computer may be matched by the other's name.
        let forgotten = "mac", kept = "mac-mini"
        store.apply(.hosts([host(forgotten, [finished(forgotten, "a"), finished(forgotten, "dismissed")]),
                            host(kept, [finished(kept, "a"), finished(kept, "dismissed")])]))
        for id in [forgotten, kept] { await store.dismissFinished(target(id, "dismissed")) }
        #expect(store.finishedRuns.runs.count == 2)
        #expect(store.finishedRuns.dismissed.count == 2)

        store.discardFinished(hostID: forgotten)

        #expect(store.finishedRuns.runs.map(\.target) == [target(kept, "a")])
        #expect(store.finishedRuns.dismissed == [target(kept, "dismissed")])
        let saved = try #require(CompanionLocalFinished(defaults: defaults).load())
        #expect(saved.runs.map(\.target) == [target(kept, "a")])
        #expect(saved.dismissed == [target(kept, "dismissed")])

        // The computer leaves and is paired again with nothing finished: nothing old returns.
        store.apply(.hosts([host(kept, [finished(kept, "a")])]))
        store.apply(.hosts([host(forgotten, []), host(kept, [finished(kept, "a")])]))
        #expect(store.finishedRuns.runs(in: .init(hostID: forgotten, projectID: "project")).isEmpty)
        #expect(CompanionLocalFinished(defaults: defaults).load()?.runs.allSatisfy { $0.target.hostID == kept } == true)
    }

    @Test func aComputerThatOnlyDropsOutOfAReportKeepsItsFinishedRuns() {
        let store = CompanionStore(service: NoSendService())
        defer { store.shutdown() }
        store.apply(.hosts([host("mac", [finished("mac", "a")])]))
        store.apply(.hosts([]))
        #expect(store.finishedRuns.runs.map(\.target) == [target("mac", "a")])
    }

    @Test func forgettingAComputerWithNothingFinishedChangesNothing() {
        let store = CompanionStore(service: NoSendService())
        defer { store.shutdown() }
        store.apply(.hosts([host("mac", [finished("mac", "a")])]))
        store.discardFinished(hostID: "other")
        #expect(store.finishedRuns.runs.count == 1)
    }
}

@MainActor private final class NoSendService: CompanionService {
    func events() -> AsyncStream<CompanionEvent> { AsyncStream { $0.finish() } }
    func history(for target: CompanionTarget) async throws -> CompanionHistory { CompanionHistory(items: []) }
    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt { .init(clientCommandID: request.clientCommandID) }
    func cancel(_ target: CompanionTarget, clientCommandID: String) async throws {}
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws {}
    func spawn(_ request: CompanionSpawnRequest) async throws -> CompanionCommandReceipt { .init(clientCommandID: request.clientCommandID) }
    func reconnect(hostID: String) async {}
}
