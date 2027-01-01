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
        typealias Exit = (index: Int, completedAt: Date)
        var exits: [Exit] = []
        // Collect in reverse so a stable sort puts later arrivals first on ties.
        for index in agents.indices.reversed() where hasFinished(agents[index]) {
            let id = agents[index].id
            if agents.count == 1 ? desktop.contains(where: { $0.target == id }) : listed.contains(id) { continue }
            if dismissed.contains(id) { continue }
            exits.append((index, min(agents[index].lastActivity ?? now, now)))
        }

        func run(_ exit: Exit) -> CompanionFinishedRun {
            let agent = agents[exit.index]
            return .init(target: agent.id, name: agent.name, mission: agent.subtitle, exitCode: agent.exitCode,
                         status: agent.status, completedAt: exit.completedAt)
        }

        // One insertion needs no sort. For unordered dates, insert in the original agent order.
        guard exits.count > 1, !exits.contains(where: { $0.completedAt.timeIntervalSinceReferenceDate.isNaN }) else {
            var runs = desktop
            for exit in exits.reversed() {
                runs.insert(run(exit), at: runs.firstIndex { $0.completedAt <= exit.completedAt } ?? runs.endIndex)
            }
            return runs
        }

        // Each exit belongs before the first equal or older desktop row. For an older
        // exit that position can only move forward, even if the desktop is unsorted.
        exits.sort { $0.completedAt > $1.completedAt }
        var runs: [CompanionFinishedRun] = []
        runs.reserveCapacity(desktop.count + exits.count)
        var next = 0
        for exit in exits {
            while next < desktop.count, !(desktop[next].completedAt <= exit.completedAt) {
                runs.append(desktop[next])
                next += 1
            }
            runs.append(run(exit))
        }
        runs.append(contentsOf: desktop[next...])
        return runs
    }
}
