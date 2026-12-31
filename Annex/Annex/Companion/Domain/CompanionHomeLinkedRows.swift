import Foundation

/// Retained quiet rows for the already-scoped Home group. HomeLayout still owns the
/// live tree and its order, including each helper's full host/project parent identity.
struct CompanionHomeLinkedRows: Sendable, Equatable {
    let foldID: String
    let finishedRuns: [CompanionFinishedRun]
    let finishedProjects: [CompanionProjectTarget]
    /// A desktop may contain several copies of a linked project. Those origins remain
    /// necessary even when the user scopes Home to that one desktop.
    let projectOriginLabels: [CompanionProjectTarget: String]

    init(entry: CompanionProjectEntry, finished: (CompanionProjectTarget) -> [CompanionFinishedRun]) {
        foldID = entry.orderKey
        let members = entry.members
        var memberCounts: [String: Int] = [:]
        for member in members { memberCounts[member.host.id, default: 0] += 1 }
        var labels: [CompanionProjectTarget: String] = [:]
        if memberCounts.count < members.count {
            for member in members where memberCounts[member.host.id, default: 0] > 1 && labels[member.id] == nil {
                labels[member.id] = member.projectLabel
            }
        }
        projectOriginLabels = labels

        var runs: [CompanionFinishedRun] = []
        var projects: [CompanionProjectTarget] = []
        var seen: Set<CompanionTarget> = []
        for member in members where member.host.showsCurrentWork {
            let before = runs.count
            for run in finished(member.id) where seen.insert(run.target).inserted { runs.append(run) }
            if runs.count > before { projects.append(member.id) }
        }
        // Stable sorting keeps desktop order for ties.
        runs.sort { $0.completedAt > $1.completedAt }
        finishedRuns = runs
        finishedProjects = projects
    }
}
