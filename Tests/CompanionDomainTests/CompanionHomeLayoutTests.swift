import Foundation
import Testing
import ClubhouseTransport
@testable import CompanionDomain

private let now = Date(timeIntervalSince1970: 1_800_000_000)
private func ago(days: Double = 0, minutes: Double = 0) -> Date { now.addingTimeInterval(-(days * 86_400 + minutes * 60)) }

private func agent(_ name: String, _ status: CompanionAgentStatus = .idle, project: String = "p1", activity: Date? = nil, quick: Bool = false) -> CompanionAgent {
    var agent = CompanionAgent(id: .init(hostID: "mac", projectID: project, agentID: name), name: name, subtitle: "", status: status, lastActivity: activity)
    agent.isQuick = quick
    return agent
}

private func entries(_ projects: [(String, [CompanionAgent])]) -> [CompanionProjectEntry] {
    let host = CompanionHost(id: "mac", name: "MacBook", endpoint: "", connection: .connected,
                             projects: projects.map { .init(id: $0.0, name: $0.0, agents: $0.1) })
    return host.projects.map { CompanionProjectEntry(host: host, project: $0) }
}


struct CompanionHomeSummaryTests {
    @Test func headerCountsVisibleDispatchersAndQuietReconnectsOnce() {
        var host = entries([("p1", [agent("worker", .working), agent("idle")])])[0].host
        host.dispatcher = .init(enabled: true, agent: agent("dispatcher", .working, project: "__dispatcher__"))
        #expect(CompanionHomeSummary(hosts: [host], needsYou: 0).working == 2)
        host.dispatcher?.enabled = false
        #expect(CompanionHomeSummary(hosts: [host], needsYou: 0).working == 1)
        host.dispatcher?.enabled = true
        host.connection = .reconnecting
        host.hasLoadedCatalog = true
        host.freshensQuietly = true
        let refreshing = CompanionHomeSummary(hosts: [host], needsYou: 2)
        #expect(refreshing.working == 2 && refreshing.connected == 1 && refreshing.isFreshening)
        host.freshensQuietly = false
        #expect(CompanionHomeSummary(hosts: [host], needsYou: 0).working == 0)
    }

    @Test func unavailableDesktopsCachedWorkingAgentsDoNotCountAsLiveWork() {
        let online = entries([("p1", [agent("live", .working)])])[0].host
        var cached = CompanionHost(id: "offline", name: "Offline Mac", endpoint: "", connection: .offline,
                                   projects: [.init(id: "p2", name: "p2", agents: [
                                    CompanionAgent(id: .init(hostID: "offline", projectID: "p2", agentID: "cached"),
                                                   name: "Cached", subtitle: "", status: .working)
                                   ])])
        for connection: CompanionConnection in [.offline, .connecting, .reconnecting, .synchronizing, .failed("Unavailable")] {
            cached.connection = connection
            #expect(CompanionHomeSummary(hosts: [cached], needsYou: 0).working == 0)
            #expect(CompanionHomeSummary(hosts: [online, cached], needsYou: 0).working == 1)
        }
        cached.connection = .connected
        #expect(CompanionHomeSummary(hosts: [online, cached], needsYou: 0).working == 2)
    }

    @Test func attentionGrammarIncludesZeroOneAndMany() {
        let hosts = entries([("p1", [agent("busy", .working), agent("done", .completed)])]).map(\.host)
        for (count, label) in [(0, "0 need you"), (1, "1 needs you"), (2, "2 need you")] {
            let summary = CompanionHomeSummary(hosts: hosts, needsYou: count)
            #expect(summary.workingLabel == "1 working")
            #expect(summary.attentionLabel == label)
            #expect(summary.connectionLabel == nil)
        }
    }

    @Test func connectionCountAppearsAtThreeDesktopsAndOnlyCountsConnected() {
        var hosts = (0..<5).map { CompanionHost(id: "\($0)", name: "Mac \($0)", endpoint: "", connection: .connected, projects: []) }
        #expect(CompanionHomeSummary(hosts: Array(hosts.prefix(2)), needsYou: 0).connectionLabel == nil)
        #expect(CompanionHomeSummary(hosts: Array(hosts.prefix(3)), needsYou: 0).connectionLabel == "3 of 3 computers connected")
        hosts[3].connection = .reconnecting
        hosts[4].connection = .offline
        #expect(CompanionHomeSummary(hosts: hosts, needsYou: 0).connectionLabel == "3 of 5 computers connected")
        hosts[2].connection = .synchronizing
        #expect(CompanionHomeSummary(hosts: hosts, needsYou: 0).connectionLabel == "2 of 5 computers connected")
    }

    @MainActor @Test func summaryFollowsAgentAndConnectionReports() {
        let store = CompanionStore(service: CompanionPreviewService())
        var hosts = CompanionPreviewService.hosts(now: now)
        store.apply(.hosts(hosts))
        let original = CompanionHomeSummary(hosts: store.hosts, needsYou: store.needsYouBadgeCount)
        #expect(original.working == 1 && original.needsYou == 1)
        for project in hosts[0].projects.indices {
            for agent in hosts[0].projects[project].agents.indices where hosts[0].projects[project].agents[agent].status == .working {
                hosts[0].projects[project].agents[agent].status = .approval
            }
        }
        store.apply(.hosts(hosts))
        let changed = CompanionHomeSummary(hosts: store.hosts, needsYou: store.needsYouBadgeCount)
        #expect(changed.working == 0 && changed.attentionLabel == "2 need you")
        hosts[0].connection = .offline
        store.apply(.hosts(hosts))
        #expect(CompanionHomeSummary(hosts: store.hosts, needsYou: store.needsYouBadgeCount).needsYou == 0)
    }
}

/// Project activity as Home computes it: the newest agent activity in the project.
private func layout(_ entries: [CompanionProjectEntry], sort: CompanionProjectSort = .recent,
                    shared: [String: CompanionProjectState] = [:], hold: CompanionListHold? = nil) -> CompanionHomeLayout {
    CompanionHomeLayout.build(entries, sort: sort, customOrder: [], hold: hold, shared: { shared[$0.projectID] },
                              projectActivity: { target in entries.first { $0.id == target }?.project.agents.compactMap(\.lastActivity).max() },
                              agentActivity: \.lastActivity)
}

struct CompanionAgentOrderingTests {
    /// #126: newest project first, and inside each project newest agent first; agents without activity keep desktop order at the end.
    @Test func recentSortsProjectsAndTheirAgents() {
        let list = entries([
            ("older", [agent("a1", project: "older", activity: ago(minutes: 30)), agent("a2", project: "older"), agent("a3", project: "older", activity: ago(minutes: 10)), agent("a4", project: "older")]),
            ("newer", [agent("b1", project: "newer", activity: ago(minutes: 20)), agent("b2", project: "newer", activity: ago(minutes: 1))])
        ])
        let result = layout(list)
        #expect(result.projects.map(\.entry.project.id) == ["newer", "older"])
        #expect(result.projects[0].agents.map(\.name) == ["b2", "b1"])
        #expect(result.projects[1].agents.map(\.name) == ["a3", "a1", "a2", "a4"])
    }

    @Test func alphabeticalSortsAgentsByName() {
        let agents = [agent("zed", activity: ago(minutes: 1)), agent("Alma"), agent("mia", activity: ago(minutes: 5))]
        #expect(CompanionAgentOrdering.ordered(agents, sort: .alphabetical, lastActivity: \.lastActivity).map(\.name) == ["Alma", "mia", "zed"])
    }

    @Test func yourOrderKeepsDesktopAgentOrder() {
        let agents = [agent("zed", activity: ago(minutes: 9)), agent("Alma", activity: ago(minutes: 1))]
        #expect(CompanionAgentOrdering.ordered(agents, sort: .custom, lastActivity: \.lastActivity).map(\.name) == ["zed", "Alma"])
    }

    @Test func tiesKeepSnapshotOrder() {
        let same = ago(minutes: 3)
        let agents = [agent("first", activity: same), agent("second", activity: same)]
        #expect(CompanionAgentOrdering.ordered(agents, sort: .recent, lastActivity: \.lastActivity).map(\.name) == ["first", "second"])
    }

    /// Store activity falls back to the newest chat message when the desktop sends no time.
    @MainActor @Test func chatTimeCountsAsAgentActivity() {
        let quiet = agent("quiet"), chatty = agent("chatty")
        let store = CompanionStore(service: CompanionPreviewService())
        store.apply(.hosts([entries([("p1", [quiet, chatty])])[0].host]))
        store.apply(.timeline(chatty.id, items: [.message(.init(id: "m", role: .user, text: "hi", timestamp: ago(minutes: 2)))], sequence: 1, reset: true))
        #expect(CompanionAgentOrdering.ordered([quiet, chatty], sort: .recent, lastActivity: store.lastActivity(of:)).map(\.name) == ["chatty", "quiet"])
    }

    @Test func heldOrderKeepsRowsStillAndAppendsNewOnes() {
        let list = entries([("p1", [agent("a", activity: ago(minutes: 5)), agent("b", activity: ago(minutes: 1))])])
        let hold = layout(list).hold
        #expect(layout(list).projects[0].agents.map(\.name) == ["b", "a"])
        // "a" becomes newest and "c" arrives while the list is held.
        let changed = entries([("p1", [agent("a", activity: now), agent("b", activity: ago(minutes: 1)), agent("c", activity: now)])])
        #expect(layout(changed, hold: hold).projects[0].agents.map(\.name) == ["b", "a", "c"])
        #expect(layout(changed).projects[0].agents.map(\.name) == ["a", "c", "b"])
    }
}

struct CompanionPinTests {
    @Test func pinnedProjectsGoFirstInSortOrder() {
        let list = entries([("a", [agent("x", project: "a", activity: ago(minutes: 1))]), ("b", [agent("y", project: "b", activity: ago(minutes: 2))]),
                            ("c", [agent("z", project: "c", activity: ago(minutes: 3))])])
        let result = layout(list, shared: ["c": .init(pinned: true), "b": .init(pinned: true)])
        #expect(result.projects.map(\.entry.project.id) == ["b", "c", "a"])
        #expect(result.projects.map(\.isPinned) == [true, true, false])
    }

    @Test func pinnedProjectIsNeverIdle() {
        let list = entries([("old", [agent("x", .sleeping, project: "old", activity: ago(days: 60))])])
        #expect(layout(list, shared: ["old": .init(pinned: true, inactive: true, idle: true)]).idle.isEmpty)
    }

    /// Pins, idle marks and finished runs used to be kept on the phone too. An update clears them.
    @MainActor @Test func listsAnOlderVersionKeptOnThePhoneAreRemoved() throws {
        let name = "companion-old-lists-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let old = ["companion.pinnedProjects", "companion.inactiveProjects", "companion.projectActivity", "companion.idleDays",
                   "clubhouse.companion.finished.v1"]
        for key in old { defaults.set("old", forKey: key) }
        defaults.set(["mac\u{1F}a"], forKey: "companion.projectOrder")
        let preferences = CompanionPreferences(defaults: defaults)
        #expect(old.allSatisfy { defaults.object(forKey: $0) == nil })
        #expect(preferences.projectOrder == ["mac\u{1F}a"], "Your own project order stays on the phone")
    }
}

struct CompanionIdleFoldingTests {
    @Test func idleProjectsFoldInOrderUnlessAnAgentIsAwake() {
        let list = entries([("busy", [agent("w", .working, project: "busy", activity: ago(days: 20))]),
                            ("stale", [agent("s", .sleeping, project: "stale", activity: ago(days: 20))]),
                            ("fresh", [agent("f", .sleeping, project: "fresh", activity: ago(days: 1))]),
                            ("staler", [agent("t", .completed, project: "staler", activity: ago(days: 40))])])
        let shared: [String: CompanionProjectState] = ["busy": .init(idle: true), "stale": .init(idle: true), "fresh": .init(), "staler": .init(idle: true)]
        let result = layout(list, shared: shared)
        #expect(result.projects.map(\.entry.project.id) == ["busy", "fresh"])
        #expect(result.idle.map(\.entry.project.id) == ["stale", "staler"])
        #expect(result.idle.allSatisfy { $0.isIdle })
        // A project's menu asks the same question as the list.
        #expect(list.filter { entry in CompanionHomeLayout.isIdle(entry) { shared[$0.projectID] } }.map(\.project.id) == ["stale", "staler"])
    }

    @Test func menusAndHomeReadEveryLinkedStateEvenWhenAFoldIsAlreadyRuledOut() {
        var finished = agent("quick", .failed, project: "first", quick: true)
        finished.hasExited = true
        let list = entries([("first", [finished]), ("offline", [agent("busy", project: "offline")]),
                            ("last", [agent("sleep", .sleeping, project: "last")])])
        var entry = list[0]
        entry.linkedMembers = list.map { .init(host: $0.host, project: $0.project) }
        entry.linkedMembers[1].host.connection = .offline
        for pinned in [true, false] {
            var calls: [String] = []
            func state(_ target: CompanionProjectTarget) -> CompanionProjectState {
                calls.append(target.projectID)
                return .init(pinned: pinned && target.projectID == "first", idle: true)
            }
            #expect(CompanionHomeLayout.isIdle(entry, shared: state) == !pinned)
            #expect(calls == ["first", "offline", "last"])
            calls.removeAll()
            let home = CompanionHomeLayout.build([entry], sort: .custom, customOrder: [], shared: state,
                                                  projectActivity: { _ in nil }, agentActivity: { _ in nil })
            #expect(calls == ["first", "offline", "last"])
            #expect(home.idle.count == (pinned ? 0 : 1))
            #expect(home.projects.first?.isPinned == (pinned ? true : nil))
            #expect((home.projects + home.idle).first?.sleeping.map(\.name) == ["sleep"])
        }
        entry.linkedMembers[1].host.connection = .connected
        #expect(!CompanionHomeLayout.isIdle(entry) { _ in .init(idle: true) })
        entry.linkedMembers = [entry.linkedMembers[2]]
        #expect(!CompanionHomeLayout.isIdle(entry) { _ in nil })
        #expect(CompanionHomeLayout.isIdle(entry) { $0.projectID == "last" ? .init(idle: true) : nil })
    }

    @Test func aFinishedQuickAgentDoesNotKeepAProjectAwake() {
        var failed = agent("q", .failed, project: "p", quick: true)
        #expect(layout(entries([("p", [failed])]), shared: ["p": .init(idle: true)]).idle.isEmpty)
        failed.hasExited = true
        #expect(layout(entries([("p", [failed])]), shared: ["p": .init(idle: true)]).idle.count == 1)
    }
}

struct CompanionAgentFoldingTests {
    @Test func sleepingAndFinishedQuickAgentsFold() {
        let list = entries([("p1", [agent("awake", .working, activity: ago(minutes: 1)), agent("napping", .sleeping, activity: ago(minutes: 2)),
                                    agent("done", .completed, activity: ago(minutes: 3), quick: true), agent("quickRunning", .working, quick: true),
                                    agent("cancelled", .stopped, quick: true), agent("finishedDurable", .completed),
                                    agent("stoppedDurable", .stopped), agent("startingUp", .starting)])])
        let group = layout(list).projects[0]
        #expect(group.agents.map(\.name) == ["awake", "quickRunning", "finishedDurable", "startingUp"])
        #expect(group.sleeping.map(\.name) == ["napping", "stoppedDurable"])
        #expect(group.finishedQuick.map(\.name) == ["done", "cancelled"])
    }
}

struct CompanionIdentityTests {
    @Test func colorIdsMapToDesktopHex() {
        #expect(CompanionIdentityColor.rgb("emerald") == CompanionRGB(hex: "#10b981"))
        #expect(CompanionIdentityColor.rgb("#123456") == CompanionRGB(hex: "#123456"))
        #expect(CompanionIdentityColor.rgb("plaid") == nil)
        #expect(CompanionIdentityColor.rgb(nil) == nil)
    }

    @Test func dataURLDecodes() {
        #expect(CompanionIdentityColor.data(fromDataURL: "data:image/png;base64,aGk=") == Data("hi".utf8))
        #expect(CompanionIdentityColor.data(fromDataURL: "data:image/svg+xml,<svg/>") == nil)
        #expect(CompanionIdentityColor.data(fromDataURL: "https://example.com/a.png") == nil)
    }

    @MainActor @Test func catalogDecodesProjectAndAgentIdentity() {
        let reference = CompanionIconReference(host: "h", kind: .project, id: "p", version: "v1")
        let project = CompanionLiveService.project(.object(["name": .string("repo"), "displayName": .string("Website"), "color": .string("teal"), "emoji": .string("🌐")]),
                                                   id: "p", agents: [], icon: reference)
        #expect(project.name == "Website" && project.color == "teal" && project.emoji == "🌐" && project.icon == reference)
        var durable = agent("d")
        CompanionLiveService.applyIdentity(.object(["color": .string("rose"), "access": .string("auto")]), icon: reference, to: &durable)
        #expect(durable.color == "rose" && durable.access == .auto && durable.icon == reference)
        var quick = agent("q")
        CompanionLiveService.applyIdentity(.object(["access": .string("ask")]), icon: nil, to: &quick)
        #expect(quick.access == .ask && quick.color == nil)
    }
}

struct CompanionHomeRecentSessionTests {
    @Test func heldRanksAreReadOnceAndPreserveCatalogOrderForTies() {
        let items = ["new-1", "A-1", "B-1", "new-2", "A-2", "C-1", "B-2", "new-3"]
        var reads = 0
        let result = CompanionListHold.apply(items, order: ["gone", "B", "A", "B", "C"]) { item in
            reads += 1
            return String(item.prefix(1))
        }
        #expect(reads == items.count)
        #expect(result == ["B-1", "B-2", "A-1", "A-2", "C-1", "new-1", "new-2", "new-3"])
        #expect(CompanionListHold.apply(result, order: ["B", "A", "C"]) { String($0.prefix(1)) } == result)
        #expect(CompanionListHold.apply(items, order: [], id: \.self) == items)
        #expect(CompanionListHold.apply(["one"], order: ["one"], id: \.self) == ["one"])
    }

    @Test func holdKeepsAllFoldsAndTheFirstGroupForADuplicateProject() throws {
        let list = entries([("p1", [agent("active"), agent("sleeping", .sleeping), agent("done", .completed, quick: true)])])
        let visible = try #require(layout(list, sort: .custom).projects.first)
        var duplicate = visible
        duplicate.tree = .init(active: [], sleeping: [], finishedQuick: [])
        let snapshot = CompanionHomeLayout(projects: [visible], idle: [duplicate]).hold
        #expect(snapshot.projects == [visible.entry.orderKey, duplicate.entry.orderKey])
        #expect(snapshot.agents[visible.id]?.map(\.agentID) == ["active", "sleeping", "done"])
    }

    @Test func customAndAlphabeticalOrdersPreserveLinkedAndNameTies() {
        let names = ["Kit 10", "Kit 2", "Kit 2", "Kit 1"]
        var projects = entries([("a", []), ("b", []), ("c", []), ("d", [])])
        for i in projects.indices { projects[i].project.name = names[i] }
        projects[1].linkID = "shared"
        projects[2].linkID = "shared"
        let keys = ["removed", projects[1].orderKey, projects[0].orderKey, projects[1].orderKey]
        let custom = CompanionProjectOrdering.ordered(projects, sort: .custom, customOrder: keys, lastActivity: { _ in nil })
        #expect(custom.map(\.id.projectID) == ["b", "c", "a", "d"])
        let byName = CompanionProjectOrdering.ordered(projects, sort: .alphabetical, customOrder: [], lastActivity: { _ in nil })
        #expect(byName.map(\.id.projectID) == ["d", "b", "c", "a"])
        let agents = projects.map { project in
            var value = agent(project.project.id)
            value.name = project.project.name
            return value
        }
        let sorted = CompanionAgentOrdering.ordered(agents, sort: .alphabetical, lastActivity: \.lastActivity)
        #expect(sorted.map(\.id.agentID) == ["d", "b", "c", "a"])
    }

    @Test func heldRecentSkipsActivitySortingAndUpdatesLiveStatus() throws {
        let original = entries([("p1", [agent("a", activity: ago(minutes: 5)), agent("b", activity: ago(minutes: 1))])])
        let snapshot = layout(original).hold
        let changed = entries([("p1", [agent("a", .approval, activity: now), agent("b", activity: ago(minutes: 1)), agent("new", .working, activity: now)])])
        var projectReads = 0, agentReads = 0
        let result = CompanionHomeLayout.build(changed, sort: .recent, customOrder: [], hold: snapshot,
            shared: { _ in .init() }, projectActivity: { _ in projectReads += 1; return now },
            agentActivity: { _ in agentReads += 1; return now })
        #expect(projectReads == 0 && agentReads == 0, "A held Recent order must not rescan activity to sort")
        let group = try #require(result.projects.first)
        #expect(group.agents.map(\.name) == ["b", "a", "new"])
        #expect(group.agents[1].status == .approval)
        #expect(group.liveStatus == .approval, "Header status is computed once from the live group")
        #expect(layout(changed).projects[0].agents.map(\.name) == ["a", "new", "b"], "A new visible session takes a fresh Recent order")
    }

    @Test func heldProjectsAppendNewPeersAndDropRemovedOnes() {
        let original = entries([("first", [agent("a", project: "first", activity: ago(minutes: 1))]),
                                ("second", [agent("b", project: "second", activity: ago(minutes: 5))])])
        let snapshot = layout(original).hold
        let changed = entries([("second", [agent("b", project: "second", activity: now)]),
                               ("first", [agent("a", project: "first", activity: ago(minutes: 1))]),
                               ("new", [agent("c", project: "new", activity: now)])])
        #expect(layout(changed, hold: snapshot).projects.map(\.entry.project.id) == ["first", "second", "new"])
        #expect(layout(Array(changed.dropFirst()), hold: snapshot).projects.map(\.entry.project.id) == ["first", "new"])
    }

    @Test func nameAndCustomStillUseTheirExistingSortAndHelpersKeepTheirParent() {
        let list = entries([("p1", [agent("zed"), agent("Alma")])])
        #expect(layout(list, sort: .alphabetical).projects[0].agents.map(\.name) == ["Alma", "zed"])
        #expect(layout(list, sort: .custom).projects[0].agents.map(\.name) == ["zed", "Alma"])
        var helper = agent("helper", activity: now)
        helper.parentAgentID = "zed"
        let tree = CompanionAgentTree.build([agent("zed"), agent("Alma"), helper], sort: .recent,
            held: [agent("Alma").id, agent("zed").id], lastActivity: { _ in Issue.record("Held tree must not read recency"); return now })
        #expect(tree.active.map(\.agent.name) == ["Alma", "zed", "helper"])
        #expect(tree.active.last?.parentName == "zed")
    }
}
