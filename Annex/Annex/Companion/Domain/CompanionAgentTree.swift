import Foundation

/// Desktop `HelperRollup`: all descendants, excluding the parent. Needs/error wins over working.
struct CompanionHelperRollup: Sendable, Equatable {
    var count = 0
    var needs = 0
    var working = 0
    var dot: CompanionStatusDot? { needs > 0 ? .needsYou : working > 0 ? .working : nil }
    var label: String { "\(count) helper\(count == 1 ? "" : "s")" }
    var accessibilitySummary: String {
        var parts = [label]
        if needs > 0 { parts.append("\(needs) \(needs == 1 ? "needs" : "need") you") }
        if working > 0 { parts.append("\(working) working") }
        return parts.joined(separator: ", ")
    }
}

/// A preorder row keeps navigation flat while retaining the real depth, even beyond the phone's indent cap.
struct CompanionAgentTreeRow: Identifiable, Sendable, Equatable {
    var agent: CompanionAgent
    var depth: Int
    var parentName: String?
    var rollup: CompanionHelperRollup
    var id: CompanionTarget { agent.id }
}

/// Shared Home/project tree. The forest and subtree summaries take O(n) time and space, with no recursive
/// walks. Sorting happens before linking, so every sibling group follows the chosen order, and a helper's
/// activity never lifts its root. Quick agents remain independent roots.
struct CompanionAgentTree: Sendable, Equatable {
    var active: [CompanionAgentTreeRow]
    var sleeping: [CompanionAgentTreeRow]
    var finishedQuick: [CompanionAgentTreeRow]
    var all: [CompanionAgentTreeRow] { active + sleeping + finishedQuick }

    func visible(_ rows: [CompanionAgentTreeRow], collapsed: Set<CompanionTarget>) -> [CompanionAgentTreeRow] {
        guard !collapsed.isEmpty else { return rows }
        var hiddenBelow: Int?
        return rows.filter { row in
            if let depth = hiddenBelow, row.depth > depth { return false }
            hiddenBelow = row.rollup.count > 0 && collapsed.contains(row.id) ? row.depth : nil
            return true
        }
    }

    static func build(_ agents: [CompanionAgent], sort: CompanionProjectSort,
                      held: [CompanionTarget]? = nil, lastActivity: (CompanionAgent) -> Date?) -> Self {
        var ordered: [CompanionAgent]
        if sort == .recent, let held {
            ordered = CompanionListHold.apply(agents, order: held, id: \.id)
        } else {
            ordered = CompanionAgentOrdering.ordered(agents, sort: sort, lastActivity: lastActivity)
            if let held { ordered = CompanionListHold.apply(ordered, order: held, id: \.id) }
        }
        var byID: [CompanionTarget: Int] = [:]
        if ordered.contains(where: { !$0.isQuick && $0.parentAgentID != nil }) {
            byID.reserveCapacity(ordered.count)
            // Write the first occurrence last, so duplicate targets use the first non-quick agent.
            for index in ordered.indices.reversed() where !ordered[index].isQuick {
                byID[ordered[index].id] = index
            }
        }
        var parents = ordered.map { agent in
            agent.isQuick ? nil : agent.parentAgentID.flatMap {
                byID[CompanionTarget(hostID: agent.id.hostID, projectID: agent.id.projectID, agentID: $0)]
            }
        }
        // Each walk stamps the nodes it visits with its starting index. Seeing that stamp again
        // means we entered a cycle. Remove only its parent links, keeping any incoming children.
        var visitedFrom = Array(repeating: -1, count: ordered.count)
        for start in ordered.indices where visitedFrom[start] == -1 {
            var cursor: Int? = start
            while let index = cursor, visitedFrom[index] == -1 {
                visitedFrom[index] = start
                cursor = parents[index]
            }
            if var member = cursor, visitedFrom[member] == start {
                while let next = parents[member] {
                    parents[member] = nil
                    member = next
                }
            }
        }
        var children = Array(repeating: [Int](), count: ordered.count)
        var stack: [(index: Int, depth: Int)] = []
        for index in ordered.indices {
            if let parent = parents[index] { children[parent].append(index) } else { stack.append((index, 0)) }
        }
        stack.reverse()
        var preorder: [(index: Int, depth: Int)] = []
        preorder.reserveCapacity(ordered.count)
        while let item = stack.popLast() {
            preorder.append(item)
            for child in children[item.index].reversed() { stack.append((child, item.depth + 1)) }
        }
        var asleep = ordered.map { CompanionHomeLayout.isSleeping($0) }
        var rollups = Array(repeating: CompanionHelperRollup(), count: ordered.count)
        var sleepingCount = 0, finishedCount = 0
        for (index, _) in preorder.reversed() {
            guard let parent = parents[index] else {
                // A root's final rollup gives the whole fold size. Quick agents are independent roots.
                if asleep[index] { sleepingCount += 1 + rollups[index].count }
                else if CompanionHomeLayout.isFinishedQuick(ordered[index]) { finishedCount += 1 }
                continue
            }
            asleep[parent] = asleep[parent] && asleep[index]
            rollups[parent].count += 1 + rollups[index].count
            rollups[parent].needs += (ordered[index].status.needsYou ? 1 : 0) + rollups[index].needs
            rollups[parent].working += (ordered[index].status.dot == .working ? 1 : 0) + rollups[index].working
        }
        var tree = Self(active: [], sleeping: [], finishedQuick: [])
        tree.active.reserveCapacity(ordered.count - sleepingCount - finishedCount)
        tree.sleeping.reserveCapacity(sleepingCount)
        tree.finishedQuick.reserveCapacity(finishedCount)
        var inSleepingFold = false
        for (index, depth) in preorder {
            if depth == 0 { inSleepingFold = asleep[index] }
            let row = CompanionAgentTreeRow(agent: ordered[index], depth: depth,
                                            parentName: parents[index].map { ordered[$0].name }, rollup: rollups[index])
            if CompanionHomeLayout.isFinishedQuick(row.agent) { tree.finishedQuick.append(row) }
            else if inSleepingFold { tree.sleeping.append(row) }
            else { tree.active.append(row) }
        }
        return tree
    }

    /// Host-scoped lookup: an absent parent stays a root without a label. Flat views also name local parents.
    static func parentLines(hosts: [CompanionHost], includingLocal: Bool = false) -> [CompanionTarget: String] {
        var lines: [CompanionTarget: String] = [:]
        for host in hosts {
            // Only a helper needs this host's index. Keep the first parent's display fields, including quick agents.
            lazy var parents = Dictionary(host.projects.lazy.flatMap { project in
                project.agents.lazy.map { ($0.id.agentID, (name: $0.name, projectID: project.id, projectName: project.name)) }
            }, uniquingKeysWith: { first, _ in first })
            for project in host.projects {
                for helper in project.agents where !helper.isQuick {
                    guard let id = helper.parentAgentID, let parent = parents[id] else { continue }
                    if parent.projectID != project.id {
                        lines[helper.id] = "Helper of \(parent.name) in \(parent.projectName)"
                    } else if includingLocal {
                        lines[helper.id] = "Helper of \(parent.name)"
                    }
                }
            }
        }
        return lines
    }
}
