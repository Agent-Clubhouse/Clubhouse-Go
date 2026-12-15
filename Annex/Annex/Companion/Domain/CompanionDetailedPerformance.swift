import Foundation
import ClubhouseTransport
#if canImport(Darwin)
import Darwin
#endif
#if canImport(UIKit)
import UIKit
#endif

/// Detailed mode owns no UI and publishes no per-record observation. Its only
/// retained owners are a weak Store and one explicitly cancelled sampling task.
@MainActor enum CompanionDetailedPerformance {
    typealias Record = AnnexDetailedPerformanceRecord
    static let preference = "localDetailedPerformanceCapture"
    // Remains opt-in unless exact-head paired smoothness/CPU evidence meets the
    // documented threshold. An explicit preference always wins over this default.
    static let defaultEnabled = false
    private(set) static var enabled = false
    private(set) static var foreground = false
    private(set) static var ready = false
    private static var generation: UInt64 = 0
    private static var epoch: UInt64 = 0
    private static var clearing = false
    private static var lastActivity: Record.Activity = .unknown
    private static var session = Record.Label.random()
    private static var sessionOrigin = DispatchTime.now().uptimeNanoseconds
    private static var externalActivity: UInt64 = 0
    private static var lastExternal: UInt64 = 0
    private static var lastRedrawHandle: ObjectIdentifier?
    private static var lastRedrawRevision: UInt64 = 0
    private static var frameCounts = Record.Frames()
    private static var typing = Record.InputLatency(.typing)
    private static var scroll = Record.InputLatency(.scroll)
    private static var typingStart: UInt64?
    private static var scrollStart: UInt64?
    private static var typingInputs: UInt64 = 0
    private static var scrollInputs: UInt64 = 0
    private static var armedActivity: UInt64 = 0
    private static var captureGeneration: AnnexDiagnosticsCaptureGeneration?
    private static var salt: Data?
    private static var labels: [CompanionTarget: Record.Label] = [:]
    private static var buffer = AnnexDetailedPerformanceBuffer(limits: .main)
    private struct ApplicationKey: Hashable { let target: CompanionTarget; let sequence: Int; let session: String? }
    private static var pendingApplications: [ApplicationKey: AnnexDiagnosticsLocalCorrelation] = [:]
    private static var projected: [AnnexDiagnosticsLocalCorrelation: UInt64] = [:]
    private static var applicationExpected: Set<AnnexDiagnosticsLocalCorrelation> = []
    private static var activeUpdates: Set<AnnexDiagnosticsLocalCorrelation> = []
    private static var phaseJoinsDropped: UInt64 = 0
    private static var flushTask: Task<Void, Never>?
    private static var flushSequence: UInt64 = 0
    private static weak var store: CompanionStore?
    private static var lastUsage: Usage?
    private static var lastMainCPU: UInt64 = 0
    private static var lastSample: UInt64 = 0
    private static var canObserveChat: Bool {
        guard enabled, foreground, ready, CompanionPerformance.visibleTarget != nil else { return false }
        #if canImport(UIKit)
        guard UIApplication.shared.applicationState == .active else { return false }
        #endif
        return true
    }
    static var frameObservationRequested: Bool {
        canObserveChat && (typingStart != nil || scrollStart != nil
            || (lastExternal != 0 && DispatchTime.now().uptimeNanoseconds - lastExternal < 1_000_000_000))
    }
    static var hasPendingRecords: Bool { buffer.count > 0 || !buffer.dropped.isEmpty || AnnexDetailedPerformanceAdmission.hasTransportActivity }

    #if DEBUG
    static var testingScheduledCapture: Bool { flushTask != nil }
    static var testingActivity: UInt64 { externalActivity }
    static var testingRecords: [Record] { var copy = buffer; return copy.take().records }
    #endif

    static func configure(store: CompanionStore) async {
        self.store = store
        let preferred = UserDefaults.standard.object(forKey: preference) as? Bool ?? defaultEnabled
        await setEnabled(preferred, remember: false)
    }
    static func setEnabled(_ value: Bool, remember: Bool = true) async {
        if remember { UserDefaults.standard.set(value, forKey: preference) }
        guard value != enabled else { return }
        var final: Capture?
        if enabled && ready {
            finishPendingInputs(); emit(.lifecycle(.captureStopped, nil)); final = takeCapture()
        }
        generation &+= 1; flushTask?.cancel(); flushTask = nil
        enabled = value; ready = false
        AnnexDetailedPerformanceAdmission.setActive(false); resetPhaseJoins()
        if let final { await persist(final) }
        if value && foreground { await prepare() }
    }
    static func activate(_ value: Bool, store: CompanionStore) async {
        guard !value || !Task.isCancelled else { return }
        self.store = store
        var final: Capture?
        if !value && foreground {
            finishPendingInputs(); emit(.lifecycle(.background, nil)); final = takeCapture()
        }
        // Admission and task cancellation happen before the first await. Final
        // foreground records may finish persisting, but background work is refused.
        foreground = value
        generation &+= 1; flushTask?.cancel(); flushTask = nil; ready = false
        AnnexDetailedPerformanceAdmission.setActive(false); resetPhaseJoins()
        lastUsage = nil; lastMainCPU = 0; lastSample = 0
        if let final { await persist(final) }
        if value && enabled { await prepare() }
    }
    private static func resetPhaseJoins() {
        pendingApplications.removeAll(keepingCapacity: true); projected.removeAll(keepingCapacity: true)
        applicationExpected.removeAll(keepingCapacity: true); activeUpdates.removeAll(keepingCapacity: true)
    }
    private static func prepare() async {
        guard !clearing else { return }
        let admission = generation
        let material = try? await AnnexPerformanceLog.shared.identityMaterial()
        let writerEpoch = await AnnexDetailedPerformanceLog.shared.currentEpoch()
        guard !Task.isCancelled, admission == generation, enabled, foreground, !clearing, let material else { return }
        salt = material.salt; captureGeneration = material.captureGeneration; epoch = writerEpoch; ready = true
        AnnexDetailedPerformanceAdmission.configure(session: session, generation: material.captureGeneration, originNanoseconds: sessionOrigin)
        AnnexDetailedPerformanceAdmission.setActive(true)
        #if DEBUG
        let configuration: Record.Build.Configuration = .debug
        #else
        let configuration: Record.Build.Configuration = .release
        #endif
        let build = Record.Build(version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                                 build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String, configuration: configuration)
        emit(.lifecycle(.captureStarted, build)); emit(.lifecycle(.foreground, nil))
        if let target = CompanionPerformance.visibleTarget { emit(.lifecycle(.chatOpened, nil), target: target) }
        armIfNeeded()
    }
    private static func label(_ target: CompanionTarget) -> Record.Label? {
        guard let salt else { return nil }
        if let label = labels[target] { return label }
        if labels.count >= 128, let victim = labels.keys.first(where: { $0 != CompanionPerformance.visibleTarget }) { labels[victim] = nil }
        let value = Record.Label(salt: salt, host: target.hostID, project: target.projectID, agent: target.agentID)
        labels[target] = value; return value
    }
    /// Event/task callsites only. Never called by a view body or projection getter.
    static func emit(_ payload: Record.Payload, target: CompanionTarget? = nil, external: Bool = true,
                     atMilliseconds: Int64? = nil, relativeMicroseconds: UInt64? = nil) {
        guard enabled, foreground, ready, let captureGeneration else { return }
        if external { externalActivity &+= 1; lastExternal = DispatchTime.now().uptimeNanoseconds }
        let metadata = target.flatMap { store?.agent(for: $0) }.map { CompanionPerformance.metadata(agent: $0) }
        var value = Record(session: session, captureGeneration: captureGeneration,
                           relativeMicroseconds: relativeMicroseconds ?? ((DispatchTime.now().uptimeNanoseconds - sessionOrigin) / 1_000),
                           payload: payload, chat: target.flatMap { label($0) }, screen: CompanionPerformance.currentScreen,
                           agentKind: metadata?.0 ?? .unknown, provider: metadata?.1 ?? .unknown)
        if let atMilliseconds { value.unixMilliseconds = atMilliseconds }
        buffer.insert(value)
    }
    static func interval(_ value: AnnexPerformanceRecord) {
        guard enabled, foreground, ready, let captureGeneration else { return }
        externalActivity &+= 1; lastExternal = DispatchTime.now().uptimeNanoseconds
        buffer.insert(.init(session: session, captureGeneration: captureGeneration,
                            relativeMicroseconds: (DispatchTime.now().uptimeNanoseconds - sessionOrigin) / 1_000, payload: .interval(value), chat: value.chat,
                            screen: value.screen, agentKind: value.agentKind, provider: value.provider))
    }
    struct Span {
        fileprivate let generation: UInt64
        fileprivate let start: UInt64
    }
    static func begin() -> Span? { enabled && foreground && ready && !clearing ? Span(generation: generation, start: DispatchTime.now().uptimeNanoseconds) : nil }
    private static func current(_ span: Span?) -> Span? {
        guard let span, span.generation == generation, enabled, foreground, ready, !clearing else { return nil }
        return span
    }
    static func work(_ activity: Record.Activity, since token: Span?, target: CompanionTarget? = nil, receipt: AnnexDiagnosticsLocalCorrelation? = nil) {
        guard let token = current(token) else { return }
        let duration = DispatchTime.now().uptimeNanoseconds - token.start
        noteActivity(activity, nanoseconds: duration)
        emit(.work(.init(activity, receipt: receipt, elapsedMicroseconds: duration / 1_000)), target: target)
    }
    struct Update {
        let span: Span
        let target: CompanionTarget?
        let unixMilliseconds: Int64
        let relativeMicroseconds: UInt64
        var value: Record.Update
        let sequence: Int?
        let sessionID: String?
    }
    static func beginUpdate(_ envelope: AnnexEnvelope, target: CompanionTarget?) -> Update? {
        guard let span = begin(), let receipt = envelope.performanceReceipt,
              AnnexDetailedPerformanceAdmission.isCurrent(receipt) else { return nil }
        let now = span.start
        if activeUpdates.count < 256 { activeUpdates.insert(receipt.ordinal) } else { phaseJoinsDropped &+= 1 }
        let received = min(now, receipt.receivedNanoseconds), queued = now - received
        return Update(span: span, target: target,
            unixMilliseconds: Int64(Date().timeIntervalSince1970 * 1_000) - Int64(queued / 1_000_000),
            relativeMicroseconds: received >= sessionOrigin ? (received - sessionOrigin) / 1_000 : 0,
            value: .init(kind: .init(wireKind: envelope.type),
                event: .init(wireKind: envelope.payload?["event"]?["type"]?.string), receipt: receipt.ordinal,
                bytes: receipt.bytes, decodeMicroseconds: receipt.decodeNanoseconds / 1_000,
                queueMicroseconds: (queued - min(queued, receipt.decodeNanoseconds)) / 1_000),
            sequence: envelope.payload?["event"]?["seq"]?.integer.flatMap(Int.init(exactly:)),
            sessionID: envelope.payload?["event"]?["sessionId"]?.string)
    }
    static func expectApplication(_ receipt: AnnexDiagnosticsLocalCorrelation?) {
        guard let receipt, ready, enabled, foreground, activeUpdates.contains(receipt) else { return }
        if applicationExpected.count < 256 { applicationExpected.insert(receipt) } else { phaseJoinsDropped &+= 1 }
    }
    static func measuredProjection(since token: Span?, target: CompanionTarget, receipt: AnnexDiagnosticsLocalCorrelation?) {
        guard let token = current(token) else { return }
        let duration = DispatchTime.now().uptimeNanoseconds - token.start
        noteActivity(.wireProjection, nanoseconds: duration)
        if let receipt, activeUpdates.contains(receipt) {
            if projected.count < 256 { projected[receipt] = duration } else { phaseJoinsDropped &+= 1 }
        } else { work(.wireProjection, since: token, target: target) }
    }
    static func applied(_ event: CompanionEvent, since token: Span?) {
        guard let token = current(token) else { return }
        let target: CompanionTarget?, sequence: Int?
        switch event {
        case .timeline(let value, _, let seq, _, _): target = value; sequence = seq
        case .upsert(let value, _, let seq), .textDelta(let value, _, _, let seq), .streamFinished(let value, _, let seq): target = value; sequence = seq
        default: target = nil; sequence = nil
        }
        let duration = DispatchTime.now().uptimeNanoseconds - token.start
        noteActivity(.eventApply, nanoseconds: duration)
        if let target, let sequence, let receipt = pendingApplications.removeValue(forKey: .init(target: target, sequence: sequence, session: store?.performanceSessionID(for: target))) {
            if buffer.measuredApplication(receipt: receipt, nanoseconds: duration) { return }
            emit(.work(.init(.eventApply, receipt: receipt, elapsedMicroseconds: duration / 1_000, delivery: .latePhase)), target: target)
        } else {
            emit(.work(.init(.eventApply, elapsedMicroseconds: duration / 1_000, delivery: .unmatched)), target: target)
        }
    }
    static func snapshotApplied(_ update: Update?, nanoseconds: UInt64) {
        guard let update, current(update.span) != nil else { return }
        emit(.work(.init(.snapshotApply, receipt: update.value.receipt, elapsedMicroseconds: nanoseconds / 1_000)))
    }
    static func endUpdate(_ update: Update?) {
        guard var update, current(update.span) != nil else { return }
        update.value.elapsedMicroseconds = (DispatchTime.now().uptimeNanoseconds - update.span.start) / 1_000
        if let receipt = update.value.receipt {
            activeUpdates.remove(receipt)
            if let duration = projected.removeValue(forKey: receipt) {
                update.value.projection.add(nanoseconds: duration); update.value.projectionObservation = .measured
            }
            if applicationExpected.remove(receipt) != nil, let target = update.target, let sequence = update.sequence {
                update.value.applicationExpected = true
                if pendingApplications.count >= 256, let victim = pendingApplications.keys.first { pendingApplications[victim] = nil; phaseJoinsDropped &+= 1 }
                pendingApplications[.init(target: target, sequence: sequence, session: update.sessionID)] = receipt
            }
        }
        emit(.update(update.value), target: update.target, atMilliseconds: update.unixMilliseconds, relativeMicroseconds: update.relativeMicroseconds)
    }
    static func connection(_ state: AnnexConnectionState) {
        let value: Record.Network
        switch state {
        case .connecting: value = .init(endpoint: .socket, phase: .started)
        case .connected: value = .init(endpoint: .socket, phase: .completed)
        case .disconnected, .suspended: value = .init(endpoint: .socket, phase: .cancelled)
        case .reconnecting(let attempt, let delay), .retrying(let attempt, let delay, _):
            value = .init(endpoint: .socket, phase: .scheduled, attempt: UInt32(clamping: attempt), delayMilliseconds: finiteMilliseconds(delay))
        case .failed: value = .init(endpoint: .socket, phase: .failed)
        }
        emit(.network(value))
    }
    static func finiteMilliseconds(_ seconds: Double) -> UInt64 {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return UInt64(min(seconds * 1_000, Double(UInt32.max)))
    }
    static func refresh(_ reason: Record.RefreshReason, _ phase: Record.Phase, delayMilliseconds: UInt64 = 0, since token: Span? = nil) {
        if token != nil && current(token) == nil { return }
        emit(.refresh(.init(reason, phase, delayMilliseconds: delayMilliseconds,
                            elapsedMicroseconds: token.map { (DispatchTime.now().uptimeNanoseconds - $0.start) / 1_000 } ?? 0)))
    }
    /// Read the prepared handle after a run-loop turn. A body only increments
    /// scalars; observing its revision here cannot make samples rearm themselves.
    static func observeRedrawActivity() {
        guard enabled, foreground, ready, let counter = CompanionPerformance.visibleCounter else { return }
        let identity = ObjectIdentifier(counter), revision = counter.redrawRevision
        guard revision > 0, identity != lastRedrawHandle || revision != lastRedrawRevision else { return }
        lastRedrawHandle = identity; lastRedrawRevision = revision
        externalActivity &+= 1; lastExternal = DispatchTime.now().uptimeNanoseconds
    }
    static func armIfNeeded() {
        guard flushTask == nil, enabled, foreground, ready,
              externalActivity != armedActivity || AnnexDetailedPerformanceAdmission.hasTransportActivity else { return }
        armedActivity = externalActivity
        flushSequence &+= 1
        let admission = generation, sequence = flushSequence
        flushTask = Task { @MainActor in
            // Rearming below transfers ownership to a different sequence. The
            // completed task must not clear the replacement task's handle.
            defer { if admission == generation && sequence == flushSequence { flushTask = nil } }
            do { try await Task.sleep(for: .seconds(1), tolerance: .milliseconds(200)) } catch { return }
            guard admission == generation, enabled, foreground, ready else { return }
            if CompanionPerformance.visibleTarget != nil { await sampleResources() }
            await flush()
            guard admission == generation, !Task.isCancelled else { return }
            flushTask = nil; armIfNeeded()
        }
    }
    private struct Capture {
        var records: [Record]
        let epoch: UInt64
        let fence: AnnexDiagnosticsCaptureFence.Token
    }
    private static func takeCapture() -> Capture? {
        guard ready else { return nil }
        flushCoalesced()
        let incoming = AnnexDetailedPerformanceAdmission.drainTransport()
        for record in incoming.records { buffer.insert(record) }
        var captured = buffer.take()
        captured.dropped.coalesced &+= incoming.dropped.coalesced
        captured.dropped.updates &+= incoming.dropped.updates
        captured.dropped.critical &+= incoming.dropped.critical
        captured.dropped.phaseJoins &+= incoming.dropped.phaseJoins
        for index in captured.dropped.byKind.indices { captured.dropped.byKind[index] &+= incoming.dropped.byKind[index] }
        captured.dropped.phaseJoins &+= phaseJoinsDropped; phaseJoinsDropped = 0
        if !captured.dropped.isEmpty, let captureGeneration {
            captured.records.append(.init(session: session, captureGeneration: captureGeneration,
                relativeMicroseconds: (DispatchTime.now().uptimeNanoseconds - sessionOrigin) / 1_000,
                payload: .overflow(captured.dropped), screen: CompanionPerformance.currentScreen))
        }
        guard !captured.records.isEmpty else { return nil }
        return .init(records: captured.records, epoch: epoch, fence: AnnexDiagnosticsCaptureFence.capture())
    }
    private static func persist(_ capture: Capture) async {
        guard AnnexDiagnosticsCaptureFence.isCurrent(capture.fence) else { return }
        try? await AnnexDetailedPerformanceLog.shared.append(capture.records, epoch: capture.epoch)
    }
    static func flush() async { if let capture = takeCapture() { await persist(capture) } }
    static func input(_ kind: Record.Interaction) {
        guard canObserveChat else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        lastExternal = now; externalActivity &+= 1
        switch kind {
        case .typing: if typingStart == nil { typingStart = now }; typingInputs &+= 1
        case .scroll: if scrollStart == nil { scrollStart = now }; scrollInputs &+= 1
        }
    }
    static func frame(now: UInt64, previous: UInt64?, expectedMicroseconds: UInt64) {
        guard frameObservationRequested else { return }
        if let previous, now >= previous { frameCounts.add(gapMicroseconds: (now - previous) / 1_000, expectedMicroseconds: expectedMicroseconds) }
        if let start = typingStart, now >= start {
            typing.add(microseconds: (now - start) / 1_000, coalesced: typingInputs > 0 ? typingInputs - 1 : 0)
            typingStart = nil; typingInputs = 0
        }
        if let start = scrollStart, now >= start {
            scroll.add(microseconds: (now - start) / 1_000, coalesced: scrollInputs > 0 ? scrollInputs - 1 : 0)
            scrollStart = nil; scrollInputs = 0
        }
    }
    private static func flushCoalesced() {
        if frameCounts.callbacks > 0 { emit(.frames(frameCounts), target: CompanionPerformance.visibleTarget, external: false); frameCounts = .init() }
        if typing.count > 0 || typing.unmeasuredInputs > 0 { emit(.interaction(typing), target: CompanionPerformance.visibleTarget, external: false); typing = .init(.typing) }
        if scroll.count > 0 || scroll.unmeasuredInputs > 0 { emit(.interaction(scroll), target: CompanionPerformance.visibleTarget, external: false); scroll = .init(.scroll) }
    }
    private static func finishPendingInputs() {
        if typingStart != nil { typing.unmeasuredInputs &+= typingInputs }
        if scrollStart != nil { scroll.unmeasuredInputs &+= scrollInputs }
        typingStart = nil; scrollStart = nil; typingInputs = 0; scrollInputs = 0
    }
    static func willChangeVisibleChat(to next: CompanionTarget?) {
        guard next != CompanionPerformance.visibleTarget else { return }
        finishPendingInputs(); flushCoalesced()
        if let previous = CompanionPerformance.visibleTarget { emit(.lifecycle(.chatClosed, nil), target: previous) }
        lastExternal = 0; lastRedrawHandle = nil; lastRedrawRevision = 0
    }
    static func openedVisibleChat(_ target: CompanionTarget) { emit(.lifecycle(.chatOpened, nil), target: target) }
    static func resetActivity() { lastActivity = .unknown }
    static func noteActivity(_ activity: Record.Activity, nanoseconds: UInt64) {
        if enabled && foreground && ready && nanoseconds >= 100_000_000 { lastActivity = activity }
    }
    static func stall(_ value: AnnexPerformanceRecord.Stall, mainThreadMicroseconds: UInt64? = nil) {
        emit(.stall(.init(value, activity: lastActivity, mainThreadMicroseconds: mainThreadMicroseconds)), target: CompanionPerformance.visibleTarget)
    }
    static func resumeAfterClear() async { clearing = false; if enabled && foreground { await prepare() } }
    static func invalidateForClear() {
        clearing = true
        generation &+= 1; flushTask?.cancel(); flushTask = nil; ready = false
        AnnexDetailedPerformanceAdmission.setActive(false)
        buffer = .init(limits: .main); labels.removeAll(); pendingApplications.removeAll(); projected.removeAll(); applicationExpected.removeAll(); activeUpdates.removeAll(); phaseJoinsDropped = 0; salt = nil; captureGeneration = nil; session = .random()
        sessionOrigin = DispatchTime.now().uptimeNanoseconds; externalActivity = 0; armedActivity = 0; lastExternal = 0
        lastRedrawHandle = nil; lastRedrawRevision = 0
        frameCounts = .init(); typing = .init(.typing); scroll = .init(.scroll)
        typingStart = nil; scrollStart = nil; typingInputs = 0; scrollInputs = 0
        lastUsage = nil; lastMainCPU = 0; lastSample = 0
    }
    static func clearFiles() async throws { try await AnnexDetailedPerformanceLog.shared.clear() }
    nonisolated struct Usage: Sendable {
        var resident: UInt64 = 0, footprint: UInt64 = 0, user: UInt64 = 0, system: UInt64 = 0
        var memoryKnown = false, cpuKnown = false
    }
    nonisolated static func processUsage() -> Usage {
        var result = Usage()
        #if canImport(Darwin)
        var usage = rusage()
        if getrusage(RUSAGE_SELF, &usage) == 0 {
            result.cpuKnown = true
            result.user = UInt64(max(0, usage.ru_utime.tv_sec)) * 1_000_000 + UInt64(max(0, usage.ru_utime.tv_usec))
            result.system = UInt64(max(0, usage.ru_stime.tv_sec)) * 1_000_000 + UInt64(max(0, usage.ru_stime.tv_usec))
        }
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { value in
            value.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        if status == KERN_SUCCESS { result.resident = info.resident_size; result.footprint = info.phys_footprint; result.memoryKnown = true }
        #endif
        return result
    }
    static func mainCPU() -> UInt64 {
        #if canImport(Darwin)
        var value = timespec(); guard clock_gettime(CLOCK_THREAD_CPUTIME_ID, &value) == 0 else { return 0 }
        return UInt64(value.tv_sec) * 1_000_000 + UInt64(value.tv_nsec) / 1_000
        #else
        return 0
        #endif
    }
    private static func sampleResources() async {
        guard canObserveChat else { return }
        let admission = generation
        let usage = await Task.detached(priority: .utility) { processUsage() }.value
        guard admission == generation, canObserveChat else { return }
        let now = DispatchTime.now().uptimeNanoseconds / 1_000, main = mainCPU()
        var resource = Record.Resources()
        resource.residentBytes = usage.resident; resource.physicalFootprintBytes = usage.footprint
        resource.memoryObservation = usage.memoryKnown ? .measured : .notObservedAtCapture
        if let previous = lastUsage, usage.cpuKnown, previous.cpuKnown, main > 0, lastMainCPU > 0 {
            resource.userMicroseconds = usage.user >= previous.user ? usage.user - previous.user : 0
            resource.systemMicroseconds = usage.system >= previous.system ? usage.system - previous.system : 0
            resource.mainThreadMicroseconds = main >= lastMainCPU ? main - lastMainCPU : 0
            resource.elapsedMicroseconds = now - lastSample; resource.cpuObservation = .measured
        }
        #if os(iOS)
        resource.lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let thermal = ProcessInfo.processInfo.thermalState.rawValue
        resource.thermal = (0...3).contains(thermal) ? thermal : -1
        #endif
        emit(.resources(resource), external: false)
        lastUsage = usage; lastSample = now; lastMainCPU = main
    }
}
