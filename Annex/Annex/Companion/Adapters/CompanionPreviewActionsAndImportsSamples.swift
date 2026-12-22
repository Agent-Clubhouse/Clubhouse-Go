import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

/// Sample replies in the desktop's own shape, so the preview also exercises the decoders. Only the main preview
/// computer has them; the others answer as an older Clubhouse does.
extension CompanionPreviewService {
    static func actionsCatalogSample(hostID: String, now: Date) throws -> CompanionHostRead<CompanionActionsCatalog> {
        guard hostID == target.hostID else { return .unavailable(CompanionRemoteCopy.actionsUnavailable) }
        let morning = runs(now: now)["action-morning"]?.first ?? .null
        let docs = runs(now: now)["action-docs"]?.first ?? .null
        let actions: [AnnexJSON] = [
            .object(["id": .string("action-morning"), "name": .string("Morning triage"), "enabled": .bool(true), "running": .bool(false),
                     "owner": .object(["kind": .string("user")]), "nextRunAt": milliseconds(now, 14 * 3600),
                     "trigger": .object(["kind": .string("schedule"), "preset": .string("weekdays"), "cron": .string("0 9 * * 1-5")]),
                     "steps": .array([.object(["kind": .string("wake"), "agentId": .string("river"), "prompt": .string("Review new issues")]),
                                      .object(["kind": .string("notify"), "text": .string("Triage started")])]),
                     "lastRun": morning]),
            .object(["id": .string("action-docs"), "name": .string("Docs check after commits"), "enabled": .bool(true), "running": .bool(false),
                     "owner": .object(["kind": .string("agent"), "agentId": .string("river")]),
                     "problem": .string("The quick agent could not start."),
                     "trigger": .object(["kind": .string("event"), "event": .string("git.commit"), "branch": .string("main"), "delayMinutes": .integer(10),
                                         "source": .object(["kind": .string("project"), "projectId": .string("clubhouse")])]),
                     "steps": .array([.object(["kind": .string("quick"), "projectId": .string("clubhouse")])]),
                     "lastRun": docs]),
            .object(["id": .string("action-release"), "name": .string("Release room reminder"), "enabled": .bool(false), "running": .bool(false),
                     "owner": .object(["kind": .string("group_project"), "groupProjectId": .string("release")]),
                     "offReason": .string("Its group project has no members."),
                     "trigger": .object(["kind": .string("schedule"), "preset": .string("weekly"), "cron": .string("30 16 * * 5")]),
                     "steps": .array([.object(["kind": .string("group_post"), "topic": .string("status")])])])
        ]
        let context: AnnexJSON = .object([
            "projects": .array([.object(["id": .string("clubhouse"), "name": .string("Clubhouse")])]),
            "agents": .array([.object(["id": .string("river"), "name": .string("River")])]),
            "groupProjects": .array([.object(["id": .string("release"), "name": .string("Release room")])])
        ])
        return .available(try CompanionActionsCatalog(json: .object(["actions": .array(actions), "context": context])))
    }

    static func actionHistorySample(hostID: String, actionID: String, now: Date) throws -> CompanionHostRead<CompanionActionHistory> {
        guard hostID == target.hostID else { return .unavailable(CompanionRemoteCopy.actionsUnavailable) }
        return .available(try CompanionActionHistory(json: .array(runs(now: now)[actionID] ?? [])))
    }

    static func projectImportsSample(hostID: String, now: Date) throws -> CompanionHostRead<[CompanionProjectImport]> {
        guard hostID == target.hostID else { return .unavailable(CompanionRemoteCopy.importsUnavailable) }
        func plan(_ repository: String, branch: String, commit: String) -> AnnexJSON {
            .object(["url": .string("https://github.com/example/\(repository)"), "branch": .string(branch), "commit": .string(commit),
                     "destination": .string("/Users/preview/Projects/\(repository)")])
        }
        let imports: [AnnexJSON] = [
            .object(["id": .string("import-website"), "phase": .string("fetching"), "progress": .integer(42), "cloneCompleted": .bool(false),
                     "updatedAt": milliseconds(now, -5), "plan": plan("website", branch: "main", commit: "4f1c2d9a7be03518c6d2e9f0a1b2c3d4e5f60718"),
                     "recovery": .string("Cancelling keeps everything already created.")]),
            .object(["id": .string("import-tools"), "phase": .string("completed"), "cloneCompleted": .bool(true), "projectId": .string("tools"),
                     "updatedAt": milliseconds(now, -7200), "plan": plan("tools", branch: "develop", commit: "9ab03e77c1d24f5588aa01b2c3d4e5f607182930"),
                     "agentCreation": .object(["phase": .string("completed"), "agentId": .string("tools-lead")]),
                     "recovery": .string("The project is ready to use.")]),
            .object(["id": .string("import-archive"), "phase": .string("failed"), "failedAt": .string("fetching"), "reason": .string("git_failed"),
                     "cloneCompleted": .bool(false), "updatedAt": milliseconds(now, -86_400),
                     "plan": plan("archive", branch: "main", commit: "0c5d1e2f3a4b5968778695a4b3c2d1e0f1234567"),
                     "message": .string("Check this computer's GitHub access and connection."),
                     "recovery": .string("Any partly created folder is kept. Inspect it before using it again.")])
        ]
        return try CompanionProjectImport.read(json: .object(["status": .string("completed"), "imports": .array(imports)]))
    }

    private static func milliseconds(_ now: Date, _ offset: TimeInterval) -> AnnexJSON {
        .integer(Int64((now.timeIntervalSince1970 + offset) * 1000))
    }

    private static func runs(now: Date) -> [String: [AnnexJSON]] {
        func run(_ id: String, _ kind: String, _ outcome: String, ago: TimeInterval, reason: String? = nil, steps: [AnnexJSON]) -> AnnexJSON {
            var fields: [String: AnnexJSON] = [
                "id": .string(id), "outcome": .string(outcome), "steps": .array(steps),
                "trigger": .object(["kind": .string(kind), "at": milliseconds(now, -ago)]),
                "startedAt": milliseconds(now, -ago), "endedAt": milliseconds(now, 20 - ago)
            ]
            if let reason { fields["reason"] = .string(reason) }
            return .object(fields)
        }
        func step(_ kind: String, _ outcome: String, _ detail: String) -> AnnexJSON {
            .object(["kind": .string(kind), "outcome": .string(outcome), "detail": .string(detail)])
        }
        return [
            "action-morning": [
                run("run-3", "schedule", "done", ago: 36_000, steps: [step("wake", "done", "Woke River"), step("notify", "done", "Notified you")]),
                run("run-2", "manual", "done", ago: 90_000, steps: [step("wake", "done", "Woke River"), step("notify", "done", "Notified you")]),
                run("run-1", "catch_up", "skipped", ago: 122_400, reason: "The last run was still going.", steps: [])
            ],
            "action-docs": [
                run("run-4", "event", "failed", ago: 5_400, reason: "The quick agent could not start.",
                    steps: [step("quick", "failed", "No provider was available")])
            ]
        ]
    }
}
