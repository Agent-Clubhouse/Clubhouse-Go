import ClubhouseTransport
import Foundation

/// One immutable generation. A scoped Home row can be any member of a link, so every
/// desktop/project pair points to the same unscoped entry, even in a frozen snapshot.
struct CompanionProjectCatalog: Equatable, Sendable {
    let entries: [CompanionProjectEntry]
    private let positions: [CompanionProjectTarget: Int]

    func entry(containing target: CompanionProjectTarget) -> CompanionProjectEntry? {
        guard let index = positions[target] else { return nil }
        return entries[index]
    }

    init(hosts: [CompanionHost] = [], links: [AnnexProjectLinks.Group] = []) {
        // Keep large Host/Member values out of nested generic flatMap/compactMap frames.
        // This runs when Store receives a catalog generation, never while a header builds its menu.
        let projectCount = hosts.reduce(0) { $0 + $1.projects.count }
        // Only links need a case-insensitive machine lookup. Keep the first match in catalog order.
        var catalog: [AnnexProjectLinks.Reference: (host: Int, project: Int)] = [:]
        if !links.isEmpty {
            catalog.reserveCapacity(projectCount)
            for (i, host) in hosts.enumerated() {
                let machine = host.id.lowercased()
                for (j, project) in host.projects.enumerated() {
                    let key = AnnexProjectLinks.Reference(machine: machine, projectId: project.id)
                    if catalog[key] == nil { catalog[key] = (i, j) }
                }
            }
        }
        var groups: [CompanionProjectTarget: Int] = [:]
        var linkedEntries: [CompanionProjectEntry] = []
        for link in links {
            var seen: Set<AnnexProjectLinks.Reference> = []
            var members: [CompanionProjectMember] = []
            for ref in link.projects {
                let key = AnnexProjectLinks.Reference(machine: ref.machine.lowercased(), projectId: ref.projectId)
                if seen.insert(key).inserted, let index = catalog[key] {
                    let host = hosts[index.host]
                    members.append(.init(host: host, project: host.projects[index.project]))
                }
            }
            // Desktop groups are disjoint. Never duplicate a project if a malformed replica overlaps them.
            guard members.count > 1, members.allSatisfy({ groups[$0.id] == nil }), let first = members.first else { continue }
            var project = first.project
            if let name = link.name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { project.name = name }
            project.agents = []
            project.agents.reserveCapacity(members.reduce(0) { $0 + $1.project.agents.count })
            for member in members { project.agents.append(contentsOf: member.project.agents) }
            let index = linkedEntries.count
            linkedEntries.append(.init(host: first.host, project: project, linkedMembers: members, linkID: link.id))
            for member in members { groups[member.id] = index }
        }
        var positions: [CompanionProjectTarget: Int] = [:]
        positions.reserveCapacity(projectCount)
        var result: [CompanionProjectEntry] = []
        result.reserveCapacity(projectCount)
        for host in hosts {
            for project in host.projects {
                let id = CompanionProjectTarget(hostID: host.id, projectID: project.id)
                guard positions[id] == nil else { continue }
                if let index = groups[id] {
                    let entry = linkedEntries[index]
                    for copy in entry.linkedMembers { positions[copy.id] = result.count }
                    result.append(entry)
                } else {
                    positions[id] = result.count
                    result.append(.init(host: host, project: project))
                }
            }
        }
        self.positions = positions
        entries = result
    }
}
