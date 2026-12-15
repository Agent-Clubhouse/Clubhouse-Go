import Foundation
import ClubhouseTransport

/// Main-actor scalar aggregation only. Raw target keys stay in memory and never enter the wire model.
@MainActor enum CompanionPerformance {
    typealias Record = AnnexPerformanceRecord
    static var enabled = true { didSet { AnnexPerformanceIngress.shared.setActive(enabled && foreground) } }
    private(set) static var foreground = false
    private static var salt: Data?
    private static var records: [CompanionTarget: Record] = [:]
    private static var appRecord = Record()
    private static var started = DispatchTime.now().uptimeNanoseconds
    static var currentScreen: Record.Screen = .other
    static var visibleTarget: CompanionTarget?
    // Attribution is reset on every wake. Only a measured synchronous scope >=100 ms
    // can explain a recovered stall; short work followed by opaque UIKit work stays unknown.
    private(set) static var stallActivity: Record.Activity = .unknown
    static func resetActivity() { stallActivity = .unknown }
    @discardableResult static func synchronousActivity(_ activity: Record.Activity, since start: UInt64) -> UInt64 {
        guard start != 0, enabled, foreground else { return 0 }
        let duration = DispatchTime.now().uptimeNanoseconds - start
        if duration >= 100_000_000 { stallActivity = activity }
        return duration
    }
    static var keyboardOpen = false
    static var mountedRows: [CompanionTarget: Int] = [:]

    static func activate(_ active: Bool) async {
        if active && !foreground { started = DispatchTime.now().uptimeNanoseconds; resetActivity() }
        foreground = active
        AnnexPerformanceIngress.shared.setActive(active && enabled)
        if active, salt == nil { salt = try? await AnnexPerformanceLog.shared.salt() }
        // Do not charge suspended time or retain pending background event/redraw counts.
        if !active { clear() }
    }
    static func clear() {
        records.removeAll(keepingCapacity: true); appRecord = Record(); _ = AnnexPerformanceIngress.shared.drain()
        started = DispatchTime.now().uptimeNanoseconds
    }
    private static func admit(_ target: CompanionTarget) -> Bool {
        guard enabled, foreground, let salt else { return false }
        if records[target] == nil {
            guard records.count < 32 else { return false }
            records[target] = Record(chat: .init(salt: salt, host: target.hostID, project: target.projectID, agent: target.agentID))
        }
        return true
    }
    static func redraw(_ part: Record.Part, target: CompanionTarget?) {
        guard let target, admit(target) else { return }
        records[target]!.redraws[part.rawValue] += 1
    }
    static func begin() -> UInt64 { enabled && foreground ? DispatchTime.now().uptimeNanoseconds : 0 }
    static func end(_ work: Record.Work, target: CompanionTarget, since start: UInt64) {
        guard start != 0, admit(target) else { return }
        let activity: Record.Activity = work == .transcriptProjection ? .transcriptProjection : .eventApply
        records[target]!.work[work.rawValue].add(nanoseconds: synchronousActivity(activity, since: start))
    }
    static func incoming(target: CompanionTarget, kind: Record.Event) {
        guard admit(target) else { return }; records[target]!.events[kind.rawValue] += 1
    }
    static func applied(_ event: CompanionEvent, since start: UInt64) {
        let target: CompanionTarget
        switch event {
        case .timeline(let value, _, _, _, _), .upsert(let value, _, _), .textDelta(let value, _, _, _), .streamFinished(let value, _, _): target = value
        default:
            guard start != 0, enabled, foreground else { return }
            appRecord.work[Record.Work.eventApplication.rawValue].add(nanoseconds: synchronousActivity(.eventApply, since: start))
            return
        }
        end(.eventApplication, target: target, since: start)
    }
    static func stall(milliseconds: Int) {
        guard enabled, foreground, milliseconds >= 100 else { return }
        let screen = currentScreen
        let stall = Record.Stall(milliseconds: milliseconds, screen: screen, activity: stallActivity)
        if let target = visibleTarget, admit(target) {
            if records[target]!.stalls.count < 20 { records[target]!.stalls.append(stall) }
            else { records[target]!.droppedStalls += 1 }
        } else {
            if appRecord.stalls.count < 20 { appRecord.stalls.append(stall) }
            else { appRecord.droppedStalls += 1 }
        }
    }
    static func metadata(agent: CompanionAgent) -> (Record.AgentKind, Record.Provider) {
        let kind: Record.AgentKind = agent.isDispatcher ? .dispatcher : agent.isQuick ? .quick : .durable
        let provider: Record.Provider = switch agent.orchestrator {
        case "codex", "codex-cli": .codex
        case "claude-code": .claude
        case "copilot-cli": .copilot
        case "gemini-cli": .gemini
        case "antigravity-cli": .antigravity
        default: .unknown
        }
        return (kind, provider)
    }
    /// Scans values once per interval, never encodes them. UTF-8 counts use cached native string storage.
    static func state(items: [CompanionTimelineItem]) -> Record.State {
        var result = Record.State(); result.transcriptItems = items.count
        for item in items {
            let bytes: Int
            switch item {
            case .message(let message): bytes = message.text.utf8.count; result.streaming = result.streaming || message.isStreaming
            case .tool(let tool):
                bytes = tool.output?.utf8.count ?? 0
                if tool.output != nil { result.toolOutputs += 1; result.toolOutputBytes += bytes }
            case .approval(let approval): bytes = 0; result.approvalPending = result.approvalPending || approval.resolution == .pending
            case .question(let question): bytes = 0; result.questionPending = result.questionPending || question.resolution == .pending
            case .notice(_, let text): bytes = text.utf8.count
            case .voiceCall: bytes = 0
            }
            result.transcriptBytes += bytes; result.largestItemBytes = max(result.largestItemBytes, bytes)
        }
        return result
    }
    static func drain(store: CompanionStore, lowPower: Bool, thermal: Int) -> [Record] {
        guard enabled, foreground else { return [] }
        // Emit even a completely quiet visible chat: continuing redraw/event loops stand out from zeros.
        if let target = visibleTarget { _ = admit(target) }
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = Int((now - started) / 1_000_000)
        var values = records.map { target, value in
            var value = value
            value.unixMilliseconds = Int64(Date().timeIntervalSince1970 * 1_000)
            value.intervalMilliseconds = elapsed
            value.screen = currentScreen
            if let agent = store.agent(for: target) { (value.agentKind, value.provider) = metadata(agent: agent) }
            value.state = state(items: store.conversation(for: target).items)
            let viewport = store.readingBookmark(for: target).viewport
            value.state.scrolledUp = viewport.hasLaterEntries || viewport.metrics.map { !$0.isAtLatest } == true
            value.state.mountedRows = mountedRows[target] ?? 0
            value.state.keyboardOpen = keyboardOpen
            value.state.lowPower = lowPower; value.state.thermal = thermal
            return value
        }
        let workspace = AnnexPerformanceIngress.shared.drain()
        if !workspace.isEmpty { appRecord.workspace = workspace }
        if !appRecord.stalls.isEmpty || appRecord.workspace != nil || appRecord.work.contains(where: { $0.count > 0 }) {
            appRecord.screen = currentScreen
            appRecord.unixMilliseconds = Int64(Date().timeIntervalSince1970 * 1_000)
            appRecord.intervalMilliseconds = elapsed
            appRecord.state.keyboardOpen = keyboardOpen
            appRecord.state.lowPower = lowPower
            appRecord.state.thermal = thermal
            values.append(appRecord)
            appRecord = Record()
        }
        records.removeAll(keepingCapacity: true); started = now
        return values
    }
}
