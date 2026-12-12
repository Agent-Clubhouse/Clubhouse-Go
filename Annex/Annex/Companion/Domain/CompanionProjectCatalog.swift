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
        var all: [CompanionProjectMember] = []
        var catalog: [AnnexProjectLinks.Reference: Int] = [:]
        for host in hosts {
            for project in host.projects {
                let key = AnnexProjectLinks.Reference(machine: host.id.lowercased(), projectId: project.id)
                if catalog[key] == nil { catalog[key] = all.count }
                all.append(.init(host: host, project: project))
            }
        }
        var groups: [CompanionProjectTarget: Int] = [:]
        var linkedEntries: [CompanionProjectEntry] = []
        for link in links {
            var seen: Set<AnnexProjectLinks.Reference> = []
            var members: [CompanionProjectMember] = []
            for ref in link.projects {
                let key = AnnexProjectLinks.Reference(machine: ref.machine.lowercased(), projectId: ref.projectId)
                if seen.insert(key).inserted, let index = catalog[key] { members.append(all[index]) }
            }
            // Desktop groups are disjoint. Never duplicate a project if a malformed replica overlaps them.
            guard members.count > 1, members.allSatisfy({ groups[$0.id] == nil }), let first = members.first else { continue }
            var project = first.project
            if let name = link.name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { project.name = name }
            project.agents = []
            for member in members { project.agents.append(contentsOf: member.project.agents) }
            let index = linkedEntries.count
            linkedEntries.append(.init(host: first.host, project: project, linkedMembers: members, linkID: link.id))
            for member in members { groups[member.id] = index }
        }
        var positions: [CompanionProjectTarget: Int] = [:]
        positions.reserveCapacity(all.count)
        var result: [CompanionProjectEntry] = []
        result.reserveCapacity(all.count)
        for member in all where positions[member.id] == nil {
            if let index = groups[member.id] {
                let entry = linkedEntries[index]
                for copy in entry.linkedMembers { positions[copy.id] = result.count }
                result.append(entry)
            } else {
                positions[member.id] = result.count
                result.append(.init(host: member.host, project: member.project))
            }
        }
        self.positions = positions
        entries = result
    }
}
