import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

@Suite @MainActor struct CompanionLinkedProjectTests {
    private let a = "AA:AA:AA:AA:AA:AA:AA:AA:AA:AA:AA:AA:AA:AA:AA:AA"
    private let b = "bb:bb:bb:bb:bb:bb:bb:bb:bb:bb:bb:bb:bb:bb:bb:bb"

    private func host(_ id: String, projectID: String = "app", name: String = "App") -> CompanionHost {
        .init(id: id, name: id == a ? "Studio" : "Laptop", endpoint: "", connection: .connected, projects: [
            .init(id: projectID, name: name, agents: [
                .init(id: .init(hostID: id, projectID: projectID, agentID: "parent"), name: "River", subtitle: "", status: .approval),
                .init(id: .init(hostID: id, projectID: projectID, agentID: "helper"), name: "Juniper", subtitle: "", status: .working, parentAgentID: "parent")
            ])
        ])
    }

    private func link(_ refs: [(String, String)], id: String = "accepted", name: String? = nil) -> AnnexProjectLinks.Group {
        .init(id: id, projects: refs.map { .init(machine: $0.0.lowercased(), projectId: $0.1) }, name: name)
    }

    @Test func groupsOnlyQualifiedReferencesAndKeepsAgentIdentityAndTreesMachineScoped() throws {
        let hosts = [host(a), host(b), host("unknown")]
        let entries = CompanionProjectCatalog(hosts: hosts, links: [link([(a, "app"), (b, "app")], name: "Shared app")]).entries
        #expect(entries.count == 2)
        let group = try #require(entries.first)
        #expect(group.project.name == "Shared app")
        #expect(group.members.map(\.host.id) == [a, b])
        #expect(Set(group.project.agents.map(\.id)).count == 4)
        let tree = CompanionAgentTree.build(group.project.agents, sort: .custom, lastActivity: { _ in nil })
        #expect(tree.active.map(\.depth) == [0, 1, 0, 1])
        #expect(tree.active.filter { $0.depth == 0 }.map(\.rollup.count) == [1, 1])
        #expect(entries.last?.host.id == "unknown")
    }

    @Test func duplicateNamesDoNotLinkAndMissingReferencesDisappearWithoutBrokenEntries() {
        let links = [link([(a, "app"), (b, "app"), ("unpaired", "app"), (a, "missing")])]
        #expect(CompanionProjectCatalog(hosts: [host(a), host(b)], links: []).entries.count == 2)
        let group = CompanionProjectCatalog(hosts: [host(a), host(b)], links: links).entries
        #expect(group.count == 1 && group.first?.project.name == "App")
        #expect(group.first?.members.count == 2)
        let removedMachine = CompanionProjectCatalog(hosts: [host(a)], links: links).entries
        #expect(removedMachine.count == 1 && removedMachine.first?.isLinked == false)
        let removedProject = CompanionProjectCatalog(hosts: [host(a), host(b, projectID: "other")], links: links).entries
        #expect(removedProject.count == 2 && removedProject.allSatisfy { !$0.isLinked })
    }

    @Test func duplicateTargetsKeepTheFirstProjectAndOnlyLinksFoldMachineCase() throws {
        var studio = host(a, name: "First")
        studio.projects.append(.init(id: "app", name: "Repeated", agents: []))
        studio.projects.append(.init(id: "App", name: "Different project", agents: []))
        let hosts = [studio, host(a.lowercased(), name: "Other desktop"), host(b, name: "Leader")]
        let first = CompanionProjectTarget(hostID: a, projectID: "app")
        let other = CompanionProjectTarget(hostID: a.lowercased(), projectID: "app")
        let plain = CompanionProjectCatalog(hosts: hosts)
        #expect(plain.entries.map(\.project.name) == ["First", "Different project", "Other desktop", "Leader"])
        #expect(plain.entry(containing: first)?.project.name == "First")

        let linked = CompanionProjectCatalog(hosts: hosts, links: [link([(b, "app"), (a, "app"), (a, "app")])])
        #expect(linked.entries.map(\.project.name) == ["Leader", "Different project", "Other desktop"])
        let group = try #require(linked.entry(containing: first))
        #expect(group.members.map(\.project.name) == ["Leader", "First"])
        #expect(group.project.agents.map(\.id.hostID) == [b, b, a, a])
        #expect(linked.entry(containing: other)?.project.name == "Other desktop")
        #expect(linked.entry(containing: group.id) == group)
    }

    @Test func membersOnOneMachineKeepDistinctProjectLabels() throws {
        var studio = host(a)
        studio.projects.append(.init(id: "docs", name: "Docs", agents: []))
        let entries = CompanionProjectCatalog(hosts: [studio, host(b)], links: [
            link([(a, "app"), (a, "docs"), (b, "app")])
        ]).entries
        let group = try #require(entries.first)
        #expect(entries.count == 1)
        #expect(group.members.map { group.label(for: $0) } == ["Studio · App", "Studio · Docs", "Laptop"])
    }

    @Test func unlinkAndMembershipReplacementSplitCleanlyAndTruncationLeavesOmittedProjectsUnlinked() {
        let store = CompanionStore(service: CompanionPreviewService())
        var hosts = [host(a), host(b), host("third")]
        hosts[0].canControl = true
        hosts[0].projectLinks = .init(projectLinks: [link([(a, "app"), (b, "app")])], projectLinksTruncated: true)
        store.apply(.hosts(hosts))
        #expect(store.projectEntries.count == 2)
        #expect(store.projectEntry(containing: .init(hostID: b, projectID: "app"))?.members.count == 2)
        #expect(store.attentionItems().filter { [a, b].contains($0.agent.id.hostID) }.allSatisfy { $0.projectName == "App" })
        let attention = store.attentionProjects(store.attentionItems())
        #expect(attention.count == 2 && attention.first?.items.count == 2)
        hosts[0].projectLinks = .init(projectLinks: [link([(a, "app"), ("third", "app")], id: "manual", name: "Manual")])
        store.apply(.hosts(hosts))
        #expect(store.projectEntry(containing: .init(hostID: b, projectID: "app"))?.isLinked == false)
        #expect(store.projectEntry(containing: .init(hostID: a, projectID: "app"))?.project.name == "Manual")
        #expect(store.reviewEntries.first { $0.id.hostID == a }?.projectName == "Manual")
        hosts[0].projectLinks = .init(projectLinks: [])
        store.apply(.hosts(hosts))
        #expect(store.projectEntries.count == 3 && store.projectEntries.allSatisfy { !$0.isLinked })
    }

    @Test func scopedMemberKeepsItsCapturedGroupWhileLiveLookupTracksReorderUnlinkAndRemoval() throws {
        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.shutdown() }
        var hosts = [host(a), host(b), host("third")]
        let leader = CompanionProjectTarget(hostID: b, projectID: "app")
        let copy = CompanionProjectTarget(hostID: a, projectID: "app")
        hosts[0].canControl = true
        // The first desktop in the catalog is the second member in link order.
        hosts[0].projectLinks = .init(projectLinks: [link([(b, "app"), (a, "app")], name: "Together")])
        store.apply(.hosts(hosts))
        let frozen = store.projectCatalog
        let scoped = CompanionHomeScope(hosts: hosts, selectedHostID: a).projects(frozen.entries)
        let row = try #require(scoped.first)
        #expect(row.id == copy && !row.isLinked)
        #expect(frozen.entry(containing: row.id)?.id == leader)
        let waiting = store.homeAttentionItems()
        #expect(store.attentionProjects(waiting).first?.items.map(\.agent.id.hostID) == [a, b])

        hosts.reverse()
        store.apply(.hosts(hosts))
        #expect(store.projectEntries.last?.id == leader)
        #expect(store.projectEntry(containing: copy)?.id == leader)
        hosts[2].projectLinks = .init(projectLinks: [])
        store.apply(.hosts(hosts))
        #expect(store.projectEntry(containing: copy)?.id == copy)
        #expect(store.projectEntry(containing: leader)?.isLinked == false)
        #expect(store.resolveProjectActionEntry(containing: copy, expectedLinkID: row.linkID) == nil)
        hosts.removeLast()
        store.apply(.hosts(hosts))
        #expect(store.projectEntry(containing: copy) == nil)
        // A request outside the current project catalog still gets its own section.
        let fallback = try #require(store.attentionProjects(waiting).first)
        #expect(fallback.id == copy && fallback.name == "Together")
        #expect(fallback.items.map(\.agent.id.hostID) == [a])
        #expect(frozen.entry(containing: copy)?.project.name == "Together")
        #expect(frozen.entry(containing: leader)?.members.map(\.id) == [leader, copy])
    }

    @Test func usesOneCapableConnectedReplicaNeverAUnionAndFailsOverWithoutResurrectingRemovedLinks() {
        let store = CompanionStore(service: CompanionPreviewService())
        var hosts = [host(a), host(b)]
        for index in hosts.indices { hosts[index].canControl = true }
        hosts[0].projectLinks = .init(projectLinks: [])
        hosts[1].projectLinks = .init(projectLinks: [link([(a, "app"), (b, "app")])])
        store.apply(.hosts(hosts))
        #expect(store.projectEntries.count == 2, "The selected source's empty replacement wins over a stale replica")
        store.apply(.hosts(hosts.reversed()))
        #expect(store.projectEntries.count == 2, "Reordering hosts does not switch a healthy source")
        hosts[0].connection = .offline
        store.apply(.hosts(hosts))
        #expect(store.projectEntries.count == 1, "Another connected member supplies the complete set")
        hosts[0].connection = .connected
        hosts[0].projectLinks = .init(projectLinks: [link([(a, "app"), (b, "app")])])
        hosts[1].projectLinks = .init(projectLinks: [])
        store.apply(.hosts(hosts))
        #expect(store.projectEntries.count == 2, "A later event from the current source replaces, not unions")
        hosts[1].canControl = false
        hosts[0].canControl = false
        store.apply(.hosts(hosts))
        #expect(store.projectEntries.count == 2, "A computer this device can't control supplies no linking information")
    }

    @Test func malformedOverlappingGroupsNeverDuplicateOrTransitivelyMergeProjects() {
        let entries = CompanionProjectCatalog(hosts: [host(a), host(b), host("third")], links: [
            link([(a, "app"), (b, "app")]),
            link([(b, "app"), ("third", "app")], id: "invalid-overlap")
        ]).entries
        #expect(entries.count == 2)
        #expect(entries.first?.members.map(\.host.id) == [a, b])
        #expect(entries.last?.isLinked == false)
    }

    @Test func homeUsesAllMembersActivityAndPinStateAndOnlyIdlesWhenEveryMemberIsIdle() throws {
        var hosts = [host(a), host(b)]
        for index in hosts.indices {
            for agent in hosts[index].projects[0].agents.indices { hosts[index].projects[0].agents[agent].status = .sleeping }
        }
        let entries = CompanionProjectCatalog(hosts: hosts, links: [link([(a, "app"), (b, "app")])]).entries
        let group = try #require(entries.first)
        let layout = CompanionHomeLayout.build(entries, sort: .recent, customOrder: [],
                                               shared: { .init(pinned: $0.hostID == self.b, idle: $0.hostID == self.a) },
                                               projectActivity: { _ in nil }, agentActivity: { _ in nil })
        #expect(layout.projects.count == 1 && layout.projects.first?.isPinned == true)
        #expect(layout.idle.isEmpty)
        let mixed = CompanionHomeLayout.build(entries, sort: .custom, customOrder: [],
                                              shared: { .init(idle: $0.hostID == self.a) },
                                              projectActivity: { _ in nil }, agentActivity: { _ in nil })
        #expect(mixed.projects.count == 1 && mixed.idle.isEmpty)
        let idle = CompanionHomeLayout.build(entries, sort: .custom, customOrder: [],
                                             shared: { _ in .init(idle: true) },
                                             projectActivity: { _ in nil }, agentActivity: { _ in nil })
        #expect(idle.projects.isEmpty && idle.idle.count == 1)
        let ordered = CompanionProjectOrdering.ordered([.init(host: host("third"), project: .init(id: "other", name: "Other", agents: [])), group],
                                                       sort: .recent, customOrder: [], lastActivity: {
            $0.hostID == b ? Date(timeIntervalSince1970: 100) : nil
        })
        #expect(ordered.first?.isLinked == true, "Activity on the second machine sorts the whole project")
    }
}

@Suite @MainActor struct CompanionProjectLinksStreamTests {
    @Test func snapshotsAndSequencedReplayEventsReplaceIncludingEmptyAndMissingSnapshots() async throws {
        let harness = try await LiveServiceHarness.start { transport in
            await transport.setCapability("projectLinks", .object([
                "version": .integer(1), "snapshotField": .string("projectLinks"), "event": .string("project-links:changed")
            ]))
        }
        defer { harness.stop() }
        let linked: AnnexJSON = .array([.object(["id": .string("group"), "projects": .array([
            .object(["machine": .string(LiveServiceHarness.hostID), "projectId": .string("project")]),
            .object(["machine": .string("other"), "projectId": .string("project")])
        ])])])
        await harness.transport.emit(harness.snapshotEvent(["projectLinks": linked, "projectLinksTruncated": .bool(true)]))
        try await harness.waitUntil { harness.host?.projectLinks?.projectLinks.count == 1 }
        #expect(harness.host?.canControl == true)
        #expect(harness.host?.projectLinks?.projectLinksTruncated == true)
        await harness.transport.emit(.message(.init(type: "project-links:changed", payload: .object(["projectLinks": .array([])]), seq: 101, replayed: true)))
        try await harness.waitUntil { harness.host?.projectLinks?.projectLinks.isEmpty == true }
        #expect(harness.host?.projectLinks?.projectLinksTruncated == nil)
        await harness.transport.emit(.message(.init(type: "project-links:changed", payload: .object(["projectLinks": linked]), seq: 102)))
        try await harness.waitUntil { harness.host?.projectLinks?.projectLinks.count == 1 }
        await harness.transport.emit(harness.snapshotEvent([:]))
        try await harness.waitUntil { harness.host?.projectLinks == nil }
        await harness.transport.emit(harness.snapshotEvent(["projectLinks": .array([])]))
        try await harness.waitUntil { harness.host?.projectLinks?.projectLinks.isEmpty == true }
    }

    @Test func malformedReplacementSplitsAndExplainsTheFailure() async throws {
        let harness = try await LiveServiceHarness.start()
        defer { harness.stop() }
        await harness.transport.emit(harness.snapshotEvent(["projectLinks": .string("invalid")]))
        try await harness.waitUntil { harness.host?.projectLinksError != nil }
        #expect(harness.host?.projectLinks == nil)
        await harness.transport.emit(harness.snapshotEvent(["projectLinks": .array([])]))
        try await harness.waitUntil { harness.host?.projectLinks != nil && harness.host?.projectLinksError == nil }
    }
}
