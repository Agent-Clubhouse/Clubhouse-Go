import Foundation
import Testing
import ClubhouseTransport
@testable import CompanionDomain

// "Finished, waiting on you" shared by the desktop (#167, desktop Agent-Clubhouse/Clubhouse#2468).

private let now = Date(timeIntervalSince1970: 1_800_000_000)
private let project = CompanionProjectTarget(hostID: "mac", projectID: "p")

/// `from` is the fixed clock for pure rules; store tests pass the real one, since the store reads the time itself.
private func run(_ id: String, minutesAgo: Double, exitCode: Int = 0, summary: String? = nil, status: CompanionAgentStatus = .completed,
                 from clock: Date = now) -> CompanionFinishedRun {
    .init(target: .init(hostID: "mac", projectID: "p", agentID: id), name: id, mission: "Mission \(id)", exitCode: exitCode, status: status,
          completedAt: clock.addingTimeInterval(-minutesAgo * 60), summary: summary)
}
private func exited(_ id: String, minutesAgo: Double, from clock: Date = now) -> CompanionAgent {
    .init(id: .init(hostID: "mac", projectID: "p", agentID: id), name: id, subtitle: "Local \(id)", status: .completed,
          lastActivity: clock.addingTimeInterval(-minutesAgo * 60), isQuick: true, hasExited: true, exitCode: 0)
}
private func host(list: [CompanionFinishedRun]? = [], agents: [CompanionAgent] = [],
                  connection: CompanionConnection = .connected) -> CompanionHost {
    var host = CompanionHost(id: "mac", name: "MacBook", endpoint: "", connection: connection,
                             projects: [.init(id: "p", name: "P", agents: agents)])
    host.canControl = true
    host.finishedQuickAgents = list.map { ["p": $0] }
    return host
}

// MARK: - Decoding

struct CompanionFinishedDecodingTests {
    @Test func snapshotEntriesDecodeInTheDesktopsOrder() throws {
        let json: AnnexJSON = .object([
            "p": .array([
                .object(["agentId": .string("q2"), "name": .string("swift-fox"), "prompt": .string("Fix the flaky test"),
                         "summary": .string("Fixed the **race** in `Clock`."), "exitCode": .integer(0), "finishedAt": .integer(1_800_000_000_000),
                         "parentAgentId": .string("durable_1")]),
                .object(["agentId": .string("q1"), "name": .string("calm-owl"), "prompt": .string("Run the checklist"),
                         "summary": .null, "exitCode": .integer(2), "finishedAt": .integer(1_799_999_000_000)]),
                .object(["agentId": .string("q0"), "name": .string("stopped"), "prompt": .string(""), "summary": .null,
                         "exitCode": .integer(143), "finishedAt": .integer(1_799_998_000_000), "cancelled": .bool(true)]),
                .object(["name": .string("no id")])
            ]),
            "empty": .array([])
        ])
        let lists = try #require(CompanionFinishedRun.desktopLists(json, hostID: "mac"))
        #expect(lists["empty"] == [])
        let runs = try #require(lists["p"])
        #expect(runs.map(\.target.agentID) == ["q2", "q1", "q0"], "Newest first as sent; an entry without an id is skipped")
        #expect(runs.allSatisfy { $0.target.hostID == "mac" && $0.target.projectID == "p" })
        #expect(runs[0].completedAt == now && runs[0].title == "Fix the flaky test")
        #expect(runs[0].detail == "Fixed the race in Clock.", "The summary as plain text")
        #expect(!runs[0].failed)
        #expect(runs[1].detail == "Exited with code 2" && runs[1].failed)
        #expect(runs[2].status == .stopped && runs[2].detail == "Cancelled" && !runs[2].failed, "A cancelled run isn't a failure")
        #expect(runs[2].title == "stopped", "No prompt shows the name")
    }

    @Test func aMissingFieldMeansTheDesktopHasNotMigrated() {
        #expect(CompanionFinishedRun.desktopLists(nil, hostID: "mac") == nil)
        #expect(CompanionFinishedRun.desktopLists(.array([]), hostID: "mac") == nil)
    }

    @Test(arguments: [
        ("Plain words", "Plain words"),
        ("# Done\n\nFixed **two** bugs\nin `a.swift`.", "Done Fixed two bugs in a.swift."),
        ("- one\n- [link](https://x.y)", "one link"),
        ("```\ncode\n```", "code")
    ])
    func summariesReadAsOneLine(markdown: String, text: String) {
        #expect(CompanionFinishedRun.plainText(markdown) == text)
    }
}

// MARK: - Merging

struct CompanionFinishedMergeTests {
    @Test func theDesktopsEntryWinsAndAgentsItHasntListedYetJoinInTimeOrder() {
        let desktop = [run("b", minutesAgo: 5, summary: "From the desktop"), run("d", minutesAgo: 30)]
        let merged = CompanionFinishedRuns.merged(desktop: desktop, exited: [exited("b", minutesAgo: 5), exited("c", minutesAgo: 10), exited("a", minutesAgo: 1)],
                                                  dismissed: [], now: now)
        #expect(merged.map(\.target.agentID) == ["a", "b", "c", "d"])
        #expect(merged[1].detail == "From the desktop", "No duplicate, and the desktop's entry is kept")
    }

    @Test func simultaneousExitsKeepDesktopOrderAndReverseLocalTies() {
        let desktop = [run("x", minutesAgo: 10), run("y", minutesAgo: 2), run("x", minutesAgo: 10), run("z", minutesAgo: 30)]
        var undated = exited("undated", minutesAgo: 20)
        undated.lastActivity = nil
        var first = exited("repeat", minutesAgo: 20)
        first.subtitle = "first"
        var second = first
        second.subtitle = "second"
        let agents = [
            exited("tie1", minutesAgo: 5), exited("future", minutesAgo: -5), first,
            exited("tie2", minutesAgo: 5), undated, exited("old", minutesAgo: 40),
            exited("x", minutesAgo: 0), second, exited("sameAsZ", minutesAgo: 30)
        ]
        let merged = CompanionFinishedRuns.merged(desktop: desktop, exited: agents, dismissed: [], now: now)
        #expect(merged.map(\.title) == [
            "Local undated", "Local future", "Local tie2", "Local tie1",
            "Mission x", "Mission y", "Mission x", "second", "first", "Local sameAsZ", "Mission z", "Local old"
        ])
        #expect(merged.prefix(2).allSatisfy { $0.completedAt == now })
    }

    @Test(arguments: [false, true]) func unorderedDatesMatchIndividualInsertions(local: Bool) {
        let nan = Date(timeIntervalSinceReferenceDate: .nan)
        var undefined = run("nan", minutesAgo: 0)
        undefined.completedAt = nan
        let desktop = [run("a", minutesAgo: 10), undefined, run("b", minutesAgo: 30)]
        var agents = [exited("c", minutesAgo: 20), exited("d", minutesAgo: 5), exited("e", minutesAgo: 40)]
        if local {
            agents[0].lastActivity = nan
            agents[2].lastActivity = nan
        }
        var expected = desktop.map { ($0.target.agentID, $0.completedAt) }
        for agent in agents {
            let date = min(agent.lastActivity ?? now, now)
            expected.insert((agent.id.agentID, date), at: expected.firstIndex { $0.1 <= date } ?? expected.endIndex)
        }
        let merged = CompanionFinishedRuns.merged(desktop: desktop, exited: agents, dismissed: [], now: now)
        #expect(merged.map(\.target.agentID) == expected.map(\.0))
    }

    @Test func agentsDismissedOnThePhoneStayOut() {
        let merged = CompanionFinishedRuns.merged(desktop: [], exited: [exited("a", minutesAgo: 1)],
                                                  dismissed: [.init(hostID: "mac", projectID: "p", agentID: "a")], now: now)
        #expect(merged.isEmpty)
    }

    @Test func runningAgentsArentAdded() {
        var running = exited("a", minutesAgo: 1)
        running.hasExited = false; running.status = .working
        #expect(CompanionFinishedRuns.merged(desktop: [], exited: [running], dismissed: [], now: now).isEmpty)
    }
}

// MARK: - Store

@MainActor private final class FinishedService: CompanionService {
    var sent: [String] = []
    var failure: CompanionServiceError?
    var gate: CheckedContinuation<Void, Never>?
    var holds = false
    var reply: [CompanionFinishedRun] = []
    func dismissFinishedQuick(_ target: CompanionTarget, clientCommandID: String) async throws -> [CompanionFinishedRun] {
        try await answer("dismiss:\(target.projectID):\(target.agentID)")
    }
    func clearFinishedQuick(_ project: CompanionProjectTarget, clientCommandID: String) async throws -> [CompanionFinishedRun] {
        try await answer("clear:\(project.projectID)")
    }
    private func answer(_ command: String) async throws -> [CompanionFinishedRun] {
        sent.append(command)
        if holds { await withCheckedContinuation { gate = $0 } }
        if let failure { throw failure }
        return reply
    }
    func release() { gate?.resume(); gate = nil }
}

@Suite @MainActor struct CompanionFinishedSyncStoreTests {
    private func ids(_ store: CompanionStore) -> [String] { store.finished(in: project).map(\.target.agentID) }

    @Test func onlyAgentsTheDesktopStillListsShowBeforeItSendsItsList() {
        let store = CompanionStore(service: FinishedService())
        store.apply(.hosts([host(list: nil, agents: [exited("just", minutesAgo: 2)])]))
        #expect(ids(store) == ["just"])
        store.apply(.hosts([host(list: [run("desk", minutesAgo: 20)])]))
        #expect(ids(store) == ["desk"], "The phone keeps no record of an agent the desktop dropped")
        store.apply(.hosts([]))
        #expect(ids(store).isEmpty)
    }

    @Test func dismissIsSentAndHiddenAtOnce() async {
        let service = FinishedService()
        service.holds = true
        service.reply = [run("b", minutesAgo: 9)]
        let store = CompanionStore(service: service)
        store.apply(.hosts([host(list: [run("a", minutesAgo: 1), run("b", minutesAgo: 9)])]))
        let task = Task { await store.dismissFinished(.init(hostID: "mac", projectID: "p", agentID: "a")) }
        while service.gate == nil { await Task.yield() }
        #expect(ids(store) == ["b"], "Gone before the desktop replies")
        #expect(service.sent == ["dismiss:p:a"])
        service.release()
        await task.value
        #expect(ids(store) == ["b"] && store.notices[.finished] == nil)
        #expect(store.pendingFinishedRemovals.isEmpty)
    }

    @Test func aRefusedDismissComesBackWithTheReason() async {
        let service = FinishedService()
        service.failure = .rejected("Your computer is still setting up its finished list. Try again in a moment.")
        let store = CompanionStore(service: service)
        store.apply(.hosts([host(list: [run("a", minutesAgo: 1)])]))
        await store.dismissFinished(.init(hostID: "mac", projectID: "p", agentID: "a"))
        #expect(ids(store) == ["a"])
        #expect(store.notices[.finished]?.contains("setting up") == true)
    }

    @Test func clearAllSendsOneCommandAndKeepsCatalogAgentsFromComingBack() async {
        let service = FinishedService()
        let store = CompanionStore(service: service)
        // "late" exited on the desktop but isn't in its list yet.
        let clock = Date()
        store.apply(.hosts([host(list: [run("a", minutesAgo: 1, from: clock)], agents: [exited("late", minutesAgo: 0.5, from: clock)])]))
        #expect(ids(store) == ["late", "a"])
        await store.clearFinished(in: project)
        #expect(service.sent == ["clear:p"])
        #expect(ids(store).isEmpty)
        // The next snapshot still lists "late" in the catalog for a minute; it stays cleared.
        store.apply(.hosts([host(list: [], agents: [exited("late", minutesAgo: 0.5, from: clock)])]))
        #expect(ids(store).isEmpty)
    }

    @Test func changesNeedAConnectedDesktop() async {
        let service = FinishedService()
        let store = CompanionStore(service: service)
        store.apply(.hosts([host(list: [run("a", minutesAgo: 1)], connection: .reconnecting)]))
        await store.dismissFinished(.init(hostID: "mac", projectID: "p", agentID: "a"))
        #expect(service.sent.isEmpty && ids(store) == ["a"])
        #expect(store.notices[.finished]?.contains("Reconnect") == true)
    }
}
