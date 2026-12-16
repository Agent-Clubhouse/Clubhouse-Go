import Foundation
import ClubhouseTransport

/// Scalar aggregation; raw target keys stay in memory and never enter the wire model.
@MainActor enum CompanionPerformance {
    typealias Record = AnnexPerformanceRecord
    static let cleared = Notification.Name("CompanionPerformanceCleared")
    #if DEBUG
    private static var testBaseLog: AnnexPerformanceLog?
    private static var testDetailedLog: AnnexDetailedPerformanceLog?
    static func useTestingLogs(base: AnnexPerformanceLog?, detailed: AnnexDetailedPerformanceLog?) {
        testBaseLog = base; testDetailedLog = detailed
    }
    #endif
    static var baseLog: AnnexPerformanceLog {
        #if DEBUG
        if let testBaseLog { return testBaseLog }
        #endif
        return .shared
    }
    static var detailedLog: AnnexDetailedPerformanceLog {
        #if DEBUG
        if let testDetailedLog { return testDetailedLog }
        #endif
        return .shared
    }
    static var enabled = true { didSet { updateAdmission() } }
    private(set) static var foreground = false
    private static var saltGeneration = 0
    private static var clearing = false
    private static var clearTask: Task<Void, Error>?
    private static var logEpoch: UInt64?
    private static var salt: Data?
    private static var counters: [CompanionTarget: AnnexPerformanceCounter] = [:]
    private static var appRecord = Record()
    private static var started = DispatchTime.now().uptimeNanoseconds
    static var currentScreen: Record.Screen = .other
    private(set) static var clearBoundaryNanoseconds: UInt64 = 0
    private(set) static var clearBoundaryCPU: UInt64?
    static var visibleTarget: CompanionTarget?
    static var visibleCounter: AnnexPerformanceCounter? { visibleTarget.flatMap { counters[$0] } }
    static var keyboardOpen = false
    static var mountedRows: [CompanionTarget: Int] = [:]
    private(set) static var stallActivity: Record.Activity = .unknown
    static func resetActivity() {
        #if DEBUG
        guard testOwnsCurrentRecording else { return }
        #endif
        stallActivity = .unknown; CompanionDetailedPerformance.resetActivity()
    }
    #if DEBUG
    // Test fixtures can own workspace admission without activating process-wide transport ingress.
    static var testWorkspaceIngress: AnnexPerformanceIngress?
    @TaskLocal private static var testRecordingOwner: UInt64?
    private static var activeTestRecordingOwner: UInt64?
    private static var nextTestRecordingOwner: UInt64 = 0
    /// Fixture child tasks inherit ownership; unrelated tasks cannot mutate the recorder while it is reserved.
    static func withTestRecordingScope<T>(_ operation: @MainActor () async throws -> T) async rethrows -> T {
        precondition(activeTestRecordingOwner == nil, "Overlapping recorder test scopes")
        nextTestRecordingOwner &+= 1
        let owner = nextTestRecordingOwner
        activeTestRecordingOwner = owner
        defer { activeTestRecordingOwner = nil }
        return try await $testRecordingOwner.withValue(owner) { try await operation() }
    }
    private static var testOwnsCurrentRecording: Bool {
        guard let owner = activeTestRecordingOwner else { return true }
        return owner == testRecordingOwner
    }
    #endif
    private static var workspaceIngress: AnnexPerformanceIngress {
        #if DEBUG
        if let testWorkspaceIngress { return testWorkspaceIngress }
        #endif
        return .shared
    }
    private static func updateAdmission() {
        #if DEBUG
        guard testOwnsCurrentRecording else { return }
        #endif
        workspaceIngress.setActive(enabled && foreground && !clearing)
        for counter in counters.values { counter.setEnabled(enabled && foreground && !clearing) }
    }
    @discardableResult static func synchronousActivity(_ activity: Record.Activity, since start: UInt64) -> UInt64 {
        #if DEBUG
        guard testOwnsCurrentRecording else { return 0 }
        #endif
        guard start != 0, enabled, foreground, !clearing else { return 0 }
        let duration = DispatchTime.now().uptimeNanoseconds - start
        if duration >= 100_000_000 { stallActivity = activity }
        let detailed: AnnexDetailedPerformanceRecord.Activity = switch activity {
        case .snapshotApply: .snapshotApply
        case .eventApply: .eventApply
        case .transcriptProjection: .transcriptProjection
        case .layout: .layout
        case .unknown: .unknown
        }
        CompanionDetailedPerformance.noteActivity(detailed, nanoseconds: duration)
        return duration
    }
    static func pauseImmediately() {
        #if DEBUG
        guard testOwnsCurrentRecording else { return }
        #endif
        foreground = false; resetActivity(); updateAdmission(); resetCounts()
    }
    static func activate(_ active: Bool) async {
        #if DEBUG
        guard testOwnsCurrentRecording else { return }
        #endif
        guard !active || !Task.isCancelled else { return }
        if active && !foreground { started = DispatchTime.now().uptimeNanoseconds; resetActivity() }
        foreground = active; updateAdmission()
        if !active { resetCounts() }
    }
    /// Only chat-opening tasks and event handlers resolve keys. View bodies receive the handle.
    static func open(_ target: CompanionTarget) async -> AnnexPerformanceCounter? {
        #if DEBUG
        guard testOwnsCurrentRecording else { return nil }
        #endif
        guard !clearing else { return nil }
        let generation = saltGeneration
        if salt == nil {
            let loaded = try? await baseLog.identityMaterial()
            guard generation == saltGeneration && !clearing else { return nil }
            salt = loaded?.salt; logEpoch = loaded?.epoch
        }
        return counter(for: target, opening: true)
    }
    private static func counter(for target: CompanionTarget, opening: Bool = false) -> AnnexPerformanceCounter? {
        #if DEBUG
        guard testOwnsCurrentRecording else { return nil }
        #endif
        guard enabled, foreground, !clearing, let salt else { return nil }
        if let counter = counters[target] { return counter }
        if counters.count >= 32 {
            guard opening, let victim = counters.keys.first(where: { $0 != visibleTarget }) else { return nil }
            counters[victim]?.setEnabled(false); counters[victim] = nil
        }
        let counter = AnnexPerformanceCounter(id: .init(salt: salt, host: target.hostID, project: target.projectID, agent: target.agentID))
        counters[target] = counter
        return counter
    }
    private static func resetCounts() {
        for counter in counters.values { _ = counter.take() }
        appRecord = Record(); _ = workspaceIngress.drain()
        started = DispatchTime.now().uptimeNanoseconds
    }
    static func recoverStorageIfNeeded() async {
        #if DEBUG
        guard testOwnsCurrentRecording else { return }
        #endif
        try? await detailedLog.cleanupOrphanedExports()
        let pending = (try? await baseLog.needsClearRecovery()) == true
        let ready = (try? await baseLog.hasReadyAuthority()) == true
        let detailed = (try? await detailedLog.hasStoredSegments()) == true
        if pending || (!ready && detailed) { try? await clearAll(recovering: true) }
    }
    static func clearAll(recovering: Bool = false) async throws {
        #if DEBUG
        guard testOwnsCurrentRecording else { return }
        #endif
        if let clearTask { return try await clearTask.value }
        // All capture/identity/lease state is revoked before the first await.
        clearBoundaryNanoseconds = DispatchTime.now().uptimeNanoseconds
        clearBoundaryCPU = CompanionDetailedPerformance.enabled ? CompanionDetailedPerformance.mainCPU() : nil
        resetActivity()
        AnnexDiagnosticsCaptureFence.invalidate()
        clearing = true; saltGeneration += 1
        for counter in counters.values { counter.setEnabled(false); _ = counter.take() }
        counters.removeAll(); salt = nil; logEpoch = nil; resetCounts(); updateAdmission()
        CompanionDetailedPerformance.invalidateForClear()
        let task = Task { @MainActor in
            // Base commits durable authority before deleting any data or salt.
            try await baseLog.clear(recovering: recovering, deferFinish: true)
            try await CompanionDetailedPerformance.clearFiles()
            try await baseLog.finishClear()
            clearing = false; updateAdmission()
            await CompanionDetailedPerformance.resumeAfterClear()
            NotificationCenter.default.post(name: cleared, object: nil)
        }
        clearTask = task
        defer { clearTask = nil }
        try await task.value
    }
    struct Batch { let records: [Record]; let generation: Int; let epoch: UInt64? }
    static var hasActivity: Bool {
        #if DEBUG
        guard testOwnsCurrentRecording else { return false }
        #endif
        return counters.values.contains(where: { $0.hasActivity }) || !appRecord.stalls.isEmpty
            || appRecord.work.contains(where: { $0.count > 0 }) || workspaceIngress.hasActivity
    }
    static func capture(store: CompanionStore, lowPower: Bool, thermal: Int) -> Batch {
        Batch(records: drain(store: store, lowPower: lowPower, thermal: thermal), generation: saltGeneration, epoch: logEpoch)
    }
    static func persist(_ batch: Batch) async throws {
        #if DEBUG
        guard testOwnsCurrentRecording else { return }
        #endif
        guard !batch.records.isEmpty, batch.generation == saltGeneration, !clearing else { return }
        let epoch: UInt64
        if let known = batch.epoch { epoch = known } else { epoch = await baseLog.currentEpoch() }
        guard batch.generation == saltGeneration, !clearing else { return }
        try await baseLog.append(batch.records, epoch: epoch)
    }
    static func begin() -> UInt64 {
        #if DEBUG
        guard testOwnsCurrentRecording else { return 0 }
        #endif
        return enabled && foreground && !clearing ? DispatchTime.now().uptimeNanoseconds : 0
    }
    static func end(_ work: Record.Work, target: CompanionTarget, since start: UInt64) {
        guard start != 0, let counter = counter(for: target) else { return }
        counter.measured(work, nanoseconds: synchronousActivity(work == .transcriptProjection ? .transcriptProjection : .eventApply, since: start))
    }
    static func endProjection(counter: AnnexPerformanceCounter?, since start: UInt64) {
        #if DEBUG
        guard testOwnsCurrentRecording else { return }
        #endif
        guard start != 0, enabled, foreground else { return }
        let duration = synchronousActivity(.transcriptProjection, since: start)
        counter?.measured(.transcriptProjection, nanoseconds: duration)
    }
    static func incoming(target: CompanionTarget, kind: Record.Event) { counter(for: target)?.incoming(kind) }
    static func applied(_ event: CompanionEvent, since start: UInt64) {
        #if DEBUG
        guard testOwnsCurrentRecording else { return }
        #endif
        let target: CompanionTarget
        switch event {
        case .timeline(let value, _, _, _, _, _), .upsert(let value, _, _, _), .textDelta(let value, _, _, _, _), .streamFinished(let value, _, _, _): target = value
        default:
            guard start != 0, enabled, foreground else { return }
            appRecord.work[Record.Work.eventApplication.rawValue].add(nanoseconds: synchronousActivity(.eventApply, since: start))
            return
        }
        end(.eventApplication, target: target, since: start)
    }
    static func stall(milliseconds: Int, mainThreadMicroseconds: UInt64? = nil) {
        #if DEBUG
        guard testOwnsCurrentRecording else { return }
        #endif
        guard enabled, foreground, !clearing, milliseconds >= 100 else { return }
        let stall = Record.Stall(milliseconds: milliseconds, screen: currentScreen, activity: stallActivity)
        CompanionDetailedPerformance.stall(stall, mainThreadMicroseconds: mainThreadMicroseconds)
        if let target = visibleTarget, let counter = counters[target] { counter.stalled(stall) }
        else if appRecord.stalls.count < 20 { appRecord.stalls.append(stall) }
        else { appRecord.droppedStalls += 1 }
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
        #if DEBUG
        guard testOwnsCurrentRecording else { return [] }
        #endif
        guard enabled, foreground, !clearing else { return [] }
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = Int((now - started) / 1_000_000)
        var values: [Record] = []
        for (target, counter) in counters {
            // Zero activity means no conversation read, projection, scan, encode or write.
            guard var value = counter.take() else { continue }
            value.unixMilliseconds = Int64(Date().timeIntervalSince1970 * 1_000)
            value.intervalMilliseconds = elapsed; value.screen = currentScreen
            if let agent = store.agent(for: target) { (value.agentKind, value.provider) = metadata(agent: agent) }
            value.state = state(items: store.conversation(for: target).items)
            let viewport = store.readingBookmark(for: target).viewport
            value.state.scrolledUp = viewport.hasLaterEntries || viewport.metrics.map { !$0.isAtLatest } == true
            value.state.mountedRows = mountedRows[target] ?? 0
            value.state.keyboardOpen = keyboardOpen; value.state.lowPower = lowPower; value.state.thermal = (-1...3).contains(thermal) ? thermal : -1
            values.append(value)
        }
        let workspace = workspaceIngress.drain()
        if !workspace.isEmpty { appRecord.workspace = workspace }
        if !appRecord.stalls.isEmpty || appRecord.workspace != nil || appRecord.work.contains(where: { $0.count > 0 }) {
            appRecord.screen = currentScreen; appRecord.unixMilliseconds = Int64(Date().timeIntervalSince1970 * 1_000)
            appRecord.intervalMilliseconds = elapsed; appRecord.state.keyboardOpen = keyboardOpen
            appRecord.state.lowPower = lowPower; appRecord.state.thermal = (-1...3).contains(thermal) ? thermal : -1
            values.append(appRecord); appRecord = Record()
        }
        for value in values { CompanionDetailedPerformance.interval(value) }
        started = now
        return values
    }
}
