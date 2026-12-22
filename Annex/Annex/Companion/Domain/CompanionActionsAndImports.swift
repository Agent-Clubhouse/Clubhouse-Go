import Foundation

/// A read this computer may not offer. `unavailable` is a normal answer (an older Clubhouse, or one that doesn't share
/// this with the device), never a connection failure. Reads that should have worked throw instead.
nonisolated enum CompanionHostRead<Value: Sendable>: Sendable {
    case available(Value)
    case unavailable(String)

    var value: Value? { if case .available(let value) = self { value } else { nil } }
}
extension CompanionHostRead: Equatable where Value: Equatable {}

/// What one read-only page shows for one computer.
nonisolated struct CompanionHostReadState<Value: Sendable>: Sendable {
    private(set) var value: Value?
    private(set) var unavailable: String?
    private(set) var error: String?
    var isWaiting: Bool { value == nil && unavailable == nil && error == nil }

    mutating func apply(_ read: CompanionHostRead<Value>) {
        error = nil
        switch read {
        case .available(let value): self.value = value; unavailable = nil
        case .unavailable(let reason): value = nil; unavailable = reason
        }
    }
    /// A failed refresh keeps what was already read, with the failure beside it.
    mutating func fail(_ message: String) { error = message; unavailable = nil }

    /// Whether to keep reading. Judged from what is shown now, so any read that finds running work starts it:
    /// the first one, a pull to refresh or a retry.
    func repeats(connected: Bool, active: Bool, while running: (Value) -> Bool) -> Bool {
        connected && active && value.map(running) == true
    }
}

nonisolated enum CompanionRemoteCopy {
    static let actionsUnavailable = "Update Clubhouse on this computer to see its Actions here."
    static let actionsNotShared = "This computer doesn't share its Actions with this device."
    static let importsUnavailable = "Update Clubhouse on this computer to see its repository imports here."
    static let importsNotShared = "This computer doesn't share its repository imports with this device."

    /// Readable text for a value this version doesn't know, so a newer computer's rows still show.
    static func label(forUnknown raw: String) -> String {
        let words = raw.split { !$0.isLetter && !$0.isNumber }.joined(separator: " ").prefix(60)
        guard let first = words.first else { return "Unknown" }
        return first.uppercased() + words.dropFirst()
    }
}

/// How a status badge is tinted. The label always carries the meaning too.
nonisolated enum CompanionRemoteTone: Sendable, Equatable { case neutral, active, success, warning, failure }

// MARK: - Actions

nonisolated struct CompanionActionsCatalog: Equatable, Sendable {
    var actions: [CompanionActionSummary]
}

nonisolated struct CompanionActionSummary: Identifiable, Equatable, Sendable {
    let id: String
    var name: String
    var enabled: Bool
    var running = false
    var trigger: CompanionActionTrigger
    /// The steps in order, e.g. "Wake River with a prompt, then notify you".
    var steps: String?
    /// Who made it: "You", an agent, the Dispatcher or a group project.
    var scope: String?
    var nextRunAt: Date?
    /// When a recurring action stops by itself.
    var endsAt: Date?
    /// Runs left of the most it may start, when it has a limit.
    var runsLeft: RunsLeft?
    /// Why Clubhouse turned it off.
    var offReason: String?
    /// The last failure, until a run succeeds.
    var problem: String?
    var lastRun: CompanionActionRun?

    struct RunsLeft: Equatable, Sendable { var remaining: Int; var maximum: Int }

    /// "3 of 5 runs left. Ends Jan 4, 2027 at 9:00 AM", or nil when nothing limits it.
    var limits: String? {
        let parts = [runsLeft.map { "\($0.remaining) of \($0.maximum) run\($0.maximum == 1 ? "" : "s") left" },
                     endsAt.map { "Ends \($0.formatted(date: .abbreviated, time: .shortened))" }].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: ". ")
    }
    var stateLabel: String { running ? "Running" : enabled ? "Enabled" : "Paused" }
    var stateTone: CompanionRemoteTone { running ? .active : enabled ? .success : .neutral }
}

nonisolated enum CompanionActionTrigger: Equatable, Sendable {
    /// Already in plain words, e.g. "Weekdays at 9:00 AM". The time is the computer's.
    case schedule(String)
    case once(Date?)
    case event(String)
    case other(String)

    var summary: String {
        switch self {
        case .schedule(let text), .event(let text), .other(let text): text
        case .once(let date?): "Once, \(date.formatted(date: .abbreviated, time: .shortened))"
        case .once(nil): "Once"
        }
    }

    /// The computer's five-field schedule in plain words. Anything beyond the presets shows its cron line.
    static func scheduleText(cron: String) -> String {
        let fields = cron.split(whereSeparator: \.isWhitespace).map(String.init)
        let custom = cron.isEmpty ? "On a schedule" : "Custom schedule: \(cron)"
        guard fields.count == 5, fields[2] == "*", fields[3] == "*",
              let minute = number(fields[0], in: 0...59) else { return custom }
        let days: String? = switch fields[4].uppercased() {
        case "*": "Every day"
        case "1-5", "MON-FRI": "Weekdays"
        case "0,6", "6,0": "Weekends"
        default: number(fields[4], in: 0...7).map {
            ["Sundays", "Mondays", "Tuesdays", "Wednesdays", "Thursdays", "Fridays", "Saturdays"][$0 % 7]
        }
        }
        guard let days else { return custom }
        if fields[1] == "*" {
            guard fields[4] == "*" else { return custom }
            return minute == 0 ? "Every hour" : "Every hour at \(minute) minute\(minute == 1 ? "" : "s") past"
        }
        guard let hour = number(fields[1], in: 0...23) else { return custom }
        return "\(days) at \(clock(hour: hour, minute: minute))"
    }
    static func clock(hour: Int, minute: Int) -> String {
        "\(hour % 12 == 0 ? 12 : hour % 12):\(minute < 10 ? "0" : "")\(minute) \(hour < 12 ? "AM" : "PM")"
    }
    private static func number(_ text: String, in range: ClosedRange<Int>) -> Int? {
        guard !text.isEmpty, text.allSatisfy({ $0.isASCII && $0.isNumber }), let value = Int(text), range.contains(value) else { return nil }
        return value
    }
}

nonisolated enum CompanionActionOutcome: Equatable, Sendable {
    case running, done, failed, cancelled, skipped, throttled, expired, uncertain
    case unknown(String)

    init(_ raw: String?) {
        self = switch raw {
        case "running": .running
        case "done": .done
        case "failed": .failed
        case "cancelled": .cancelled
        case "skipped": .skipped
        case "throttled": .throttled
        case "expired": .expired
        case "uncertain": .uncertain
        default: .unknown(raw ?? "")
        }
    }
    var label: String {
        switch self {
        case .running: "Running"
        case .done: "Done"
        case .failed: "Failed"
        case .cancelled: "Cancelled"
        case .skipped: "Skipped"
        case .throttled: "Throttled"
        case .expired: "Expired"
        case .uncertain: "Uncertain"
        case .unknown(let raw): CompanionRemoteCopy.label(forUnknown: raw)
        }
    }
    var tone: CompanionRemoteTone {
        switch self {
        case .running: .active
        case .done: .success
        case .failed: .failure
        case .throttled, .expired, .uncertain: .warning
        case .cancelled, .skipped, .unknown: .neutral
        }
    }
}

nonisolated struct CompanionActionRun: Identifiable, Equatable, Sendable {
    let id: String
    var outcome: CompanionActionOutcome
    /// "Schedule", "Run now", "Missed schedule time"…
    var trigger: String
    var triggerDetail: String?
    var startedAt: Date?
    var endedAt: Date?
    var reason: String?
    var steps: [Step] = []

    struct Step: Equatable, Sendable {
        var label: String
        var outcome: CompanionActionOutcome
        var detail: String?
        /// What became of a queued message, when the computer tracks it.
        var delivery: String?
    }
}

nonisolated struct CompanionActionHistory: Equatable, Sendable {
    /// Newest first, as the computer sends them.
    var runs: [CompanionActionRun]
}

// MARK: - Repository imports

nonisolated enum CompanionImportPhase: Equatable, Sendable {
    case reserved, initializing, fetching, checkingOut, cloned, registering
    case completed, partial, cancelled, interrupted, failed
    case unknown(String)

    init(_ raw: String?) {
        self = switch raw {
        case "reserved": .reserved
        case "initializing": .initializing
        case "fetching": .fetching
        case "checking_out": .checkingOut
        case "cloned": .cloned
        case "registering": .registering
        case "completed": .completed
        case "partial": .partial
        case "cancelled": .cancelled
        case "interrupted": .interrupted
        case "failed": .failed
        default: .unknown(raw ?? "")
        }
    }
    /// An unknown phase never counts as running: it would show progress nobody can vouch for.
    var isRunning: Bool {
        switch self {
        case .reserved, .initializing, .fetching, .checkingOut, .cloned, .registering: true
        case .completed, .partial, .cancelled, .interrupted, .failed, .unknown: false
        }
    }
    var label: String {
        switch self {
        case .reserved: "Waiting to start"
        case .initializing: "Preparing"
        case .fetching: "Downloading"
        case .checkingOut: "Checking out"
        case .cloned: "Cloned"
        case .registering: "Adding project"
        case .completed: "Completed"
        case .partial: "Partly completed"
        case .cancelled: "Cancelled"
        case .interrupted: "Interrupted"
        case .failed: "Failed"
        case .unknown(let raw): CompanionRemoteCopy.label(forUnknown: raw)
        }
    }
    var tone: CompanionRemoteTone {
        switch self {
        case .completed: .success
        case .partial, .interrupted: .warning
        case .failed: .failure
        case .cancelled, .unknown: .neutral
        default: .active
        }
    }
}

nonisolated struct CompanionProjectImport: Identifiable, Equatable, Sendable {
    let id: String
    var phase: CompanionImportPhase
    var plan = Plan()
    var updatedAt: Date?
    var cloneCompleted = false
    var projectID: String?
    /// 0 to 100, while the computer reports one.
    var progress: Int?
    var reason: String?
    var failedAt: CompanionImportPhase?
    var message: String?
    var recovery: String?
    var agentRecovery: String?
    var agentCreation: AgentCreation?
    var retirement: Retirement?

    struct Plan: Equatable, Sendable {
        var url: String?
        var branch: String?
        var commit: String?
        var destination: String?
    }
    struct AgentCreation: Equatable, Sendable {
        enum Phase: Equatable, Sendable { case reserved, completed, failed, unknown(String) }
        var phase: Phase
        var agentID: String?
        /// The agent exists, but the computer couldn't save its receipt.
        var receiptUnsaved = false
    }
    struct Retirement: Equatable, Sendable {
        enum Phase: Equatable, Sendable { case pending, completed, unknown(String) }
        var phase: Phase
        var reviewedAt: Date?
    }

    var isRunning: Bool { retirement == nil && phase.isRunning }
    /// Offline, a saved row can't vouch that anything is still moving.
    func showsProgress(connected: Bool) -> Bool { connected && isRunning }

    /// "owner/repository" from the address, or the best name the receipt has.
    var name: String {
        if let url = plan.url {
            let parts = (URLComponents(string: url)?.path ?? "").split(separator: "/")
            if parts.count >= 2 {
                let repository = parts[parts.count - 1]
                return "\(parts[parts.count - 2])/\(repository.hasSuffix(".git") ? repository.dropLast(4) : repository)"
            }
            return url
        }
        return plan.destination?.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? "Repository"
    }
    var shortCommit: String? { plan.commit.map { String($0.prefix(10)) } }
    var statusLabel: String {
        switch retirement?.phase {
        case .pending?: "Release pending"
        case .completed?: "Released"
        case .unknown(let raw)?: CompanionRemoteCopy.label(forUnknown: raw)
        case nil: phase.label
        }
    }
    var statusTone: CompanionRemoteTone {
        switch retirement?.phase {
        case .pending?: .warning
        case .completed?, .unknown?: .neutral
        case nil: phase.tone
        }
    }
    /// An import never creates or starts an agent itself; this is the separate agent request's outcome.
    var agentOutcome: String {
        guard let agentCreation else { return "Not requested" }
        return switch agentCreation.phase {
        case .completed: agentCreation.receiptUnsaved ? "Created, but its receipt wasn't saved" : "Created"
        case .reserved: "Not finished"
        case .failed: "Failed"
        case .unknown(let raw): CompanionRemoteCopy.label(forUnknown: raw)
        }
    }

    /// Running first, then the most recently updated.
    static func ordered(_ imports: [Self]) -> [Self] {
        imports.enumerated().sorted { first, second in
            if first.element.isRunning != second.element.isRunning { return first.element.isRunning }
            let dates = (first.element.updatedAt ?? .distantPast, second.element.updatedAt ?? .distantPast)
            return dates.0 == dates.1 ? first.offset < second.offset : dates.0 > dates.1
        }.map(\.element)
    }
}
