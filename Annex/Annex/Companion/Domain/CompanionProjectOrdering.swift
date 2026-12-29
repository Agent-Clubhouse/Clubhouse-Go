import Foundation
import ClubhouseTransport

enum CompanionProjectSort: String, CaseIterable, Identifiable, Sendable {
    case recent, alphabetical, custom
    var id: Self { self }
    var label: String {
        switch self {
        case .recent: "Recent"
        case .alphabetical: "A–Z"
        case .custom: "Your order"
        }
    }
}

struct CompanionProjectEntry: Identifiable, Sendable, Equatable {
    var host: CompanionHost
    var project: CompanionProject
    var linkedMembers: [CompanionProjectMember] = []
    var linkID: String?
    var id: CompanionProjectTarget { .init(hostID: host.id, projectID: project.id) }
    var members: [CompanionProjectMember] {
        linkedMembers.isEmpty ? [.init(host: host, project: project)] : linkedMembers
    }
    var isLinked: Bool { linkedMembers.count > 1 }
    var machineNames: String { members.map(\.host.name).joined(separator: " · ") }
    var canSpawn: Bool { members.contains { $0.host.connection.canOperate && $0.host.canControl } }
    func label(for member: CompanionProjectMember) -> String {
        members.filter { $0.host.id == member.host.id }.count > 1 ? "\(member.host.name) · \(member.project.name)" : member.host.name
    }
    /// Stable key for persisting the phone's own order.
    var orderKey: String { linkID.map { "link:\($0)" } ?? CompanionProjectOrdering.key(id) }
}

struct CompanionProjectMember: Identifiable, Sendable, Equatable {
    var host: CompanionHost
    var project: CompanionProject
    var id: CompanionProjectTarget { .init(hostID: host.id, projectID: project.id) }
}

enum CompanionProjectOrdering {
    static func key(_ target: CompanionProjectTarget) -> String { "\(target.hostID)\u{1F}\(target.projectID)" }

    /// Recent sorts by last seen activity, projects with none keep desktop order after the rest.
    /// Your order follows `customOrder`; projects not in it yet go to the end in desktop order.
    static func ordered(_ entries: [CompanionProjectEntry], sort: CompanionProjectSort, customOrder: [String],
                        lastActivity: (CompanionProjectTarget) -> Date?) -> [CompanionProjectEntry] {
        switch sort {
        case .alphabetical:
            return alphabetical(entries, name: \.project.name)
        case .recent:
            return newestFirst(entries) { $0.members.compactMap { lastActivity($0.id) }.max() }
        case .custom:
            return CompanionListHold.apply(entries, order: customOrder, id: \.orderKey)
        }
    }

    /// Move indices during the stable sort, keeping equal names in catalog order.
    static func alphabetical<T>(_ items: [T], name: (T) -> String) -> [T] {
        let names = items.map(name)
        return items.indices.sorted { names[$0].localizedStandardCompare(names[$1]) == .orderedAscending }
            .map { items[$0] }
    }

    /// Most recent first. Items with no activity go last, and ties keep the given order.
    static func newestFirst<T>(_ items: [T], activity: (T) -> Date?) -> [T] {
        let dates = items.map(activity)
        return items.indices.sorted { lhs, rhs in
            switch (dates[lhs], dates[rhs]) {
            case let (a?, b?) where a != b: return a > b
            case (.some, nil): return true
            case (nil, .some): return false
            default: return lhs < rhs
            }
        }.map { items[$0] }
    }
}

/// Agents inside a project follow the Home sort, as in the desktop sidebar (#126): Recent is most
/// recent first, A–Z by name, and Your order keeps the desktop's order (agents aren't reordered here).
enum CompanionAgentOrdering {
    static func ordered(_ agents: [CompanionAgent], sort: CompanionProjectSort, lastActivity: (CompanionAgent) -> Date?) -> [CompanionAgent] {
        switch sort {
        case .recent: return CompanionProjectOrdering.newestFirst(agents, activity: lastActivity)
        case .alphabetical:
            return CompanionProjectOrdering.alphabetical(agents, name: \.name)
        case .custom: return agents
        }
    }
}

extension CompanionStore {
    var projectCatalog: CompanionProjectCatalog {
        // Register the catalog dependency even though the prebuilt cache itself is ignored by Observation.
        _ = projectCatalogRevision
        return cachedProjectCatalog
    }
    var projectEntries: [CompanionProjectEntry] { projectCatalog.entries }
    func projectEntry(containing target: CompanionProjectTarget) -> CompanionProjectEntry? {
        projectCatalog.entry(containing: target)
    }
    /// A render snapshot is display context, never command authority. Resolve again at the tap.
    func resolveProjectActionEntry(containing target: CompanionProjectTarget, expectedLinkID: String?, hostID: String? = nil) -> CompanionProjectEntry? {
        guard let current = projectEntry(containing: target), current.linkID == expectedLinkID else { return nil }
        guard let hostID else { return current }
        guard current.members.contains(where: { $0.host.id == hostID }) else { return nil }
        return CompanionHomeScope(hosts: hosts, selectedHostID: hostID).projects([current]).first
    }

    func projectName(for target: CompanionTarget) -> String? {
        if isDispatcher(target) { return CompanionDispatcher.name }
        return hostState(forHostID: target.hostID).projectNames[target.projectID]
    }
}
