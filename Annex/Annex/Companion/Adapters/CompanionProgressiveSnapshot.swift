import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

/// The two-tier snapshot and its patches (`progressiveSnapshot` v1), as changes to the catalog a host last applied:
/// `projects`, `agents` by project, `quickAgents` and `agentsMeta`, the same shape a standard snapshot has.

/// A Tier 1 that was applied and still waits for its Tier 2.
nonisolated struct CompanionPendingTier2: Sendable {
    let snapshotID: String
    /// The `snapshotRevision` its Tier 1 was admitted as. A newer baseline makes this one's Tier 2 old.
    let revision: UUID
    /// Agents Tier 1 listed. What it said of them, and events since, is newer than Tier 2.
    let activeIDs: Set<String>
    /// The last event applied since. Continuing from it is safe only once Tier 2 is applied too.
    var point: AnnexResumePoint?
    /// Projects whose agents were read whole since, which is newer than Tier 2.
    var rereadProjects: Set<String> = []
    /// The whole catalog was read since. Tier 2 still brings everything else.
    var rereadCatalog = false
    /// Live updates received after Tier 1 supersede the corresponding fields of this snapshot.
    var themeChanged = false
    var projectLinksChanged = false
}

/// One agent or project that changed or was removed, in place of a whole snapshot.
nonisolated struct CompanionEntityPatch: Sendable, Equatable {
    enum Entity: Hashable, Sendable { case agent(project: String, id: String), project(String) }
    let entity: Entity
    /// Its whole new row; nil once removed.
    let row: AnnexJSON?

    /// Nil for a patch this version can't read, which leaves the catalog to be read again.
    init?(type: String, payload: AnnexJSON) {
        guard payload["patchVersion"]?.integer == 1, let projectID = payload["projectId"]?.string, !projectID.isEmpty else { return nil }
        let id: String, value: AnnexJSON?
        switch type {
        case "agent:updated":
            guard let agentID = payload["agentId"]?.string, !agentID.isEmpty else { return nil }
            entity = .agent(project: projectID, id: agentID); id = agentID; value = payload["agent"]
        case "project:updated":
            entity = .project(projectID); id = projectID; value = payload["project"]
        default: return nil
        }
        if payload["deleted"].boolValue { row = nil; return }
        guard case .object? = value, value?["id"]?.string == id else { return nil }
        row = value
    }

    func applied(to catalog: AnnexJSON) -> AnnexJSON {
        guard case .object(var object) = catalog else { return catalog }
        var agents = object["agents"].objectValue, meta = object["agentsMeta"].objectValue
        switch entity {
        case .agent(let projectID, let id):
            var rows = agents[projectID].arrayValue
            let index = rows.firstIndex { $0["id"]?.string == id }
            if let row {
                if let index { rows[index] = row } else { rows.append(row) }
            } else if let index { rows.remove(at: index) }
            agents[projectID] = .array(rows)
            // From before this row, which has its own.
            meta.removeValue(forKey: id)
        case .project(let id):
            var projects = object["projects"].arrayValue
            let index = projects.firstIndex { $0["id"]?.string == id }
            if let row {
                if let index { projects[index] = row } else { projects.append(row) }
                // Its agents follow as patches of their own.
                if agents[id] == nil { agents[id] = .array([]) }
            } else {
                if let index { projects.remove(at: index) }
                var removed = agents.removeValue(forKey: id).arrayValue
                if case .object(var quick)? = object["quickAgents"] {
                    removed += quick.removeValue(forKey: id).arrayValue
                    object["quickAgents"] = .object(quick)
                }
                for agent in removed { if let agentID = agent["id"]?.string { meta.removeValue(forKey: agentID) } }
            }
            object["projects"] = .array(projects)
        }
        object["agents"] = .object(agents)
        if object["agentsMeta"] != nil { object["agentsMeta"] = .object(meta) }
        return .object(object)
    }
}

/// What arrived since a catalog was built, in order: applied again to one that was being read or sent meanwhile.
nonisolated struct CompanionCatalogPatches: Sendable {
    private var statuses: [String: (sequence: UInt64, fields: [String: AnnexJSON])] = [:]
    private var entities: [CompanionEntityPatch.Entity: (sequence: UInt64, patch: CompanionEntityPatch)] = [:]
    /// Recreating a project replaces its row, but must still clear its previous agents from an older read.
    private var projectDeletions: [String: (sequence: UInt64, patch: CompanionEntityPatch)] = [:]

    mutating func note(status fields: [String: AnnexJSON], agentID: String, sequence: UInt64) { statuses[agentID] = (sequence, fields) }
    mutating func note(_ patch: CompanionEntityPatch, sequence: UInt64) {
        switch patch.entity {
        case .agent(_, let id): statuses.removeValue(forKey: id) // the row has a newer one
        case .project(let id) where patch.row == nil:
            entities = entities.filter { if case .agent(id, _) = $0.key { false } else { true } }
            entities.removeValue(forKey: patch.entity)
            projectDeletions[id] = (sequence, patch)
            return
        case .project: break
        }
        entities[patch.entity] = (sequence, patch)
    }
    mutating func forgetStatus(agentID: String) { statuses.removeValue(forKey: agentID) }
    /// Drops what a read that began at `mark` already reflects, for these agents or for everything.
    mutating func settle(through mark: UInt64, agents: Set<String>? = nil, projects: Set<String> = []) {
        statuses = statuses.filter { $0.value.sequence > mark || agents?.contains($0.key) == false }
        projectDeletions = projectDeletions.filter { $0.value.sequence > mark || (agents != nil && !projects.contains($0.key)) }
        entities = entities.filter { entity, value in
            if value.sequence > mark { return true }
            guard let agents else { return false }
            if case .agent(_, let id) = entity { return !agents.contains(id) }
            return true
        }
    }
    func applied(to catalog: AnnexJSON, after mark: UInt64 = 0) -> AnnexJSON {
        var changes: [(sequence: UInt64, apply: (AnnexJSON) -> AnnexJSON)] = []
        for (id, value) in statuses where value.sequence > mark {
            changes.append((value.sequence, { CompanionProgressiveSnapshot.patching($0, agentID: id, status: value.fields) }))
        }
        for value in projectDeletions.values where value.sequence > mark { changes.append((value.sequence, value.patch.applied(to:))) }
        for value in entities.values where value.sequence > mark { changes.append((value.sequence, value.patch.applied(to:))) }
        return changes.sorted { $0.sequence < $1.sequence }.reduce(catalog) { $1.apply($0) }
    }
}

nonisolated enum CompanionProgressiveSnapshot {
    /// Every agent id in a list by project.
    static func agentIDs(_ agents: AnnexJSON?) -> Set<String> {
        Set(agents.objectValue.values.flatMap { Optional($0).arrayValue }.compactMap { $0["id"]?.string })
    }

    /// Tier 1 over the catalog already here. It lists every project but only the agents that aren't asleep, so any
    /// other agent stays, asleep, until Tier 2 says which of them are left.
    static func catalog(tier1: AnnexJSON, over last: AnnexJSON?) -> AnnexJSON {
        let active = tier1["activeAgents"].objectValue
        var agents: [String: AnnexJSON] = [:]
        for project in tier1["projects"].arrayValue {
            guard let id = project["id"]?.string else { continue }
            var incoming = rows(active[id])
            var merged: [AnnexJSON] = last?["agents"]?[id].arrayValue.compactMap { row in
                guard let agentID = row["id"]?.string else { return nil }
                return incoming.values.removeValue(forKey: agentID) ?? asleep(row)
            } ?? []
            merged += incoming.order.compactMap { incoming.values[$0] }
            agents[id] = .array(merged)
        }
        return .object(["projects": tier1["projects"] ?? .array([]), "agents": .object(agents),
                        "quickAgents": tier1["quickAgents"] ?? last?["quickAgents"] ?? .object([:]),
                        "agentsMeta": tier1["agentsMeta"] ?? .object([:])])
    }

    /// The catalog as it stands once Tier 2 completes it, before what arrived since Tier 1 is applied again. Rows from
    /// Tier 1 stay as they are now, Tier 2's fill in the rest, and an agent in neither is gone.
    static func completing(_ catalog: AnnexJSON, with tier2: AnnexJSON, pending: CompanionPendingTier2) -> AnnexJSON {
        guard case .object(var object) = catalog, !pending.rereadCatalog, case .object? = tier2["sleepingAgents"] else { return catalog }
        var agents = object["agents"].objectValue, meta = object["agentsMeta"].objectValue
        let rest = tier2["sleepingAgents"].objectValue, restMeta = tier2["agentsMeta"].objectValue
        for project in object["projects"].arrayValue {
            guard let id = project["id"]?.string, !pending.rereadProjects.contains(id) else { continue }
            var incoming = rows(rest[id])
            var merged: [AnnexJSON] = agents[id].arrayValue.compactMap { row in
                guard let agentID = row["id"]?.string else { return nil }
                if pending.activeIDs.contains(agentID) { incoming.values.removeValue(forKey: agentID); return row }
                meta[agentID] = restMeta[agentID]
                return incoming.values.removeValue(forKey: agentID)
            }
            for agentID in incoming.order {
                guard let row = incoming.values[agentID] else { continue }
                merged.append(row); meta[agentID] = restMeta[agentID]
            }
            agents[id] = .array(merged)
        }
        object["agents"] = .object(agents); object["agentsMeta"] = .object(meta)
        return .object(object)
    }

    /// A status event's fields on the agent's row, and on the snapshot metadata that would otherwise put back a
    /// detailed status the event cleared.
    static func patching(_ catalog: AnnexJSON, agentID: String, status fields: [String: AnnexJSON]) -> AnnexJSON {
        let cleared = patchingMeta(catalog, agentID: agentID, status: fields)
        return CompanionLiveService.patching(cleared, agentID: agentID, fields: fields) ?? cleared
    }
    static func patchingMeta(_ catalog: AnnexJSON, agentID: String, status fields: [String: AnnexJSON]) -> AnnexJSON {
        guard case .object(var object) = catalog, case .object(var meta)? = object["agentsMeta"], case .object(var entry)? = meta[agentID] else { return catalog }
        if let detail = fields["detailedStatus"], detail != .null { entry["detailedStatus"] = detail } else { entry.removeValue(forKey: "detailedStatus") }
        meta[agentID] = .object(entry); object["agentsMeta"] = .object(meta)
        return .object(object)
    }

    /// Rows by id with their order. A row without an id can't be told from another, so it's left out.
    private static func rows(_ list: AnnexJSON?) -> (order: [String], values: [String: AnnexJSON]) {
        var order: [String] = [], values: [String: AnnexJSON] = [:]
        for row in list.arrayValue {
            guard let id = row["id"]?.string, !id.isEmpty else { continue }
            if values.updateValue(row, forKey: id) == nil { order.append(id) }
        }
        return (order, values)
    }
    private static func asleep(_ row: AnnexJSON) -> AnnexJSON {
        guard case .object(var fields) = row else { return row }
        fields["status"] = .string("sleeping")
        fields.removeValue(forKey: "detailedStatus"); fields.removeValue(forKey: "executionMode")
        return .object(fields)
    }
}

extension CompanionProjectState {
    /// A project patch's pins and marks. It leaves out the desktop's idle rule, so that follows from what changed.
    static func patched(_ row: AnnexJSON, was: Self?) -> Self? {
        guard row["pinned"] != nil || row["inactive"] != nil, var next = Self(json: row) else { return was }
        if row["idle"] == nil {
            next.idle = !next.pinned && (next.inactive
                || was.map { $0.idle && !$0.inactive && !$0.pinned && $0.lastActivity == next.lastActivity } == true)
        }
        return next
    }
}

extension Optional where Wrapped == AnnexJSON {
    nonisolated var objectValue: [String: AnnexJSON] { if case .object(let values) = self { values } else { [:] } }
}
