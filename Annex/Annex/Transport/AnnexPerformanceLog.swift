import Foundation
import CryptoKit

/// Deliberately closed wire vocabulary. No record field accepts free-form text, IDs or content.
nonisolated public struct AnnexPerformanceRecord: Codable, Sendable {
    public enum Screen: String, Codable, Sendable { case other, chat, home, dispatcher, needsYou, agents, search, project, settings, feedback, diagnostics, terminal, content }
    public enum AgentKind: String, Codable, Sendable { case unknown, durable, quick, dispatcher }
    public enum Provider: String, Codable, Sendable { case unknown, codex, claude, copilot, gemini, antigravity }
    public enum Part: Int, CaseIterable, Codable, Sendable { case chat, transcript, footer, card }
    public enum Work: Int, CaseIterable, Codable, Sendable { case eventApplication, transcriptProjection, wireProjection }
    public enum Event: Int, CaseIterable, Codable, Sendable {
        case other, sessionStarted, userMessage, assistantMessage, textDelta, streamFinished, toolStart, toolOutput, toolEnd, approval, question, usage, status, queue, history
        case sessionInfo, sessionState, turnStarted, turnEnded, sessionEnded, queueRemoved, permissionResolved, questionResolved, plan, planDocument, subagent, notice, error, modelChanged, modeChanged, commandsAvailable
        public init(wireKind: String?) {
            self = switch wireKind {
            case "session_started": .sessionStarted
            case "session_info": .sessionInfo
            case "session_state": .sessionState
            case "turn_started": .turnStarted
            case "turn_ended": .turnEnded
            case "session_ended": .sessionEnded
            case "user_message": .userMessage
            case "assistant_message", "agent_message": .assistantMessage
            case "agent_message_chunk", "text_delta", "assistant_delta": .textDelta
            case "stream_finished", "message_end", "assistant_done": .streamFinished
            case "tool_call", "tool_start", "tool_started": .toolStart
            case "tool_call_update", "tool_output": .toolOutput
            case "tool_end", "tool_completed": .toolEnd
            case "permission_request", "approval_request": .approval
            case "permission_resolved", "approval_response": .permissionResolved
            case "question": .question
            case "question_resolved", "question_answer": .questionResolved
            case "usage": .usage
            case "status", "turn_start", "turn_end": .status
            case "queue_state": .queue
            case "queue_removed": .queueRemoved
            case "plan": .plan
            case "plan_document": .planDocument
            case "subagent": .subagent
            case "notice": .notice
            case "error": .error
            case "model_changed": .modelChanged
            case "mode_changed": .modeChanged
            case "commands_available": .commandsAvailable
            default: .other
            }
        }
    }
    public struct ChatID: Codable, Sendable, Hashable {
        private let high: UInt64
        private let low: UInt64
        private init(high: UInt64, low: UInt64) { self.high = high; self.low = low }
        var opaqueBytes: [UInt8] {
            [high, low].flatMap { value in stride(from: 56, through: 0, by: -8).map { UInt8(truncatingIfNeeded: value >> $0) } }
        }
        init(opaqueDigest: [UInt8]) {
            high = opaqueDigest.prefix(8).reduce(0) { ($0 << 8) | UInt64($1) }
            low = opaqueDigest.dropFirst(8).prefix(8).reduce(0) { ($0 << 8) | UInt64($1) }
        }
        public static func random() -> Self {
            .init(high: UInt64.random(in: .min ... .max), low: UInt64.random(in: .min ... .max))
        }
        /// Length-prefix components to avoid ambiguous identities. Salt never enters a record.
        public init(salt: Data, host: String, project: String = "", agent: String) {
            let input = Data("\(host.utf8.count):\(host)\(project.utf8.count):\(project)\(agent.utf8.count):\(agent)".utf8)
            let digest = Array(HMAC<SHA256>.authenticationCode(for: input, using: SymmetricKey(data: salt)))
            high = digest.prefix(8).reduce(0) { ($0 << 8) | UInt64($1) }
            low = digest.dropFirst(8).prefix(8).reduce(0) { ($0 << 8) | UInt64($1) }
        }
    }
    public struct Timing: Codable, Sendable {
        public var count = 0
        public var totalMicroseconds: UInt64 = 0
        public var maxMicroseconds: UInt64 = 0
        public init() {}
        public mutating func add(nanoseconds: UInt64) {
            let us = nanoseconds / 1_000
            count += 1; totalMicroseconds &+= us; maxMicroseconds = max(maxMicroseconds, us)
        }
    }
    public struct State: Codable, Sendable {
        public var streaming = false
        public var approvalPending = false
        public var questionPending = false
        public var scrolledUp = false
        public var keyboardOpen = false
        public var mountedRows = 0
        public var lowPower = false
        /// ProcessInfo.ThermalState raw value, -1 if unavailable.
        public var thermal = -1
        public var transcriptItems = 0
        public var transcriptBytes = 0
        public var toolOutputs = 0
        public var toolOutputBytes = 0
        public var largestItemBytes = 0
        public init() {}
    }
    public enum Activity: String, Codable, Sendable { case snapshotApply, eventApply, transcriptProjection, layout, unknown }
    public struct Workspace: Codable, Sendable {
        public var snapshotCount = 0
        public var snapshotBytes = 0
        public var decode = Timing()
        public var apply = Timing()
        public var catalog = Timing()
        public var restRefreshCount = 0
        public init() {}
        public var isEmpty: Bool { snapshotCount == 0 && apply.count == 0 && catalog.count == 0 && restRefreshCount == 0 }
    }
    public var workspace: Workspace?
    public var schema = 1
    public var unixMilliseconds: Int64
    public var intervalMilliseconds = 0
    public var screen: Screen = .other
    public var chat: ChatID?
    public var agentKind: AgentKind = .unknown
    public var provider: Provider = .unknown
    public var redraws = Array(repeating: 0, count: Part.allCases.count)
    public var events = Array(repeating: 0, count: Event.allCases.count)
    public var work = Array(repeating: Timing(), count: Work.allCases.count)
    public var state = State()
    /// Recovered run-loop stalls. Bounded independently of event/redraw counts.
    public struct Stall: Codable, Sendable {
        public var unixMilliseconds: Int64
        public var durationMilliseconds: Int
        public var screen: Screen
        public var activity: Activity
        public init(milliseconds: Int, screen: Screen, activity: Activity = .unknown) {
            self.unixMilliseconds = Int64(Date().timeIntervalSince1970 * 1_000) - Int64(milliseconds)
            self.durationMilliseconds = milliseconds; self.screen = screen; self.activity = activity
        }
    }
    public var stalls: [Stall] = []
    public var droppedStalls = 0
    public init(at: Date = Date(), chat: ChatID? = nil) {
        unixMilliseconds = Int64(at.timeIntervalSince1970 * 1_000); self.chat = chat
    }
}

/// Exact arguments used by all salt/segment/replacement writes and attribute applications.
/// Exposed as immutable policy so unsupported simulator metadata never substitutes for
/// checking what the production writer actually requests.
nonisolated public enum AnnexPerformanceFilePolicy {
    static func checkIOThread() throws {
        #if os(iOS)
        guard !Thread.isMainThread else { throw AnnexDiagnosticsFailure.unavailable }
        #endif
    }
    #if os(iOS)
    public static let protectionClass = FileProtectionType.completeUntilFirstUserAuthentication
    #endif
    public static var writingOptions: Data.WritingOptions {
        #if os(iOS)
        [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        [.atomic]
        #endif
    }
    static func protect(_ url: URL) throws {
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: protectionClass], ofItemAtPath: url.path)
        #endif
    }
    static func prepareDirectory(_ directory: URL) throws {
        try checkIOThread()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var url = directory
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try url.setResourceValues(values)
        try protect(directory)
    }
    static func removeIfExists(_ url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }
}

/// One serial off-main owner for salt, encoding, rotation, export and deletion. Never a telemetry sink.
public actor AnnexPerformanceLog {
    public static let shared = AnnexPerformanceLog()
    public static let segmentBytes = 200 * 1_024
    public static let segments = 4
    private let directory: URL
    private var segment = 0
    private var epoch: UInt64 = 0
    private var captureGeneration: AnnexDiagnosticsCaptureGeneration?
    private var pendingGeneration: AnnexDiagnosticsCaptureGeneration?
    public init(directory: URL? = nil) {
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LocalPerformance", isDirectory: true)
    }
    private func prepare() throws {
        try AnnexPerformanceFilePolicy.prepareDirectory(directory)
        for url in [directory.appendingPathComponent("salt")] + (0..<Self.segments).map({ file($0) }) where FileManager.default.fileExists(atPath: url.path) {
            try AnnexPerformanceFilePolicy.protect(url)
        }
    }
    public func hasReadyAuthority() throws -> Bool {
        try prepare()
        return (try? AnnexDiagnosticsBaseStorage.header(file(0)).phase) == .ready
    }
    public func needsClearRecovery() throws -> Bool {
        try prepare()
        if let header = try? AnnexDiagnosticsBaseStorage.header(file(0)) { return header.phase == .clearing }
        return FileManager.default.fileExists(atPath: directory.appendingPathComponent("salt").path)
            || (0..<Self.segments).contains { FileManager.default.fileExists(atPath: file($0).path) }
    }
    private func establishGeneration() throws -> AnnexDiagnosticsCaptureGeneration {
        if let captureGeneration { return captureGeneration }
        if let header = try? AnnexDiagnosticsBaseStorage.header(file(0)) {
            guard header.phase == .ready else { throw AnnexDiagnosticsFailure.cancelled }
            captureGeneration = header.generation; return header.generation
        }
        // Orphan/legacy files are never assigned to a new epoch. The cross-ring
        // recovery coordinator must complete their tombstoned cleanup first.
        guard try !needsClearRecovery() else { throw AnnexDiagnosticsFailure.cancelled }
        let generation = AnnexDiagnosticsCaptureGeneration.random()
        try AnnexDiagnosticsBaseStorage.commitHeader(generation, directory: directory)
        captureGeneration = generation; return generation
    }
    public func salt() throws -> Data {
        try prepare()
        _ = try establishGeneration()
        let url = directory.appendingPathComponent("salt")
        if let bytes = try? Data(contentsOf: url), bytes.count == 32 { try AnnexPerformanceFilePolicy.protect(url); return bytes }
        var rng = SystemRandomNumberGenerator()
        let bytes = Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &rng) })
        try bytes.write(to: url, options: AnnexPerformanceFilePolicy.writingOptions)
        try AnnexPerformanceFilePolicy.protect(url)
        return bytes
    }
    public func identityMaterial() throws -> (salt: Data, epoch: UInt64, captureGeneration: AnnexDiagnosticsCaptureGeneration) {
        let bytes = try salt()
        return (bytes, epoch, try establishGeneration())
    }
    public func currentEpoch() -> UInt64 { epoch }
    private func file(_ index: Int) -> URL { directory.appendingPathComponent("performance-\(index).jsonl") }
    /// A terminated line is the commit boundary. Discard an interrupted final write
    /// before the next append can join a good record onto that incomplete JSON.
    private func repairTail(_ url: URL) throws -> Int {
        guard FileManager.default.fileExists(atPath: url.path) else { return 0 }
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        guard size > 0 else { return 0 }
        guard size <= UInt64(Self.segmentBytes) else { try handle.truncate(atOffset: 0); return 0 }
        try handle.seek(toOffset: size - 1)
        if try handle.read(upToCount: 1)?.first == 10 { return Int(size) }
        try handle.seek(toOffset: 0)
        let bytes = try handle.readToEnd() ?? Data()
        let complete = bytes.lastIndex(of: 10).map { $0 + 1 } ?? 0
        try handle.truncate(atOffset: UInt64(complete))
        return complete
    }
    public func append(_ records: [AnnexPerformanceRecord], epoch expected: UInt64? = nil) throws {
        guard expected == nil || expected == epoch else { return }
        try prepare()
        let generation = try establishGeneration()
        let header = try AnnexDiagnosticsBaseStorage.encodedHeader(generation)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        for var record in records.prefix(33) {
            record.stalls = Array(record.stalls.prefix(20))
            try AnnexDiagnosticsExportTransform.validate(record)
            var line = try encoder.encode(AnnexDiagnosticsBaseStorage.Line.record(record)); line.append(10)
            guard line.count <= 32 * 1_024 else { continue }
            let url = file(segment)
            let size = try repairTail(url)
            if size + line.count > Self.segmentBytes {
                segment = (segment + 1) % Self.segments
                try (header + line).write(to: file(segment), options: AnnexPerformanceFilePolicy.writingOptions)
                try AnnexPerformanceFilePolicy.protect(file(segment))
            } else if FileManager.default.fileExists(atPath: url.path),
                      (try? AnnexDiagnosticsBaseStorage.header(url).generation) == generation {
                try AnnexPerformanceFilePolicy.protect(url)
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: line)
            } else {
                try (header + line).write(to: url, options: AnnexPerformanceFilePolicy.writingOptions)
                try AnnexPerformanceFilePolicy.protect(url)
            }
        }
    }
    public func localSnapshot() throws -> AnnexDiagnosticsBaseStorage.Snapshot {
        try prepare(); _ = try establishGeneration()
        return try AnnexDiagnosticsBaseStorage.snapshot(directory: directory)
    }
    /// Base-only export uses the same typed identity/time transform as the detailed
    /// exporter. The combined UI path shares one transform across both snapshots.
    public func export(fence: AnnexDiagnosticsCaptureFence.Token = AnnexDiagnosticsCaptureFence.capture()) throws -> Data {
        guard AnnexDiagnosticsCaptureFence.isCurrent(fence) else { throw AnnexDiagnosticsFailure.cancelled }
        let snapshot = try localSnapshot(), records = snapshot.records
        guard let first = records.first else { return Data() }
        let origin = records.flatMap { [$0.unixMilliseconds] + $0.stalls.map(\.unixMilliseconds) }.min() ?? first.unixMilliseconds
        let end = records.last?.unixMilliseconds ?? origin
        var transform = AnnexDiagnosticsExportTransform(origin: origin)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        var output = try encoder.encode(AnnexDiagnosticsExportLine.header(.init(origin: origin, end: end, missingSegments: snapshot.missingSegments | 0xFF0))); output.append(10)
        for record in records {
            guard AnnexDiagnosticsCaptureFence.isCurrent(fence) else { throw AnnexDiagnosticsFailure.cancelled }
            output.append(try encoder.encode(AnnexDiagnosticsExportLine.record(transform.transform(record)))); output.append(10)
        }
        guard AnnexDiagnosticsCaptureFence.isCurrent(fence) else { throw AnnexDiagnosticsFailure.cancelled }
        return output
    }
    @_spi(DiagnosticsTesting) public enum ClearCheckpoint: Int, Sendable { case committed, saltRemoved, baseRemoved }
    @_spi(DiagnosticsTesting) public func interruptClear(after checkpoint: ClearCheckpoint) throws {
        try performClear(recovering: false, deferFinish: true, stopAfter: checkpoint)
    }
    public func clear(recovering: Bool = false, deferFinish: Bool = false) throws {
        try performClear(recovering: recovering, deferFinish: deferFinish, stopAfter: nil)
    }
    private func performClear(recovering: Bool, deferFinish: Bool, stopAfter: ClearCheckpoint?) throws {
        epoch &+= 1
        try prepare()
        let previous = try? AnnexDiagnosticsBaseStorage.header(file(0))
        let generation = recovering && previous?.phase == .clearing ? previous!.generation : AnnexDiagnosticsCaptureGeneration.random()
        // A durable clearing tombstone also prevents an old salt from being
        // adopted if the process dies immediately after the header commit.
        try AnnexDiagnosticsBaseStorage.commitHeader(generation, directory: directory, phase: .clearing)
        captureGeneration = nil; pendingGeneration = generation; segment = 0
        if stopAfter == .committed { throw AnnexDiagnosticsFailure.cancelled }
        try AnnexPerformanceFilePolicy.removeIfExists(directory.appendingPathComponent("salt"))
        if stopAfter == .saltRemoved { throw AnnexDiagnosticsFailure.cancelled }
        for index in 1..<Self.segments { try AnnexPerformanceFilePolicy.removeIfExists(file(index)) }
        if stopAfter == .baseRemoved { throw AnnexDiagnosticsFailure.cancelled }
        if !deferFinish { try finishClear() }
    }
    @_spi(DiagnosticsTesting) public func interruptBeforeReady() throws { try finishClear(stopBeforeReady: true) }
    public func finishClear() throws { try finishClear(stopBeforeReady: false) }
    private func finishClear(stopBeforeReady: Bool) throws {
        let header = try AnnexDiagnosticsBaseStorage.header(file(0))
        guard header.phase == .clearing,
              !FileManager.default.fileExists(atPath: directory.appendingPathComponent("salt").path),
              !(1..<Self.segments).contains(where: { FileManager.default.fileExists(atPath: file($0).path) }) else { throw AnnexDiagnosticsFailure.cancelled }
        let generation = pendingGeneration ?? header.generation
        if stopBeforeReady { throw AnnexDiagnosticsFailure.cancelled }
        try AnnexDiagnosticsBaseStorage.commitHeader(generation, directory: directory, phase: .ready)
        captureGeneration = generation; pendingGeneration = nil
    }

}

/// Cross-executor numeric ingress. The lock protects only scalars; never holds content,
/// callbacks, UI objects or disk handles. Off-main ARC teardown has no side effects.
nonisolated public final class AnnexPerformanceIngress: @unchecked Sendable {
    public static let shared = AnnexPerformanceIngress()
    private let lock = NSLock()
    private var active = false
    private var workspace = AnnexPerformanceRecord.Workspace()
    public init() {}
    nonisolated deinit {}
    public func setActive(_ value: Bool) {
        lock.withLock { active = value; if !value { workspace = .init() } }
    }
    public func snapshotDecoded(bytes: Int, nanoseconds: UInt64) {
        lock.withLock {
            guard active else { return }
            workspace.snapshotCount += 1; workspace.snapshotBytes += bytes
            workspace.decode.add(nanoseconds: nanoseconds)
        }
    }
    public func snapshotApplied(nanoseconds: UInt64) {
        lock.withLock { if active { workspace.apply.add(nanoseconds: nanoseconds) } }
    }
    public func catalogRebuilt(nanoseconds: UInt64) {
        lock.withLock { if active { workspace.catalog.add(nanoseconds: nanoseconds) } }
    }
    public func restRefresh() { lock.withLock { if active { workspace.restRefreshCount += 1 } } }
    public var hasActivity: Bool { lock.withLock { !workspace.isEmpty } }
    public func drain() -> AnnexPerformanceRecord.Workspace {
        lock.withLock { let value = workspace; workspace = .init(); return value }
    }
}

/// A main-actor counter handle, prepared outside view bodies. Fields own only numeric
/// value buffers and an opaque key; no UI, callback, task or teardown work is retained.
nonisolated public final class AnnexPerformanceCounter: @unchecked Sendable {
    private let id: AnnexPerformanceRecord.ChatID
    private var enabled = true
    private var dirty = false
    private var redraws = Array(repeating: 0, count: AnnexPerformanceRecord.Part.allCases.count)
    private var events = Array(repeating: 0, count: AnnexPerformanceRecord.Event.allCases.count)
    private var work = Array(repeating: AnnexPerformanceRecord.Timing(), count: AnnexPerformanceRecord.Work.allCases.count)
    private var stalls: [AnnexPerformanceRecord.Stall] = []
    private var droppedStalls = 0
    @MainActor public init(id: AnnexPerformanceRecord.ChatID) { self.id = id; stalls.reserveCapacity(20) }
    nonisolated deinit {}
    /// No lookup, hashing, allocation, publication or disk work. Buffers are uniquely owned here.
    @MainActor public func setEnabled(_ value: Bool) { enabled = value }
    @MainActor public private(set) var redrawRevision: UInt64 = 0
    @MainActor public func redraw(_ part: AnnexPerformanceRecord.Part) { if enabled { redraws[part.rawValue] += 1; redrawRevision &+= 1; dirty = true } }
    @MainActor public func incoming(_ kind: AnnexPerformanceRecord.Event) { if enabled { events[kind.rawValue] += 1; dirty = true } }
    @MainActor public func measured(_ kind: AnnexPerformanceRecord.Work, nanoseconds: UInt64) { if enabled { work[kind.rawValue].add(nanoseconds: nanoseconds); dirty = true } }
    @MainActor public var hasActivity: Bool { dirty }
    @MainActor public func stalled(_ value: AnnexPerformanceRecord.Stall) {
        guard enabled else { return }
        dirty = true
        if stalls.count < 20 { stalls.append(value) } else { droppedStalls += 1 }
    }
    @MainActor public func take() -> AnnexPerformanceRecord? {
        guard dirty else { return nil }
        dirty = false
        var record = AnnexPerformanceRecord(chat: id)
        record.redraws = redraws; record.events = events; record.work = work
        record.stalls = stalls; record.droppedStalls = droppedStalls
        // Allocate replacement buffers during interval collection, never on the next body bump.
        redraws = Array(repeating: 0, count: AnnexPerformanceRecord.Part.allCases.count)
        events = Array(repeating: 0, count: AnnexPerformanceRecord.Event.allCases.count)
        work = Array(repeating: .init(), count: AnnexPerformanceRecord.Work.allCases.count)
        stalls = []; stalls.reserveCapacity(20); droppedStalls = 0
        return record
    }
}
