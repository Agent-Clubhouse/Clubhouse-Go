import Foundation
import ClubhouseTransport

/// The live counts in Home's scrolling summary header. Attention keeps the Needs you badge's request count.
struct CompanionHomeSummary: Equatable, Sendable {
    var working: Int
    var needsYou: Int
    var connected: Int
    var desktops: Int
    var isFreshening: Bool

    init(hosts: [CompanionHost], needsYou: Int) {
        // Cached agents on unavailable desktops describe the last snapshot, not live work.
        var working = 0, connected = 0
        for host in hosts where host.showsCurrentWork {
            connected += 1
            for project in host.projects {
                for agent in project.agents where agent.status == .working { working += 1 }
            }
            if host.dispatcherAgent?.status == .working { working += 1 }
        }
        self.working = working
        self.needsYou = needsYou
        self.connected = connected
        isFreshening = hosts.contains(where: \.isFreshening)
        desktops = hosts.count
    }

    var workingLabel: String { "\(working) working" }
    var attentionLabel: String { "\(needsYou) \(needsYou == 1 ? "needs" : "need") you" }
    /// Quiet, beside the counts: they're from before the reconnect that is under way.
    static let fresheningLabel = "Updating…"
    var connectionLabel: String? { desktops >= 3 || (desktops > 1 && connected < desktops) ? "\(connected) of \(desktops) computers connected" : nil }
    var accessibilityLabel: String { ([workingLabel, attentionLabel] + [isFreshening ? Self.fresheningLabel : nil, connectionLabel].compactMap { $0 }).joined(separator: ", ") }
}

/// Home's launch-lifetime desktop filter. It never mutates the store or command authority.
/// Linked copies are projected before layout so another machine's agents cannot leak into a scope.
struct CompanionHomeScope: Sendable {
    let allHosts: [CompanionHost]
    let selectedHostID: String?

    init(hosts: [CompanionHost], selectedHostID: String?) {
        allHosts = hosts
        self.selectedHostID = selectedHostID.flatMap { id in hosts.contains { $0.id == id } ? id : nil }
    }

    var hosts: [CompanionHost] {
        guard let selectedHostID else { return allHosts }
        return allHosts.filter { $0.id == selectedHostID }
    }
    var impliedHostID: String? { selectedHostID ?? (allHosts.count == 1 ? allHosts.first?.id : nil) }
    var showsHostTags: Bool { allHosts.count > 1 && selectedHostID == nil }
    func contains(_ target: CompanionTarget) -> Bool { selectedHostID == nil || target.hostID == selectedHostID }

    func projects(_ entries: [CompanionProjectEntry]) -> [CompanionProjectEntry] {
        guard let selectedHostID else { return entries }
        return entries.compactMap { entry in
            if entry.linkedMembers.isEmpty { return entry.host.id == selectedHostID ? entry : nil }
            let members = entry.linkedMembers.filter { $0.host.id == selectedHostID }
            guard let first = members.first else { return nil }
            var project = first.project
            project.name = entry.project.name
            for member in members.dropFirst() { project.agents += member.project.agents }
            // Keep linkID/orderKey stable while the command target follows the selected copy.
            return .init(host: first.host, project: project, linkedMembers: members, linkID: entry.linkID)
        }
    }
}

/// One project's pins, mark and idle flag, as the desktop shares them (`projectState` v1). `idle` is the
/// desktop's own rule, so the phone uses it as sent instead of working it out.
struct CompanionProjectState: Sendable, Equatable {
    var pinned = false
    var inactive = false
    var idle = false
    var linked = false
    var lastActivity: Date?

    /// One entry of the snapshot's `projectState`, or a command's result. Nil when it isn't an object.
    init?(json: AnnexJSON?) {
        guard let json, case .object = json else { return nil }
        pinned = json["pinned"].boolValue
        linked = json["linked"].boolValue
        inactive = json["inactive"].boolValue
        idle = json["idle"].boolValue
        lastActivity = json["lastActivityAt"].flatMap(CompanionTimestamp.date(from:))
    }
    init(pinned: Bool = false, inactive: Bool = false, idle: Bool = false, lastActivity: Date? = nil, linked: Bool = false) {
        self.pinned = pinned; self.inactive = inactive; self.idle = idle; self.lastActivity = lastActivity; self.linked = linked
    }

    /// The snapshot's `projectState`, by project id. Nil when the desktop didn't send it.
    static func map(from json: AnnexJSON?) -> [String: CompanionProjectState]? {
        guard case .object(let entries)? = json else { return nil }
        return entries.compactMapValues { CompanionProjectState(json: $0) }
    }

    /// What the phone shows while a change is on its way, following the desktop's rules:
    /// a pinned project is never idle, and marking active clears the mark and counts as activity now.
    func with(pinned: Bool? = nil, inactive: Bool? = nil, now: Date = Date()) -> Self {
        var next = self
        if let pinned { next.pinned = pinned; if pinned { next.idle = false; if next.linked { next.inactive = false } } }
        if let inactive {
            next.inactive = inactive && !(next.linked && next.pinned)
            if inactive { next.idle = !next.pinned } else { next.idle = false; next.lastActivity = now }
        }
        return next
    }
}

/// One session-only offline disclosure label. Missing catalog counts remain unknown.
struct CompanionHomeOfflineMachineSummary: Equatable, Sendable {
    let name: String
    let lastSeen: Date?
    let agentCount: Int?

    var text: String { text(now: Date()) }
    func text(now: Date) -> String {
        let seen = lastSeen.flatMap { $0.timeIntervalSinceReferenceDate.isFinite ? $0 : nil }
        let state = seen.map { "offline, seen \(CompanionFinishedRun.ago($0, now: now))" } ?? "not connected"
        let count = agentCount.map { " · \($0) agent\($0 == 1 ? "" : "s")" } ?? ""
        return "\(name) \(state)\(count)"
    }
}

/// One Home group's live activity and stable recorded recency, aggregated across linked copies.
/// Unavailable (including synchronizing) hosts contain cached state, never live work. A
/// connected report remains authoritative until its connection changes; no age timer expires
/// a legitimately long-running turn. Recency never reads live conversation/tool timestamps.
struct CompanionHomeProjectActivity: Equatable, Sendable {
    let isRunning: Bool
    let lastActivity: Date?

    init(entry: CompanionProjectEntry, recordedProjectActivity: (CompanionProjectTarget) -> Date?) {
        var running = false
        var latest: Date?
        func record(_ date: Date?) {
            guard let date, date.timeIntervalSinceReferenceDate.isFinite else { return }
            if let latest, latest >= date { return }
            latest = date
        }
        for member in entry.members {
            record(recordedProjectActivity(member.id))
            let live = member.host.showsCurrentWork
            // Offline and exited agents still contribute recorded dates.
            for agent in member.project.agents {
                record(agent.lastActivity)
                record(agent.turnStartedAt)
                if live, !running, !CompanionFinishedRuns.hasFinished(agent), CompanionHomeLayout.isAwake(agent) {
                    running = true
                }
            }
        }
        isRunning = running
        lastActivity = latest
    }

    /// Recent ranks any-member running first, then max recorded recency; ties keep catalog order.
    static func ordered(_ entries: [CompanionProjectEntry],
                        recordedProjectActivity: (CompanionProjectTarget) -> Date?) -> [CompanionProjectEntry] {
        CompanionProjectOrdering.newestFirst(entries) { entry in
            let activity = Self(entry: entry, recordedProjectActivity: recordedProjectActivity)
            return (activity.isRunning, activity.lastActivity)
        }
    }
}

/// One project on Home: its agents in order, with sleeping agents and finished quick agents folded away.
struct CompanionProjectGroup: Identifiable, Sendable, Equatable {
    var entry: CompanionProjectEntry
    var isPinned: Bool
    var isIdle: Bool
    /// Awake agents and anything else that isn't folded, in the Home sort.
    var tree: CompanionAgentTree
    /// Already computed from this group's live members; the header never re-scans recorded recency.
    var liveStatus: CompanionAgentStatus? = nil
    var agents: [CompanionAgent] { tree.active.map(\.agent) }
    /// Durable agents that are asleep: "N sleeping".
    var sleeping: [CompanionAgent] { tree.sleeping.map(\.agent) }
    /// Quick agents that have finished their task: "N finished quick agents".
    var finishedQuick: [CompanionAgent] { tree.finishedQuick.map(\.agent) }
    var id: CompanionProjectTarget { entry.id }

    fileprivate var agentOrder: [CompanionTarget] {
        var ids: [CompanionTarget] = []
        ids.reserveCapacity(tree.active.count + tree.sleeping.count + tree.finishedQuick.count)
        for rows in [tree.active, tree.sleeping, tree.finishedQuick] {
            for row in rows { ids.append(row.id) }
        }
        return ids
    }
}

/// The order a list was in when the person started touching it. While held, rows keep their place and
/// anything new goes after them, so a changing Recent order doesn't move a row under a finger.
struct CompanionListHold: Sendable, Equatable {
    var projects: [String]
    var agents: [CompanionProjectTarget: [CompanionTarget]]

    static func apply<T, ID: Hashable>(_ items: [T], order: [ID], id: (T) -> ID) -> [T] {
        guard items.count > 1, !order.isEmpty else { return items }
        let rank = Dictionary(order.enumerated().lazy.map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        // Compute each ID once. The stable sort keeps duplicate IDs and new peers
        // in catalog order, including when the saved order itself has duplicates.
        let ranks = items.map { rank[id($0)] ?? order.count }
        guard ranks.indices.dropFirst().contains(where: { ranks[$0 - 1] > ranks[$0] }) else { return items }
        return items.indices.sorted { ranks[$0] < ranks[$1] }.map { items[$0] }
    }
}

/// Home's project list, as in the desktop sidebar: pinned projects first, then the rest in the chosen
/// sort, then everything idle folded into one "N idle projects" section. Pins and idle flags are the desktop's (`shared`).
struct CompanionHomeLayout: Sendable, Equatable {
    var projects: [CompanionProjectGroup]
    var idle: [CompanionProjectGroup]

    var hold: CompanionListHold {
        let all = [projects, idle].joined()
        return .init(projects: all.map(\.entry.orderKey),
                     agents: Dictionary(all.lazy.map { ($0.id, $0.agentOrder) }, uniquingKeysWith: { first, _ in first }))
    }

    static func build(_ entries: [CompanionProjectEntry], sort: CompanionProjectSort, customOrder: [String],
                      hold: CompanionListHold? = nil,
                      shared: (CompanionProjectTarget) -> CompanionProjectState? = { _ in nil },
                      projectActivity: (CompanionProjectTarget) -> Date?, agentActivity: (CompanionAgent) -> Date?) -> Self {
        let ordered: [CompanionProjectEntry]
        if sort == .recent, let hold {
            // Recent is a visible-session snapshot. New peers append in catalog order;
            // no history or project-activity scan is needed to re-sort the held peers.
            ordered = CompanionListHold.apply(entries, order: hold.projects, id: \.orderKey)
        } else {
            let sorted = sort == .recent
                ? CompanionHomeProjectActivity.ordered(entries, recordedProjectActivity: projectActivity)
                : CompanionProjectOrdering.ordered(entries, sort: sort, customOrder: customOrder, lastActivity: projectActivity)
            ordered = hold.map { CompanionListHold.apply(sorted, order: $0.projects, id: \.orderKey) } ?? sorted
        }
        var pinned: [CompanionProjectGroup] = [], active: [CompanionProjectGroup] = [], idle: [CompanionProjectGroup] = []
        for entry in ordered {
            let live = liveAgents(entry)
            let tree = CompanionAgentTree.build(live, sort: sort, held: hold?.agents[entry.id], lastActivity: agentActivity)
            let flags = projectFlags(entry, shared: shared)
            let idleNow = flags.idle && !live.contains(where: { isAwake($0) })
            let group = CompanionProjectGroup(entry: entry, isPinned: flags.pinned, isIdle: idleNow,
                                              tree: tree, liveStatus: liveStatus(live))
            if flags.pinned { pinned.append(group) } else if idleNow { idle.append(group) } else { active.append(group) }
        }
        return .init(projects: pinned + active, idle: idle)
    }

    private static let statusOrder: [CompanionAgentStatus] = [.approval, .waiting, .failed, .working, .starting, .idle, .completed, .sleeping, .stopped]

    private static func liveStatus(_ agents: [CompanionAgent]) -> CompanionAgentStatus? {
        var best = Int.max
        var status: CompanionAgentStatus?
        for agent in agents {
            let rank = statusOrder.firstIndex(of: agent.status) ?? statusOrder.count
            if rank < best {
                best = rank
                status = agent.status
                if rank == 0 { break }
            }
        }
        return status
    }

    private static func liveAgents(_ entry: CompanionProjectEntry) -> [CompanionAgent] {
        if entry.linkedMembers.isEmpty {
            guard entry.host.showsCurrentWork else { return [] }
            var agents = entry.project.agents
            agents.removeAll { CompanionFinishedRuns.hasFinished($0) }
            return agents
        }
        // Exclude exited agents before copying across linked projects.
        var live: [CompanionAgent] = []
        for member in entry.linkedMembers where member.host.showsCurrentWork {
            let agents = member.project.agents
            if agents.contains(where: { CompanionFinishedRuns.hasFinished($0) }) {
                for agent in agents where !CompanionFinishedRuns.hasFinished(agent) { live.append(agent) }
            } else if live.isEmpty {
                live = agents
            } else {
                live += agents
            }
        }
        return live
    }

    /// Read every member once, including offline copies, to keep all shared state observed.
    private static func projectFlags(_ entry: CompanionProjectEntry, shared: (CompanionProjectTarget) -> CompanionProjectState?)
        -> (pinned: Bool, idle: Bool) {
        var pinned = false, idle = true
        func include(_ id: CompanionProjectTarget) {
            let state = shared(id)
            if state?.pinned == true { pinned = true }
            if state?.idle != true { idle = false }
        }
        if entry.linkedMembers.isEmpty { include(entry.id) }
        else { for member in entry.linkedMembers { include(member.id) } }
        return (pinned, idle && !pinned)
    }

    /// Menus need only the first awake agent, without building the list for a tree.
    static func isIdle(_ entry: CompanionProjectEntry, shared: (CompanionProjectTarget) -> CompanionProjectState?) -> Bool {
        guard projectFlags(entry, shared: shared).idle else { return false }
        func running(_ agents: [CompanionAgent]) -> Bool {
            agents.contains { !CompanionFinishedRuns.hasFinished($0) && isAwake($0) }
        }
        if entry.linkedMembers.isEmpty { return !entry.host.showsCurrentWork || !running(entry.project.agents) }
        return !entry.linkedMembers.contains { $0.host.showsCurrentWork && running($0.project.agents) }
    }

    /// Running in any way, idle between turns included: the desktop's `running`.
    static func isAwake(_ agent: CompanionAgent) -> Bool { ![.sleeping, .completed, .stopped].contains(agent.status) }
    /// Durable agents the status dot shows as Sleeping (asleep, or stopped).
    static func isSleeping(_ agent: CompanionAgent) -> Bool { !agent.isQuick && agent.status.dot == .sleeping }
    static func isFinishedQuick(_ agent: CompanionAgent) -> Bool { agent.isQuick && (agent.status == .completed || agent.status == .stopped) }
}

/// Desktop identity colors (Clubhouse `AGENT_COLORS`). Projects and agents send the id; a hex is taken as is.
enum CompanionIdentityColor {
    static let palette: [String: String] = [
        "indigo": "#6366f1", "emerald": "#10b981", "amber": "#f59e0b", "rose": "#f43f5e",
        "cyan": "#06b6d4", "violet": "#8b5cf6", "orange": "#f97316", "teal": "#14b8a6"
    ]
    static func rgb(_ value: String?) -> CompanionRGB? {
        guard let value, !value.isEmpty else { return nil }
        return CompanionRGB(hex: palette[value] ?? value)
    }

    /// Agents use getAgentColorHex: only palette ids are accepted, with indigo for nil or unknown.
    /// Keep rgb's optional/hex behavior for project faces.
    static func agentRGB(_ value: String?) -> CompanionRGB {
        CompanionRGB(hex: palette[value ?? ""] ?? "#6366f1")!
    }

    /// The bytes of a base64 `data:` URL, as the snapshot's `projectIcons` and `agentIcons` send them.
    static func data(fromDataURL value: String?) -> Data? {
        guard let value, value.hasPrefix("data:"), let comma = value.firstIndex(of: ","),
              value[..<comma].hasSuffix(";base64") else { return nil }
        return Data(base64Encoded: String(value[value.index(after: comma)...]))
    }
}
