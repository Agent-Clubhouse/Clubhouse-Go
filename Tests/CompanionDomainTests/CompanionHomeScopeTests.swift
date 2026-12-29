import Foundation
import Testing
import ClubhouseTransport
@testable import CompanionDomain

struct CompanionHomeScopeTests {
    private func host(_ id: String, connection: CompanionConnection = .connected) -> CompanionHost {
        .init(id: id, name: "\(id) Mac", endpoint: "", connection: connection,
              projects: [.init(id: "project", name: "\(id) project", agents: [
                .init(id: .init(hostID: id, projectID: "project", agentID: "river"),
                      name: "River", subtitle: "", status: .working)
              ])])
    }

    @Test func selectedDesktopProjectsAndSameNamedAgentsNeverLeakAcrossMachines() throws {
        let first = host("one"), second = host("two")
        let members = [first, second].map { CompanionProjectMember(host: $0, project: $0.projects[0]) }
        var merged = first.projects[0]
        merged.name = "Shared project"
        merged.agents = members.flatMap(\.project.agents)
        let entry = CompanionProjectEntry(host: first, project: merged, linkedMembers: members, linkID: "shared")
        for selected in ["one", "two"] {
            let scope = CompanionHomeScope(hosts: [first, second], selectedHostID: selected)
            let scoped = try #require(scope.projects([entry]).first)
            #expect(scoped.members.map(\.host.id) == [selected])
            #expect(scoped.project.agents.map(\.id.hostID) == [selected])
            #expect(scoped.id.hostID == selected)
            #expect(scoped.project.name == "Shared project")
            #expect(scoped.orderKey == entry.orderKey)
            #expect(scope.contains(scoped.project.agents[0].id))
            #expect(!scope.contains(.init(hostID: selected == "one" ? "two" : "one", projectID: "project", agentID: "river")))
        }
        #expect(CompanionHomeScope(hosts: [first, second], selectedHostID: nil).projects([entry]) == [entry])
    }

    @Test func multipleCopiesOnTheSelectedDesktopKeepTheirOwnTargetAndAgentOrder() throws {
        let first = host("one"), second = host("two")
        var extra = second.projects[0]
        extra.id = "other"
        extra.name = "Another copy"
        extra.agents[0].id.projectID = extra.id
        let members = [
            CompanionProjectMember(host: second, project: extra),
            .init(host: first, project: first.projects[0]),
            .init(host: second, project: second.projects[0])
        ]
        var merged = first.projects[0]
        merged.name = "Shared project"
        merged.agents = members.flatMap(\.project.agents)
        let shared = CompanionProjectEntry(host: first, project: merged, linkedMembers: members, linkID: "group")
        let solo = CompanionProjectEntry(host: second, project: second.projects[0])
        let scope = CompanionHomeScope(hosts: [first, second], selectedHostID: second.id)
        var listed = scope.projects([shared, solo])
        #expect(listed.count == 2 && listed.last == solo)
        let item = try #require(listed.first)
        #expect(item.id == members[0].id && item.orderKey == shared.orderKey)
        #expect(item.project.name == "Shared project")
        #expect(item.linkedMembers == [members[0], members[2]])
        #expect(item.project.agents.map(\.id) == [extra.agents[0].id, second.projects[0].agents[0].id])
        listed[0].project.agents.removeAll()
        #expect(shared.project.agents.count == 3 && extra.agents.count == 1)
    }

    @Test func offlineDesktopRemainsAValidScopeWithoutOperableAuthority() {
        let first = host("one"), offline = host("two", connection: .offline)
        let scope = CompanionHomeScope(hosts: [first, offline], selectedHostID: "two")
        #expect(scope.hosts.map(\.id) == ["two"])
        #expect(scope.hosts.allSatisfy { !$0.connection.canOperate })
        #expect(scope.impliedHostID == "two" && !scope.showsHostTags)
        let entries = [first, offline].map { CompanionProjectEntry(host: $0, project: $0.projects[0]) }
        #expect(scope.projects(entries).map(\.host.id) == ["two"])
    }

    @Test func disappearedSelectionImmediatelyFallsBackToAllAndOneDesktopHasImpliedContext() {
        let remaining = host("one")
        let scope = CompanionHomeScope(hosts: [remaining], selectedHostID: "removed")
        #expect(scope.selectedHostID == nil)
        #expect(scope.hosts == [remaining])
        #expect(scope.impliedHostID == "one")
        #expect(!scope.showsHostTags)
        #expect(CompanionHomeScope(hosts: [remaining, host("two")], selectedHostID: nil).showsHostTags)
    }

    @Test func connectionSummaryIncludesTwoDesktopDisconnectionButSuppressesSoleDesktopIdentity() {
        let first = host("one"), offline = host("two", connection: .offline)
        #expect(CompanionHomeSummary(hosts: [first, offline], needsYou: 0).connectionLabel == "1 of 2 computers connected")
        #expect(CompanionHomeSummary(hosts: [offline], needsYou: 0).connectionLabel == nil)
    }
    @Test func retainedExitedQuickAgentIsNotRenderedAgainAsLive() {
        var machine = host("one")
        machine.projects[0].agents[0].isQuick = true
        machine.projects[0].agents[0].hasExited = true
        let entry = CompanionProjectEntry(host: machine, project: machine.projects[0])
        let layout = CompanionHomeLayout.build([entry], sort: .recent, customOrder: [],
                                               projectActivity: { _ in nil }, agentActivity: { _ in nil })
        #expect((layout.projects + layout.idle).allSatisfy { $0.tree.all.isEmpty })
    }

}
