import Foundation
import Markdown

/// A quick agent that has exited, kept until it's dismissed: one row of the desktop's "Finished, waiting on you"
/// (Clubhouse `ProjectStartPage.tsx`, `quickAgentStore.ts`).
///
/// The desktop sends its list in the snapshot (`finishedQuickAgents`, Clubhouse #2468).
struct CompanionFinishedRun: Identifiable, Sendable, Equatable {
    var target: CompanionTarget
    var name: String
    var mission: String
    /// The process exit code, when the desktop's `agent:completed` reached the phone.
    var exitCode: Int?
    var status: CompanionAgentStatus
    var completedAt: Date
    /// The agent's own summary, in Markdown. Only the desktop's list has it.
    var summary: String?
    var id: CompanionTarget { target }

    /// The desktop shows the mission, or the name when there is none.
    var title: String { mission.isEmpty ? name : mission }
    /// The desktop's second line is "Exited with code N" for a non-zero exit, else the agent's summary as plain text.
    /// The desktop falls back to a file count, which doesn't reach the phone, so a run without a summary says it finished.
    var detail: String {
        if status == .stopped { return "Cancelled" }
        if let exitCode, exitCode != 0 { return "Exited with code \(exitCode)" }
        if status == .failed { return "Stopped with an error" }
        return summary.map(Self.plainText).flatMap { $0.isEmpty ? nil : $0 } ?? "Finished"
    }
    /// A non-zero exit, unless the user stopped it.
    var failed: Bool { status != .stopped && ((exitCode ?? 0) != 0 || status == .failed) }

    /// Markdown as one line of text, as the desktop's `markdownToPlainText`: formatting, links and code fences dropped.
    static func plainText(_ markdown: String) -> String {
        var words = ""
        func walk(_ markup: any Markup) {
            switch markup {
            case let text as Text: words.append(text.string)
            case let code as InlineCode: words.append(code.code)
            case let block as CodeBlock: words.append(block.code)
            case is SoftBreak, is LineBreak: words.append(" ")
            default:
                for child in markup.children { walk(child) }
                if markup is BlockMarkup { words.append(" ") }
            }
        }
        walk(Document(parsing: markdown))
        return words.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The desktop's `ago`: "just now", then minutes, hours and days, each rounded.
    static func ago(_ date: Date, now: Date) -> String {
        let minutes = max(0, Int((now.timeIntervalSince(date) / 60).rounded()))
        if minutes < 1 { return "just now" }
        if minutes < 60 { return "\(minutes)m ago" }
        let hours = Int((Double(minutes) / 60).rounded())
        if hours < 24 { return "\(hours)h ago" }
        return "\(Int((Double(hours) / 24).rounded()))d ago"
    }
}

/// The desktop's finished list, plus quick agents that have only just exited.
enum CompanionFinishedRuns {
    /// A quick agent whose process has exited, however it ended.
    static func hasFinished(_ agent: CompanionAgent) -> Bool { agent.isQuick && agent.hasExited }

    /// A project's list: the desktop's entries in its order, then any quick agent the phone has seen exit that the
    /// desktop hasn't listed yet (its snapshot follows the exit). For an agent in both, the desktop's entry wins.
    /// Agents dismissed on this phone stay out.
    static func merged(desktop: [CompanionFinishedRun], exited agents: [CompanionAgent], dismissed: Set<CompanionTarget>, now: Date) -> [CompanionFinishedRun] {
        // Most refreshes have no new exits. A single agent needs only a direct lookup.
        lazy var listed = Set(desktop.lazy.map(\.target))
        var added: [CompanionFinishedRun] = []
        for agent in agents where hasFinished(agent) && !dismissed.contains(agent.id) {
            if agents.count == 1 ? desktop.contains(where: { $0.target == agent.id }) : listed.contains(agent.id) { continue }
            added.append(.init(target: agent.id, name: agent.name, mission: agent.subtitle, exitCode: agent.exitCode,
                               status: agent.status, completedAt: min(agent.lastActivity ?? now, now)))
        }
        // A single insertion needs no sort. Keep insertion semantics for unordered dates too.
        guard added.count > 1, !added.contains(where: { $0.completedAt.timeIntervalSinceReferenceDate.isNaN }) else {
            var runs = desktop
            for run in added {
                runs.insert(run, at: runs.firstIndex { $0.completedAt <= run.completedAt } ?? runs.endIndex)
            }
            return runs
        }

        // Later exits lead on ties. Each joins before the first equal or older desktop
        // entry, so we can walk the desktop once even when its own order is irregular.
        added.reverse()
        added.sort { $0.completedAt > $1.completedAt }
        var runs: [CompanionFinishedRun] = []
        runs.reserveCapacity(desktop.count + added.count)
        var next = 0
        for entry in desktop {
            while next < added.count, entry.completedAt <= added[next].completedAt {
                runs.append(added[next])
                next += 1
            }
            runs.append(entry)
        }
        runs.append(contentsOf: added[next...])
        return runs
    }
}
