import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

// Rows need an ID; everything else is optional, and values this version doesn't know keep a readable label.
// Only a reply of the wrong overall shape is malformed.

extension CompanionActionsCatalog {
    nonisolated init(json: AnnexJSON) throws {
        guard case .array(let rows)? = json["actions"] else { throw AnnexTransportError.malformedResponse }
        let names = CompanionActionNames(json: json["context"])
        // Clubhouse's own actions are hidden from every list on the computer too.
        self.init(actions: rows.filter { $0["owner"]?["kind"]?.string != "app" }.compactMap { CompanionActionSummary(json: $0, names: names) })
    }
}

extension CompanionActionHistory {
    nonisolated init(json: AnnexJSON) throws {
        guard case .array(let rows) = json else { throw AnnexTransportError.malformedResponse }
        self.init(runs: rows.compactMap(CompanionActionRun.init(json:)))
    }
}

/// The names the catalog sends beside its actions, by ID.
nonisolated struct CompanionActionNames {
    private var agents: [String: String]
    private var projects: [String: String]
    private var groups: [String: String]
    private var devices: [String: String]
    private var dispatcher: String?

    init(json: AnnexJSON?) {
        func names(_ list: String, id: String = "id", name: String = "name") -> [String: String] {
            Dictionary((json?[list]).arrayValue.compactMap { row in
                guard let id = text(row[id]), let name = text(row[name]) else { return nil }
                return (id, name)
            }, uniquingKeysWith: { first, _ in first })
        }
        agents = names("agents")
        projects = names("projects")
        groups = names("groupProjects")
        devices = names("devices", id: "fingerprint", name: "alias")
        dispatcher = text(json?["dispatcherName"])
    }

    func agent(_ id: AnnexJSON?) -> String { id?.string.flatMap { agents[$0] } ?? "an agent" }
    func project(_ id: AnnexJSON?) -> String { id?.string.flatMap { projects[$0] } ?? "a project" }
    func group(_ id: AnnexJSON?) -> String { id?.string.flatMap { groups[$0] } ?? "a group project" }

    func owner(_ json: AnnexJSON?) -> String? {
        guard let kind = text(json?["kind"]) else { return nil }
        return switch kind {
        case "user": "You"
        case "dispatcher": dispatcher ?? "Dispatcher"
        case "agent": json?["agentId"]?.string.flatMap { agents[$0] } ?? "An agent"
        case "group_project": json?["groupProjectId"]?.string.flatMap { groups[$0] }.map { "Group project \($0)" } ?? "A group project"
        default: CompanionRemoteCopy.label(forUnknown: kind)
        }
    }

    func source(_ json: AnnexJSON?) -> String {
        switch json?["kind"]?.string {
        case "agent": agent(json?["agentId"])
        case "project": "any agent in \(project(json?["projectId"]))"
        case "group_project": group(json?["groupProjectId"])
        case "app": "Clubhouse"
        case "any": "any agent"
        case "device":
            if let id = json?["deviceId"]?.string { devices[id] ?? "a device" }
            else if let kind = text(json?["deviceKind"]) { "any \(CompanionRemoteCopy.label(forUnknown: kind).lowercased())" }
            else { "any device" }
        default: "something"
        }
    }
}

extension CompanionActionSummary {
    nonisolated init?(json: AnnexJSON, names: CompanionActionNames) {
        guard let id = text(json["id"]) else { return nil }
        let steps = json["steps"].arrayValue.map { CompanionActionRun.Step.describe($0, names: names) }
        self.init(id: id, name: text(json["name"]) ?? "Untitled action",
                  enabled: json["enabled"].boolValue, running: json["running"].boolValue,
                  trigger: CompanionActionTrigger(json: json["trigger"], names: names),
                  steps: steps.isEmpty ? nil : steps.enumerated().map { index, step in
                      index == 0 ? step : step.prefix(1).lowercased() + step.dropFirst()
                  }.joined(separator: ", then "),
                  scope: names.owner(json["owner"]), nextRunAt: date(json["nextRunAt"]),
                  endsAt: date(json["endsAt"]),
                  runsLeft: json["maxRuns"]?.int.map { RunsLeft(remaining: max(0, $0 - max(0, json["runsUsed"]?.int ?? 0)), maximum: $0) },
                  offReason: text(json["offReason"]), problem: text(json["problem"]),
                  lastRun: json["lastRun"].flatMap(CompanionActionRun.init(json:)))
    }
}

extension CompanionActionTrigger {
    /// Agent and device events read as the end of a sentence about their source.
    private nonisolated static let phrases: [String: String] = [
        "agent.woke": "wakes", "agent.slept": "goes to sleep", "agent.created": "is created", "agent.deleted": "is deleted",
        "agent.turn_ended": "finishes a turn", "agent.turn_failed": "has a turn fail", "agent.idle": "goes idle",
        "agent.no_progress": "makes no progress", "agent.message_queued": "has a message still queued",
        "agent.waiting": "waits on you", "agent.error": "hits an error", "agent.compacted": "compacts its context",
        "agent.quick_finished": "finishes a quick run", "helper.finished": "has a helper finish",
        "group_project.message_posted": "gets a message", "group_project.member_joined": "gets a member",
        "group_project.member_left": "loses a member", "group_project.board_idle": "has a quiet board",
        "git.commit": "gets a new commit", "git.branch_switched": "switches branch",
        "git.remote_updated": "is pushed, pulled or fetched", "device.online": "comes online", "device.offline": "goes offline",
        "app.started": "starts", "app.returned": "returns to use", "project.added": "is added", "project.removed": "is removed"
    ]

    nonisolated init(json: AnnexJSON?, names: CompanionActionNames) {
        switch json?["kind"]?.string {
        case "schedule": self = .schedule(Self.scheduleText(cron: text(json?["cron"]) ?? ""))
        case "once": self = .once(date(json?["at"]))
        case "event": self = .event(([Self.eventText(json, names: names)] + Self.conditions(json)).joined(separator: ", "))
        case let kind: self = .other(CompanionRemoteCopy.label(forUnknown: kind ?? ""))
        }
    }

    private nonisolated static func eventText(_ json: AnnexJSON?, names: CompanionActionNames) -> String {
        guard let event = text(json?["event"]) else { return "When something happens" }
        guard let phrase = phrases[event] else { return "On event: \(CompanionRemoteCopy.label(forUnknown: event))" }
        let source = json?["source"]
        let subject = if event.hasPrefix("app.") { "Clubhouse" }
            else if event.hasPrefix("git."), source?["kind"]?.string == "agent" { "\(names.agent(source?["agentId"]))’s worktree" }
            else if event.hasPrefix("git.") || event.hasPrefix("project.") { names.project(source?["projectId"]) }
            else { names.source(source) }
        let branch = event.hasPrefix("git.") ? text(json?["branch"]).map { " (\($0))" } ?? "" : ""
        let delay = json?["delaySeconds"]?.int.map { count($0, "second") }
            ?? json?["delayMinutes"]?.int.flatMap { $0 > 0 ? minutes($0) : nil }
        guard let delay else { return "When \(subject) \(phrase)\(branch)" }
        // For these the wait is part of the condition, not a pause after it.
        if ["agent.idle", "agent.no_progress", "agent.message_queued", "group_project.board_idle"].contains(event) {
            return "When \(subject) \(phrase) for \(delay)"
        }
        return "\(delay) after \(subject) \(phrase)\(branch)"
    }
    /// What else must hold before it runs. A condition this version can't read is still mentioned, so a limited action
    /// never looks unlimited.
    private nonisolated static func conditions(_ json: AnnexJSON?) -> [String] {
        func present(_ key: String) -> AnnexJSON? { json?[key].flatMap { $0 == .null || $0 == .bool(false) ? nil : $0 } }
        var parts: [String] = []
        var unread = false
        func add(_ key: String, _ describe: (AnnexJSON) -> String?) {
            guard let value = present(key) else { return }
            if let part = describe(value) { parts.append(part) } else { unread = true }
        }
        if json?["source"]?["kind"]?.string == "group_project", let topic = text(json?["source"]?["topic"]) { parts.append("topic \(topic)") }
        add("absenceMinutes") { $0.int.map { "after at least \(minutes($0)) away" } }
        add("coalesceSeconds") { $0.int.map { "grouped for \(count($0, "second"))" } }
        add("throttle") { value in
            guard let runs = value["maxRuns"]?.int, let window = value["perMinutes"]?.int, window > 0 else { return nil }
            return "at most \(count(runs, "run")) per \(minutes(window))"
        }
        add("afterLocalTime") { value in
            let time = (value.string ?? "").split(separator: ":").map { Int($0) }
            guard time.count == 2, let hour = time[0], let minute = time[1], (0...23).contains(hour), (0...59).contains(minute) else { return nil }
            return "at or after \(clock(hour: hour, minute: minute))"
        }
        add("oncePerDay") { $0 == .bool(true) ? "once per day" : nil }
        return unread ? parts + ["more conditions on your computer"] : parts
    }
    private nonisolated static func count(_ value: Int, _ unit: String) -> String { "\(value) \(unit)\(value == 1 ? "" : "s")" }
    private nonisolated static func minutes(_ value: Int) -> String {
        value % 1440 == 0 ? count(value / 1440, "day") : value % 60 == 0 ? count(value / 60, "hour") : count(value, "minute")
    }
}

extension CompanionActionRun.Step {
    /// One planned step in plain words. Prompts and message text stay on the computer.
    nonisolated static func describe(_ json: AnnexJSON, names: CompanionActionNames) -> String {
        switch json["kind"]?.string {
        case "wake": "Wake \(names.agent(json["agentId"]))\(text(json["prompt"]) == nil ? "" : " with a prompt")"
        case "message": "Message \(names.agent(json["agentId"]))"
        case "quick": json["worktreeAgentId"]?.string == nil ? "Start a quick agent in \(names.project(json["projectId"]))"
            : "Start a quick agent in \(names.agent(json["worktreeAgentId"]))’s worktree"
        case "sleep": "Put \(names.agent(json["agentId"])) to sleep"
        case "notify": "Notify you"
        case "group_post": "Post to \(text(json["topic"]) ?? "the board")"
        case "group_tap": "Tap \(names.agent(json["agentId"]))"
        case let kind: CompanionRemoteCopy.label(forUnknown: kind ?? "")
        }
    }

    private nonisolated static let kindLabels = [
        "wake": "Wake agent", "message": "Message agent", "quick": "Quick agent", "sleep": "Sleep agent",
        "notify": "Notify", "group_post": "Post to board", "group_tap": "Tap member"
    ]

    nonisolated init(json: AnnexJSON) {
        let kind = json["kind"]?.string
        let label = kind.flatMap { Self.kindLabels[$0] } ?? CompanionRemoteCopy.label(forUnknown: kind ?? "")
        self.init(label: label, outcome: CompanionActionOutcome(json["outcome"]?.string), detail: text(json["detail"]),
                  delivery: text(json["delivery"]).map(CompanionRemoteCopy.label(forUnknown:)))
    }
}

extension CompanionActionRun {
    private nonisolated static let triggerLabels = [
        "schedule": "Schedule", "once": "One time", "event": "Event", "catch_up": "Missed schedule time", "manual": "Run now"
    ]

    nonisolated init?(json: AnnexJSON) {
        guard let id = text(json["id"]) else { return nil }
        let kind = json["trigger"]?["kind"]?.string
        let trigger = kind.flatMap { Self.triggerLabels[$0] } ?? CompanionRemoteCopy.label(forUnknown: kind ?? "")
        self.init(id: id, outcome: CompanionActionOutcome(json["outcome"]?.string), trigger: trigger,
                  triggerDetail: text(json["trigger"]?["detail"]),
                  startedAt: date(json["startedAt"]), endedAt: date(json["endedAt"]),
                  reason: text(json["reason"]) ?? (json["refusal"]?.string == "rights_refused" ? "A required permission was refused." : nil),
                  steps: json["steps"].arrayValue.map(Step.init(json:)))
    }
}

extension CompanionProjectImport {
    /// The whole reply: `imports` beside a `status`. A refusal without a list is `unavailable` with the computer's words.
    nonisolated static func read(json: AnnexJSON) throws -> CompanionHostRead<[CompanionProjectImport]> {
        guard case .array(let rows)? = json["imports"] else {
            if let status = json["status"]?.string, status != "completed" {
                return .unavailable(text(json["message"]) ?? "This computer couldn't list its repository imports.")
            }
            throw AnnexTransportError.malformedResponse
        }
        return .available(ordered(rows.compactMap(CompanionProjectImport.init(json:))))
    }

    nonisolated init?(json: AnnexJSON) {
        guard let id = text(json["id"]) else { return nil }
        let plan = json["plan"]
        self.init(id: id, phase: CompanionImportPhase(json["phase"]?.string),
                  plan: Plan(url: text(plan?["url"]), branch: text(plan?["branch"]), commit: text(plan?["commit"]),
                              destination: text(plan?["destination"])),
                  updatedAt: date(json["updatedAt"]), cloneCompleted: json["cloneCompleted"].boolValue,
                  projectID: text(json["projectId"]),
                  progress: json["progress"]?.int.flatMap { (0...100).contains($0) ? $0 : nil },
                  reason: text(json["reason"]), failedAt: text(json["failedAt"]).map(CompanionImportPhase.init),
                  message: text(json["message"]), recovery: text(json["recovery"]), agentRecovery: text(json["agentRecovery"]),
                  agentCreation: json["agentCreation"].flatMap(AgentCreation.init(json:)),
                  retirement: json["retirement"].flatMap(Retirement.init(json:)))
    }
}

extension CompanionProjectImport.AgentCreation {
    nonisolated init?(json: AnnexJSON) {
        guard case .object = json else { return nil }
        let raw = json["phase"]?.string
        let phase: Phase = switch raw { case "reserved": .reserved; case "completed": .completed; case "failed": .failed; default: .unknown(raw ?? "") }
        self.init(phase: phase, agentID: text(json["agentId"]), receiptUnsaved: json["receiptSaved"]?.boolOrNil == false)
    }
}

extension CompanionProjectImport.Retirement {
    nonisolated init?(json: AnnexJSON) {
        guard case .object = json else { return nil }
        let raw = json["phase"]?.string
        let phase: Phase = switch raw { case "pending": .pending; case "completed": .completed; default: .unknown(raw ?? "") }
        self.init(phase: phase, reviewedAt: date(json["reviewedAt"]))
    }
}

/// GET only. Nothing here can change an action or an import: each call is one `read` and never a command.
extension AnnexTransporting {
    nonisolated func readActionsCatalog() async throws -> CompanionHostRead<CompanionActionsCatalog> {
        try await readActions(.actionsCatalog, failed: "This computer couldn't read its Actions. Try again.", decode: CompanionActionsCatalog.init(json:))
    }
    nonisolated func readActionHistory(actionID: String) async throws -> CompanionHostRead<CompanionActionHistory> {
        try await readActions(.actionHistory(actionID: actionID), failed: "This computer couldn't read this action's history. Try again.", decode: CompanionActionHistory.init(json:))
    }
    nonisolated func readProjectImports() async throws -> CompanionHostRead<[CompanionProjectImport]> {
        try await hostRead(.projectImports, older: CompanionRemoteCopy.importsUnavailable, notShared: CompanionRemoteCopy.importsNotShared,
                           failed: "This computer couldn't read its repository imports. Try again.", decode: CompanionProjectImport.read(json:))
    }

    private nonisolated func readActions<Value>(_ route: AnnexReadRoute, failed: String, decode: (AnnexJSON) throws -> Value) async throws -> CompanionHostRead<Value> {
        try await hostRead(route, older: CompanionRemoteCopy.actionsUnavailable, notShared: CompanionRemoteCopy.actionsNotShared, failed: failed) {
            .available(try decode($0))
        }
    }

    private nonisolated func hostRead<Value>(_ route: AnnexReadRoute, older: String, notShared: String, failed: String,
                                             decode: (AnnexJSON) throws -> CompanionHostRead<Value>) async throws -> CompanionHostRead<Value> {
        do { return try decode(try await read(route)) }
        catch let error as AnnexTransportError {
            switch error {
            case .rejected(404, _, _), .rejected(405, _, _), .unsupportedCapability: return .unavailable(older)
            case .forbidden: return .unavailable(notShared)
            // The computer answered and declined to list, in its own words.
            case .rejected(409, _, let message?): return .unavailable(message)
            // Other replies describe commands or carry only a code.
            case .rejected(let status, _, _) where status != 401: throw CompanionServiceError.unavailable(failed)
            default: throw error
            }
        }
    }
}

private nonisolated func text(_ value: AnnexJSON?) -> String? {
    guard let text = value?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
    return text
}

/// JavaScript dates end at ±8.64e15 ms; anything outside is not a time.
private nonisolated func date(_ value: AnnexJSON?) -> Date? {
    guard let milliseconds = value?.int, milliseconds > 0, milliseconds <= 8_640_000_000_000_000 else { return nil }
    return Date(timeIntervalSince1970: Double(milliseconds) / 1000)
}
