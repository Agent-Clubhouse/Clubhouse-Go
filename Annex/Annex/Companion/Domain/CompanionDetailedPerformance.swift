import Foundation
import ClubhouseTransport
#if canImport(Darwin)
import Darwin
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
    private static var buffer = AnnexDetailedPerformanceBuffer()
    private static var flushTask: Task<Void, Never>?
    private static weak var store: CompanionStore?
    private static var lastUsage: Usage?
    private static var lastMainCPU: UInt64 = 0
    private static var lastSample: UInt64 = 0
    static var frameObservationRequested: Bool {
        enabled && foreground && ready && CompanionPerformance.visibleTarget != nil && lastExternal != 0
            && DispatchTime.now().uptimeNanoseconds - lastExternal < 1_000_000_000
    }
    static var hasPendingRecords: Bool { buffer.count > 0 || !buffer.dropped.isEmpty }

    static func configure(store: CompanionStore) async {
        self.store = store
        let preferred = UserDefaults.standard.object(forKey: preference) as? Bool ?? defaultEnabled
        await setEnabled(preferred, remember: false)
    }
    static func setEnabled(_ value: Bool, remember: Bool = true) async {
        if remember { UserDefaults.standard.set(value, forKey: preference) }
        guard value != enabled else { return }
        if enabled && ready { emit(.lifecycle(.captureStopped, nil)); await flush() }
        generation &+= 1; flushTask?.cancel(); flushTask = nil
        enabled = value; ready = false
        AnnexDetailedPerformanceAdmission.setActive(false)
        if value && foreground { await prepare() }
    }
    static func activate(_ value: Bool, store: CompanionStore) async {
        self.store = store
        if !value && foreground {
            emit(.lifecycle(.background, nil)); await flush()
        }
        foreground = value
        generation &+= 1; flushTask?.cancel(); flushTask = nil; ready = false
        AnnexDetailedPerformanceAdmission.setActive(false)
        lastUsage = nil; lastMainCPU = 0; lastSample = 0
        if value && enabled { await prepare() }
    }
    private static func prepare() async {
        guard !clearing else { return }
        let admission = generation
        let material = try? await AnnexPerformanceLog.shared.identityMaterial()
        let writerEpoch = await AnnexDetailedPerformanceLog.shared.currentEpoch()
        guard admission == generation, enabled, foreground, !clearing, let material else { return }
        salt = material.salt; captureGeneration = material.captureGeneration; epoch = writerEpoch; ready = true
        AnnexDetailedPerformanceAdmission.setActive(true)
        #if DEBUG
        let configuration: Record.Build.Configuration = .debug
        #else
        let configuration: Record.Build.Configuration = .release
        #endif
        let build = Record.Build(version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                                 build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String, configuration: configuration)
        emit(.lifecycle(.captureStarted, build)); emit(.lifecycle(.foreground, nil))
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
    static func emit(_ payload: Record.Payload, target: CompanionTarget? = nil, external: Bool = true) {
        guard enabled, foreground, ready, let captureGeneration else { return }
        if external { externalActivity &+= 1; lastExternal = DispatchTime.now().uptimeNanoseconds }
        let metadata = target.flatMap { store?.agent(for: $0) }.map { CompanionPerformance.metadata(agent: $0) }
        buffer.insert(.init(session: session, captureGeneration: captureGeneration,
                            relativeMicroseconds: (DispatchTime.now().uptimeNanoseconds - sessionOrigin) / 1_000, payload: payload, chat: target.flatMap { label($0) },
                            screen: CompanionPerformance.currentScreen, agentKind: metadata?.0 ?? .unknown, provider: metadata?.1 ?? .unknown))
    }
    static func interval(_ value: AnnexPerformanceRecord) {
        guard enabled, foreground, ready, let captureGeneration else { return }
        externalActivity &+= 1; lastExternal = DispatchTime.now().uptimeNanoseconds
        buffer.insert(.init(session: session, captureGeneration: captureGeneration,
                            relativeMicroseconds: (DispatchTime.now().uptimeNanoseconds - sessionOrigin) / 1_000, payload: .interval(value), chat: value.chat,
                            screen: value.screen, agentKind: value.agentKind, provider: value.provider))
    }
    static func begin() -> UInt64 { enabled && foreground && ready ? DispatchTime.now().uptimeNanoseconds : 0 }
    static func work(_ activity: Record.Activity, since start: UInt64, target: CompanionTarget? = nil, receipt: AnnexDiagnosticsLocalCorrelation? = nil) {
        guard start != 0 else { return }
        let duration = DispatchTime.now().uptimeNanoseconds - start
        noteActivity(activity, nanoseconds: duration)
        emit(.work(.init(activity, receipt: receipt, elapsedMicroseconds: duration / 1_000)), target: target)
    }
    struct Update {
        let start: UInt64
        let target: CompanionTarget?
        var value: Record.Update
    }
    static func beginUpdate(_ envelope: AnnexEnvelope, target: CompanionTarget?) -> Update? {
        let now = begin(); guard now != 0 else { return nil }
        let receipt = envelope.performanceReceipt
        let received = receipt?.receivedNanoseconds ?? now
        return Update(start: now, target: target, value: .init(kind: .init(wireKind: envelope.type),
            event: .init(wireKind: envelope.payload?["event"]?["type"]?.string), receipt: receipt?.ordinal,
            bytes: receipt?.bytes ?? 0, decodeMicroseconds: (receipt?.decodeNanoseconds ?? 0) / 1_000,
            queueMicroseconds: now >= received ? (now - received - min(now - received, receipt?.decodeNanoseconds ?? 0)) / 1_000 : 0))
    }
    static func applied(_ event: CompanionEvent, since start: UInt64) {
        let target: CompanionTarget?
        switch event {
        case .timeline(let value, _, _, _, _), .upsert(let value, _, _), .textDelta(let value, _, _, _), .streamFinished(let value, _, _): target = value
        default: target = nil
        }
        work(.eventApply, since: start, target: target)
    }
    static func endUpdate(_ update: Update?) {
        guard var update else { return }
        update.value.elapsedMicroseconds = (DispatchTime.now().uptimeNanoseconds - update.start) / 1_000
        emit(.update(update.value), target: update.target)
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
    static func refresh(_ reason: Record.RefreshReason, _ phase: Record.Phase, delayMilliseconds: UInt64 = 0, since start: UInt64 = 0) {
        emit(.refresh(.init(reason, phase, delayMilliseconds: delayMilliseconds,
                            elapsedMicroseconds: start == 0 ? 0 : (DispatchTime.now().uptimeNanoseconds - start) / 1_000)))
    }
    static func armIfNeeded() {
        guard flushTask == nil, enabled, foreground, ready, externalActivity != armedActivity else { return }
        armedActivity = externalActivity
        let admission = generation
        flushTask = Task { @MainActor in
            defer { if admission == generation { flushTask = nil } }
            do { try await Task.sleep(for: .seconds(1), tolerance: .milliseconds(200)) } catch { return }
            guard admission == generation, enabled, foreground, ready else { return }
            if CompanionPerformance.visibleTarget != nil { await sampleResources() }
            await flush()
            guard admission == generation, !Task.isCancelled else { return }
            flushTask = nil; armIfNeeded()
        }
    }
    static func flush() async {
        guard ready else { return }
        let admission = generation, expected = epoch
        flushCoalesced()
        var captured = buffer.take()
        if !captured.dropped.isEmpty {
            // Reserve one record for explicit saturation evidence even at capacity.
            if captured.records.count == 256 { captured.records.removeLast(); captured.dropped.critical &+= 1 }
            if let captureGeneration {
                captured.records.append(.init(session: session, captureGeneration: captureGeneration,
                    relativeMicroseconds: (DispatchTime.now().uptimeNanoseconds - sessionOrigin) / 1_000,
                    payload: .overflow(captured.dropped), screen: CompanionPerformance.currentScreen))
            }
        }
        guard admission == generation, !captured.records.isEmpty else { return }
        try? await AnnexDetailedPerformanceLog.shared.append(captured.records, epoch: expected)
    }
    static func input(_ kind: Record.Interaction) {
        guard enabled, foreground, ready, CompanionPerformance.visibleTarget != nil else { return }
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
        if typing.count > 0 { emit(.interaction(typing), target: CompanionPerformance.visibleTarget, external: false); typing = .init(.typing) }
        if scroll.count > 0 { emit(.interaction(scroll), target: CompanionPerformance.visibleTarget, external: false); scroll = .init(.scroll) }
    }
    static func resetActivity() { lastActivity = .unknown }
    static func noteActivity(_ activity: Record.Activity, nanoseconds: UInt64) {
        if enabled && foreground && ready && nanoseconds >= 100_000_000 { lastActivity = activity }
    }
    static func stall(_ value: AnnexPerformanceRecord.Stall) {
        emit(.stall(.init(value, activity: lastActivity)), target: CompanionPerformance.visibleTarget)
    }
    static func resumeAfterClear() async { clearing = false; if enabled && foreground { await prepare() } }
    static func invalidateForClear() {
        clearing = true
        generation &+= 1; flushTask?.cancel(); flushTask = nil; ready = false
        AnnexDetailedPerformanceAdmission.setActive(false)
        buffer = .init(); labels.removeAll(); salt = nil; captureGeneration = nil; session = .random()
        sessionOrigin = DispatchTime.now().uptimeNanoseconds; externalActivity = 0; armedActivity = 0; lastExternal = 0
        frameCounts = .init(); typing = .init(.typing); scroll = .init(.scroll)
        typingStart = nil; scrollStart = nil; typingInputs = 0; scrollInputs = 0
        lastUsage = nil; lastMainCPU = 0; lastSample = 0
    }
    static func clearFiles() async throws { try await AnnexDetailedPerformanceLog.shared.clear() }
    nonisolated struct Usage: Sendable {
        var resident: UInt64 = 0, footprint: UInt64 = 0, user: UInt64 = 0, system: UInt64 = 0
    }
    nonisolated static func processUsage() -> Usage {
        var result = Usage()
        #if canImport(Darwin)
        var usage = rusage()
        if getrusage(RUSAGE_SELF, &usage) == 0 {
            result.user = UInt64(max(0, usage.ru_utime.tv_sec)) * 1_000_000 + UInt64(max(0, usage.ru_utime.tv_usec))
            result.system = UInt64(max(0, usage.ru_stime.tv_sec)) * 1_000_000 + UInt64(max(0, usage.ru_stime.tv_usec))
        }
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { value in
            value.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        if status == KERN_SUCCESS { result.resident = info.resident_size; result.footprint = info.phys_footprint }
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
        let admission = generation
        let usage = await Task.detached(priority: .utility) { processUsage() }.value
        guard admission == generation, ready, enabled, foreground else { return }
        let now = DispatchTime.now().uptimeNanoseconds / 1_000, main = mainCPU()
        if let previous = lastUsage {
            var resource = Record.Resources()
            resource.residentBytes = usage.resident; resource.physicalFootprintBytes = usage.footprint
            resource.userMicroseconds = usage.user >= previous.user ? usage.user - previous.user : 0
            resource.systemMicroseconds = usage.system >= previous.system ? usage.system - previous.system : 0
            resource.mainThreadMicroseconds = main >= lastMainCPU ? main - lastMainCPU : 0
            resource.elapsedMicroseconds = now - lastSample
            #if os(iOS)
            resource.lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            resource.thermal = ProcessInfo.processInfo.thermalState.rawValue
            #endif
            emit(.resources(resource), external: false)
        }
        lastUsage = usage; lastSample = now; lastMainCPU = main
    }
}
