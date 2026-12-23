import Foundation
import CryptoKit

/// The complete persisted vocabulary. No payload accepts a string, URL, raw ID,
/// error, arbitrary JSON or content. Input normalization happens before construction.
nonisolated public struct AnnexDetailedPerformanceRecord: Codable, Sendable {
    public typealias Label = AnnexPerformanceRecord.ChatID
    public enum Phase: String, Codable, Sendable { case scheduled, started, completed, cancelled, failed, unknown }
    public enum Activity: String, Codable, Sendable {
        case snapshotDecode, snapshotApply, eventApply, wireProjection, transcriptProjection
        case catalogRebuild, layout, refresh, networkReceive, scroll, input, unknown
    }
    public enum UpdateKind: String, Codable, Sendable {
        case snapshot, chatEvent, status, catalog, grant, network, other
        public init(wireKind: String) {
            self = switch wireKind {
            case "snapshot", "snapshot:tier1", "snapshot:tier2": .snapshot
            case "chat:event": .chatEvent
            case "agent:status", "agent:completed": .status
            case "agent:spawned", "agent:deleted", "project-links:changed", "dispatcher:changed", "agent:updated", "project:updated": .catalog
            case "permission:request", "permission:response": .grant
            case "network:changed", "network:updated": .network
            default: .other
            }
        }
    }
    public enum Endpoint: String, Codable, Sendable { case socket, catalog, history, agentState, other }
    public enum RefreshReason: String, Codable, Sendable { case snapshot, safety, fullCatalog, dirtyProject, helperPermission, history, wakePermission, reconnect, other }
    public enum Lifecycle: String, Codable, Sendable { case foreground, background, captureStarted, captureStopped, chatOpened, chatClosed }
    public enum Interaction: String, Codable, Sendable { case typing, scroll }
    public struct Build: Codable, Sendable {
        public enum Configuration: String, Codable, Sendable { case debug, release, unknown }
        public let major: UInt32, minor: UInt32, patch: UInt32, number: UInt32
        public let configuration: Configuration
        /// Untrusted bundle metadata is reduced to unsigned numeric components.
        public init(version: String?, build: String?, configuration: Configuration) {
            let parts = (version ?? "").split(separator: ".", omittingEmptySubsequences: false)
            func component(_ index: Int) -> UInt32 { parts.indices.contains(index) ? UInt32(parts[index]) ?? 0 : 0 }
            major = component(0); minor = component(1); patch = component(2)
            number = build.flatMap(UInt32.init) ?? 0; self.configuration = configuration
        }
    }
    public enum Observation: String, Codable, Sendable { case notObservedAtCapture, measured }
    public enum Delivery: String, Codable, Sendable { case standalone, latePhase, unmatched }
    /// Explicit timing context, never an inferred cause. Stalls reset this at
    /// each recovered main-loop span; unknown remains a meaningful result.
    public enum Trigger: String, Codable, Sendable { case unknown, keyboardBegin, firstStreamChunk, workspaceUpdate }
    public enum ChunkPosition: String, Codable, Sendable { case notChunk, untrackedChunk, firstAfterObservedTurnStart, firstObservedChunk, laterChunk }
    public enum PresentationKind: String, Codable, Sendable {
        case keyboardBegin, keyboardFirstCallback, keyboardSettled, keyboardHidden, keyboardInterrupted
        case firstStreamCallback, streamInterrupted
    }
    public struct Presentation: Codable, Sendable {
        public let kind: PresentationKind
        public let receipt: AnnexDiagnosticsLocalCorrelation?
        public let elapsedMicroseconds: UInt64
        public let observation: Observation
        public init(_ kind: PresentationKind, receipt: AnnexDiagnosticsLocalCorrelation? = nil,
                    elapsedMicroseconds: UInt64 = 0, observation: Observation = .notObservedAtCapture) {
            self.kind = kind; self.receipt = receipt; self.elapsedMicroseconds = elapsedMicroseconds; self.observation = observation
        }
    }
    public struct Update: Codable, Sendable {
        public var kind: UpdateKind
        public var event: AnnexPerformanceRecord.Event
        public var receipt: AnnexDiagnosticsLocalCorrelation?
        public var bytes: UInt64
        public var decodeMicroseconds: UInt64
        public var queueMicroseconds: UInt64
        public var elapsedMicroseconds: UInt64
        public var projection = AnnexPerformanceRecord.Timing()
        public var application = AnnexPerformanceRecord.Timing()
        public var projectionObservation: Observation = .notObservedAtCapture
        public var applicationObservation: Observation = .notObservedAtCapture
        public var applicationExpected = false
        public var chunkPosition: ChunkPosition = .notChunk
        public init(kind: UpdateKind, event: AnnexPerformanceRecord.Event = .other, receipt: AnnexDiagnosticsLocalCorrelation? = nil,
                    bytes: UInt64 = 0, decodeMicroseconds: UInt64 = 0, queueMicroseconds: UInt64 = 0, elapsedMicroseconds: UInt64 = 0) {
            self.kind = kind; self.event = event; self.receipt = receipt; self.bytes = bytes
            self.decodeMicroseconds = decodeMicroseconds; self.queueMicroseconds = queueMicroseconds
            self.elapsedMicroseconds = elapsedMicroseconds
        }
        private static let kinds: [UpdateKind] = [.snapshot, .chatEvent, .status, .catalog, .grant, .network, .other]
        private static let positions: [ChunkPosition] = [.notChunk, .untrackedChunk, .firstAfterObservedTurnStart, .firstObservedChunk, .laterChunk]
        /// Private fixed-width field order reduces repeated JSON key/match overhead.
        /// Export remains the separate named-field schema; no field is dropped.
        public func encode(to encoder: Encoder) throws {
            guard projection.maxMicroseconds <= projection.totalMicroseconds,
                  application.maxMicroseconds <= application.totalMicroseconds,
                  let kind = Self.kinds.firstIndex(of: kind), let position = Self.positions.firstIndex(of: chunkPosition) else { throw AnnexDiagnosticsFailure.corrupt }
            var values = encoder.unkeyedContainer()
            try values.encode(kind); try values.encode(event.rawValue); try values.encode(receipt)
            try values.encode(bytes); try values.encode(decodeMicroseconds); try values.encode(queueMicroseconds); try values.encode(elapsedMicroseconds)
            try values.encode(projection.count); try values.encode(projection.totalMicroseconds)
            try values.encode(projection.totalMicroseconds - projection.maxMicroseconds)
            try values.encode(application.count); try values.encode(application.totalMicroseconds)
            try values.encode(application.totalMicroseconds - application.maxMicroseconds)
            try values.encode(projectionObservation == .measured ? 1 : 0); try values.encode(applicationObservation == .measured ? 1 : 0)
            try values.encode(applicationExpected); try values.encode(position)
        }
        public init(from decoder: Decoder) throws {
            var values = try decoder.unkeyedContainer()
            guard values.count == 17 else { throw AnnexDiagnosticsFailure.corrupt }
            let kind = try values.decode(Int.self), event = try values.decode(Int.self)
            guard Self.kinds.indices.contains(kind), let event = AnnexPerformanceRecord.Event(rawValue: event) else { throw AnnexDiagnosticsFailure.corrupt }
            self.init(kind: Self.kinds[kind], event: event, receipt: try values.decodeIfPresent(AnnexDiagnosticsLocalCorrelation.self),
                bytes: try values.decode(UInt64.self), decodeMicroseconds: try values.decode(UInt64.self),
                queueMicroseconds: try values.decode(UInt64.self), elapsedMicroseconds: try values.decode(UInt64.self))
            projection.count = try values.decode(Int.self); projection.totalMicroseconds = try values.decode(UInt64.self)
            let projectionDifference = try values.decode(UInt64.self)
            application.count = try values.decode(Int.self); application.totalMicroseconds = try values.decode(UInt64.self)
            let applicationDifference = try values.decode(UInt64.self)
            guard projectionDifference <= projection.totalMicroseconds, applicationDifference <= application.totalMicroseconds else { throw AnnexDiagnosticsFailure.corrupt }
            projection.maxMicroseconds = projection.totalMicroseconds - projectionDifference
            application.maxMicroseconds = application.totalMicroseconds - applicationDifference
            let projectionState = try values.decode(Int.self), applicationState = try values.decode(Int.self)
            guard (0...1).contains(projectionState), (0...1).contains(applicationState) else { throw AnnexDiagnosticsFailure.corrupt }
            projectionObservation = projectionState == 1 ? .measured : .notObservedAtCapture
            applicationObservation = applicationState == 1 ? .measured : .notObservedAtCapture
            applicationExpected = try values.decode(Bool.self)
            let position = try values.decode(Int.self)
            guard Self.positions.indices.contains(position), values.isAtEnd else { throw AnnexDiagnosticsFailure.corrupt }
            chunkPosition = Self.positions[position]
        }
    }
    public struct Work: Codable, Sendable {
        public var activity: Activity
        public var receipt: AnnexDiagnosticsLocalCorrelation?
        public var elapsedMicroseconds: UInt64
        public var delivery: Delivery
        public init(_ activity: Activity, receipt: AnnexDiagnosticsLocalCorrelation? = nil, elapsedMicroseconds: UInt64, delivery: Delivery = .standalone) {
            self.activity = activity; self.receipt = receipt; self.elapsedMicroseconds = elapsedMicroseconds; self.delivery = delivery
        }
    }
    public struct Network: Codable, Sendable {
        public var endpoint: Endpoint
        public var phase: Phase
        public var elapsedMicroseconds: UInt64
        public var bytes: UInt64
        public var sizeObservation: Observation
        public var attempt: UInt32
        public var delayMilliseconds: UInt64
        public init(endpoint: Endpoint, phase: Phase, elapsedMicroseconds: UInt64 = 0,
                    bytes: UInt64? = nil, attempt: UInt32 = 0, delayMilliseconds: UInt64 = 0) {
            self.endpoint = endpoint; self.phase = phase; self.elapsedMicroseconds = elapsedMicroseconds
            self.bytes = bytes ?? 0; sizeObservation = bytes == nil ? .notObservedAtCapture : .measured
            self.attempt = attempt; self.delayMilliseconds = delayMilliseconds
        }
    }
    public struct Refresh: Codable, Sendable {
        public var reason: RefreshReason
        public var phase: Phase
        public var delayMilliseconds: UInt64
        public var elapsedMicroseconds: UInt64
        public init(_ reason: RefreshReason, _ phase: Phase, delayMilliseconds: UInt64 = 0, elapsedMicroseconds: UInt64 = 0) {
            self.reason = reason; self.phase = phase; self.delayMilliseconds = delayMilliseconds; self.elapsedMicroseconds = elapsedMicroseconds
        }
    }
    public struct Resources: Codable, Sendable {
        public var residentBytes: UInt64 = 0
        public var physicalFootprintBytes: UInt64 = 0
        public var userMicroseconds: UInt64 = 0
        public var systemMicroseconds: UInt64 = 0
        public var mainThreadMicroseconds: UInt64 = 0
        public var elapsedMicroseconds: UInt64 = 0
        public var cpuObservation: Observation = .notObservedAtCapture
        public var memoryObservation: Observation = .notObservedAtCapture
        public var lowPower = false
        public var thermal = -1
        public init() {}
    }
    public struct Frames: Codable, Sendable {
        public var callbacks: UInt64 = 0
        public var elapsedMicroseconds: UInt64 = 0
        public var maxGapMicroseconds: UInt64 = 0
        public var expectedIntervalMicroseconds: UInt64 = 0
        public var gapsOver20ms: UInt64 = 0
        public var gapsOver34ms: UInt64 = 0
        public var gapsOver50ms: UInt64 = 0
        public var gapsOver100ms: UInt64 = 0
        public init() {}
        public mutating func add(gapMicroseconds: UInt64, expectedMicroseconds: UInt64) {
            callbacks &+= 1; elapsedMicroseconds &+= gapMicroseconds
            maxGapMicroseconds = max(maxGapMicroseconds, gapMicroseconds)
            expectedIntervalMicroseconds = expectedMicroseconds
            if gapMicroseconds > 20_000 { gapsOver20ms &+= 1 }
            if gapMicroseconds > 34_000 { gapsOver34ms &+= 1 }
            if gapMicroseconds > 50_000 { gapsOver50ms &+= 1 }
            if gapMicroseconds > 100_000 { gapsOver100ms &+= 1 }
        }
    }
    public struct InputLatency: Codable, Sendable {
        public var kind: Interaction
        public var count: UInt64 = 0
        public var totalMicroseconds: UInt64 = 0
        public var maxMicroseconds: UInt64 = 0
        public var coalescedInputs: UInt64 = 0
        public var unmeasuredInputs: UInt64 = 0
        public init(_ kind: Interaction) { self.kind = kind }
        public mutating func add(microseconds: UInt64, coalesced: UInt64) {
            count &+= 1; totalMicroseconds &+= microseconds
            maxMicroseconds = max(maxMicroseconds, microseconds); coalescedInputs &+= coalesced
        }
    }
    public struct Stall: Codable, Sendable {
        public let startMilliseconds: Int64
        public let durationMilliseconds: Int
        public let activity: Activity
        public let mainThreadMicroseconds: UInt64?
        public let observedTrigger: Trigger
        public let triggerReceipt: AnnexDiagnosticsLocalCorrelation?
        public init(_ value: AnnexPerformanceRecord.Stall, activity: Activity, mainThreadMicroseconds: UInt64? = nil,
                    observedTrigger: Trigger = .unknown, triggerReceipt: AnnexDiagnosticsLocalCorrelation? = nil) {
            startMilliseconds = value.unixMilliseconds; durationMilliseconds = value.durationMilliseconds; self.activity = activity
            self.mainThreadMicroseconds = mainThreadMicroseconds; self.observedTrigger = observedTrigger; self.triggerReceipt = triggerReceipt
        }
    }
    public enum Payload: Codable, Sendable {
        case lifecycle(Lifecycle, Build?)
        case update(Update)
        case work(Work)
        case network(Network)
        case refresh(Refresh)
        case stall(Stall)
        case interval(AnnexPerformanceRecord)
        case resources(Resources)
        case frames(Frames)
        case interaction(InputLatency)
        case overflow(Overflow)
        case presentation(Presentation)
    }
    public enum LossKind: Int, CaseIterable, Codable, Sendable { case lifecycle, update, work, network, refresh, stall, interval, resources, frames, interaction, overflow, presentation }
    public struct Overflow: Codable, Sendable {
        public var coalesced: UInt64 = 0
        public var updates: UInt64 = 0
        public var critical: UInt64 = 0
        public var phaseJoins: UInt64 = 0
        public var byKind = Array(repeating: UInt64(0), count: LossKind.allCases.count)
        public init() {}
        public var isEmpty: Bool { coalesced == 0 && updates == 0 && critical == 0 && phaseJoins == 0 }
    }
    public var schema: UInt16 = 3
    public var session: Label
    public internal(set) var sequence: UInt64 = 0
    public let captureGeneration: AnnexDiagnosticsCaptureGeneration
    public var unixMilliseconds: Int64
    public var uptimeMicroseconds: UInt64
    public var screen: AnnexPerformanceRecord.Screen
    public var chat: Label?
    public var agentKind: AnnexPerformanceRecord.AgentKind
    public var provider: AnnexPerformanceRecord.Provider
    public var payload: Payload
    private enum CodingKeys: String, CodingKey {
        case schema = "v", session = "s", sequence = "q", captureGeneration = "g", unixMilliseconds = "t"
        case uptimeMicroseconds = "m", screen = "w", chat = "c", agentKind = "a", provider = "p", payload = "d"
    }
    public init(session: Label, captureGeneration: AnnexDiagnosticsCaptureGeneration, relativeMicroseconds: UInt64 = 0,
                payload: Payload, chat: Label? = nil,
                screen: AnnexPerformanceRecord.Screen = .other,
                agentKind: AnnexPerformanceRecord.AgentKind = .unknown, provider: AnnexPerformanceRecord.Provider = .unknown) {
        self.session = session; self.captureGeneration = captureGeneration
        self.payload = payload; self.chat = chat; self.screen = screen
        self.agentKind = agentKind; self.provider = provider
        unixMilliseconds = Int64(Date().timeIntervalSince1970 * 1_000)
        uptimeMicroseconds = relativeMicroseconds
    }
}

/// A fixed-capacity value buffer, prepared outside bodies. Coalesced samples are
/// expendable before individual updates, which are expendable before wave markers.
/// Every discarded category is counted, including the all-critical saturation case.
nonisolated public struct AnnexDetailedPerformanceBuffer: Sendable {
    public static let capacity = 256
    public private(set) var pendingBytes = 0
    public enum Limits: Sendable { case standalone, main, transport }
    private let recordLimit: Int
    private let byteLimit: Int
    private var entries: [AnnexDetailedPerformanceRecord?]
    public private(set) var count = 0
    public private(set) var dropped = AnnexDetailedPerformanceRecord.Overflow()
    public init(limits: Limits = .standalone) {
        switch limits {
        case .standalone: recordLimit = 256; byteLimit = 512 * 1_024
        case .main: recordLimit = 224; byteLimit = 448 * 1_024
        case .transport: recordLimit = 32; byteLimit = 64 * 1_024
        }
        entries = Array(repeating: nil, count: recordLimit)
    }
    private func priority(_ payload: AnnexDetailedPerformanceRecord.Payload) -> Int {
        switch payload {
        case .interval, .frames, .interaction: 0
        case .update(let update): update.kind == .snapshot || update.chunkPosition == .firstAfterObservedTurnStart || update.chunkPosition == .firstObservedChunk ? 2 : 1
        case .work, .resources: 1
        case .lifecycle, .network, .refresh, .stall, .overflow, .presentation: 2
        }
    }
    private mutating func discard(_ record: AnnexDetailedPerformanceRecord) {
        switch priority(record.payload) {
        case 0: dropped.coalesced &+= 1
        case 1: dropped.updates &+= 1
        default: dropped.critical &+= 1
        }
        let kind: AnnexDetailedPerformanceRecord.LossKind = switch record.payload {
        case .lifecycle: .lifecycle
        case .update: .update
        case .work: .work
        case .network: .network
        case .refresh: .refresh
        case .stall: .stall
        case .interval: .interval
        case .resources: .resources
        case .frames: .frames
        case .interaction: .interaction
        case .overflow: .overflow
        case .presentation: .presentation
        }
        dropped.byKind[kind.rawValue] &+= 1
    }
    /// Conservative wire-size upper bounds for the closed schema. No encoding or
    /// payload/content traversal on the main thread just to account for staging.
    private func cost(_ record: AnnexDetailedPerformanceRecord) -> Int {
        switch record.payload {
        case .interval(let value):
            return 4_096 + value.redraws.count * 24 + value.events.count * 24
                + value.work.count * 128 + value.stalls.count * 256
        default: return 1_536
        }
    }
    public mutating func insert(_ record: AnnexDetailedPerformanceRecord) {
        let incoming = priority(record.payload), bytes = cost(record)
        guard bytes <= byteLimit else { discard(record); return }
        // One entry is reserved for the overflow record supplied by the drain.
        while count >= recordLimit - 1 || pendingBytes + bytes > byteLimit {
            var victim: Int?
            for category in 0..<incoming {
                if let index = entries.firstIndex(where: { $0.map { priority($0.payload) == category } == true }) { victim = index; break }
            }
            guard let victim, let old = entries[victim] else { discard(record); return }
            discard(old); pendingBytes -= cost(old); entries[victim] = nil; count -= 1
        }
        if let empty = entries.firstIndex(where: { $0 == nil }) {
            entries[empty] = record; count += 1; pendingBytes += bytes
        }
    }
    /// Join a later Store phase to this same locally minted incoming update. No
    /// sum of overlapping wall/synchronous phases; they remain separate timings.
    public mutating func measuredApplication(receipt: AnnexDiagnosticsLocalCorrelation, nanoseconds: UInt64) -> Bool {
        guard let index = entries.firstIndex(where: {
            if let value = $0, case .update(let update) = value.payload { return update.receipt == receipt }
            return false
        }), var record = entries[index], case .update(var update) = record.payload else { return false }
        update.application.add(nanoseconds: nanoseconds); update.applicationObservation = .measured
        record.payload = .update(update); entries[index] = record; return true
    }
    public mutating func take() -> (records: [AnnexDetailedPerformanceRecord], dropped: AnnexDetailedPerformanceRecord.Overflow) {
        // Evictions can replace an earlier slot; restore the capture timeline order.
        let result = entries.compactMap { $0 }.sorted { $0.uptimeMicroseconds < $1.uptimeMicroseconds }
        let lost = dropped
        entries = Array(repeating: nil, count: recordLimit); count = 0; pendingBytes = 0; dropped = .init()
        return (result, lost)
    }
}

/// Locked numeric admission only. No target, content, callbacks, objects or disk
/// handles cross the transport/main-actor boundary through this gate.
nonisolated public enum AnnexDetailedPerformanceAdmission {
    private static let shared = AnnexDetailedPerformanceAdmissionState()
    fileprivate struct Context: Sendable {
        let session: AnnexPerformanceRecord.ChatID
        let generation: AnnexDiagnosticsCaptureGeneration
        let origin: UInt64
        let owner: ObjectIdentifier
    }
    public struct NetworkScope: Sendable {
        fileprivate let epoch: UInt64
        fileprivate let start: UInt64
        fileprivate let milliseconds: Int64
        fileprivate let endpoint: AnnexDetailedPerformanceRecord.Endpoint
        fileprivate let context: Context
        fileprivate init(epoch: UInt64, start: UInt64, milliseconds: Int64, endpoint: AnnexDetailedPerformanceRecord.Endpoint, context: Context) {
            self.epoch = epoch; self.start = start; self.milliseconds = milliseconds; self.endpoint = endpoint; self.context = context
        }
    }
    public static func configure(session: AnnexPerformanceRecord.ChatID, generation: AnnexDiagnosticsCaptureGeneration, originNanoseconds: UInt64) {
        shared.configure(session: session, generation: generation, originNanoseconds: originNanoseconds)
    }
    public static func setActive(_ value: Bool) { shared.setActive(value) }
    public static var hasTransportActivity: Bool { shared.hasTransportActivity }
    public static func drainTransport() -> (records: [AnnexDetailedPerformanceRecord], dropped: AnnexDetailedPerformanceRecord.Overflow) { shared.drainTransport() }
    public static func beginNetwork(_ endpoint: AnnexDetailedPerformanceRecord.Endpoint) -> NetworkScope? { shared.beginNetwork(endpoint) }
    public static func finishNetwork(_ scope: NetworkScope?, phase: AnnexDetailedPerformanceRecord.Phase, bytes: UInt64? = nil) { shared.finishNetwork(scope, phase: phase, bytes: bytes) }
    public static func isCurrent(_ receipt: AnnexPerformanceReceipt) -> Bool { shared.isCurrent(receipt) }
    public static func receipt(bytes: Int, receivedNanoseconds: UInt64, decodedNanoseconds: UInt64? = nil) -> AnnexPerformanceReceipt? {
        shared.receipt(bytes: bytes, receivedNanoseconds: receivedNanoseconds, decodedNanoseconds: decodedNanoseconds)
    }
    #if DEBUG
    /// Independent numeric admission for recorder fixtures; transport keeps its private process gate.
    public struct TestFixture: Sendable {
        private let state = AnnexDetailedPerformanceAdmissionState()
        public init() {}
        public func configure(session: AnnexPerformanceRecord.ChatID, generation: AnnexDiagnosticsCaptureGeneration, originNanoseconds: UInt64) {
            state.configure(session: session, generation: generation, originNanoseconds: originNanoseconds)
        }
        public func setActive(_ value: Bool) { state.setActive(value) }
        public var hasTransportActivity: Bool { state.hasTransportActivity }
        public func drainTransport() -> (records: [AnnexDetailedPerformanceRecord], dropped: AnnexDetailedPerformanceRecord.Overflow) { state.drainTransport() }
        public func beginNetwork(_ endpoint: AnnexDetailedPerformanceRecord.Endpoint) -> NetworkScope? { state.beginNetwork(endpoint) }
        public func finishNetwork(_ scope: NetworkScope?, phase: AnnexDetailedPerformanceRecord.Phase, bytes: UInt64? = nil) { state.finishNetwork(scope, phase: phase, bytes: bytes) }
        public func isCurrent(_ receipt: AnnexPerformanceReceipt) -> Bool { state.isCurrent(receipt) }
        public func receipt(bytes: Int, receivedNanoseconds: UInt64, decodedNanoseconds: UInt64? = nil) -> AnnexPerformanceReceipt? {
            state.receipt(bytes: bytes, receivedNanoseconds: receivedNanoseconds, decodedNanoseconds: decodedNanoseconds)
        }
    }
    #endif

}

/// One locked numeric state per capture gate. Production has one private static
/// owner; fixture instances cannot activate or contaminate that process gate.
/// Only bounded value records/scalars are retained; teardown has no side effects.
nonisolated final class AnnexDetailedPerformanceAdmissionState: @unchecked Sendable {
    init() {}
    nonisolated deinit {}

    private let lock = NSLock()
    private var active = false
    private var ordinal = AnnexDiagnosticsLocalCorrelation.Mint()
    private var epoch: UInt64 = 0
    private var context: AnnexDetailedPerformanceAdmission.Context?
    private var transport: AnnexDetailedPerformanceBuffer?
    func configure(session: AnnexPerformanceRecord.ChatID, generation: AnnexDiagnosticsCaptureGeneration, originNanoseconds: UInt64) {
        lock.withLock { epoch &+= 1; context = .init(session: session, generation: generation, origin: originNanoseconds, owner: ObjectIdentifier(self)); transport = .init(limits: .transport) }
    }
    func setActive(_ value: Bool) {
        lock.withLock { active = value; if !value { epoch &+= 1; context = nil; transport = nil } }
    }
    var hasTransportActivity: Bool { lock.withLock { (transport?.count ?? 0) > 0 || transport?.dropped.isEmpty == false } }
    func drainTransport() -> (records: [AnnexDetailedPerformanceRecord], dropped: AnnexDetailedPerformanceRecord.Overflow) {
        lock.withLock { transport?.take() ?? ([], .init()) }
    }
    func beginNetwork(_ endpoint: AnnexDetailedPerformanceRecord.Endpoint) -> AnnexDetailedPerformanceAdmission.NetworkScope? {
        lock.withLock {
            guard active, let context else { return nil }
            return .init(epoch: epoch, start: DispatchTime.now().uptimeNanoseconds,
                milliseconds: Int64(Date().timeIntervalSince1970 * 1_000), endpoint: endpoint, context: context)
        }
    }
    func finishNetwork(_ scope: AnnexDetailedPerformanceAdmission.NetworkScope?, phase: AnnexDetailedPerformanceRecord.Phase, bytes: UInt64? = nil) {
        guard let scope else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        lock.withLock {
            guard active, scope.context.owner == ObjectIdentifier(self), epoch == scope.epoch, context?.generation == scope.context.generation else { return }
            let payload = AnnexDetailedPerformanceRecord.Network(endpoint: scope.endpoint, phase: phase,
                elapsedMicroseconds: (now - scope.start) / 1_000, bytes: bytes)
            var record = AnnexDetailedPerformanceRecord(session: scope.context.session, captureGeneration: scope.context.generation,
                relativeMicroseconds: scope.start >= scope.context.origin ? (scope.start - scope.context.origin) / 1_000 : 0,
                payload: .network(payload))
            record.unixMilliseconds = scope.milliseconds
            transport?.insert(record)
        }
    }
    func isCurrent(_ receipt: AnnexPerformanceReceipt) -> Bool {
        lock.withLock { active && receipt.owner == ObjectIdentifier(self) && receipt.admissionEpoch == epoch }
    }
    func receipt(bytes: Int, receivedNanoseconds: UInt64, decodedNanoseconds: UInt64? = nil) -> AnnexPerformanceReceipt? {
        let completed = decodedNanoseconds ?? DispatchTime.now().uptimeNanoseconds
        return lock.withLock {
            guard active else { return nil }
            return .init(ordinal: ordinal.next(), receivedNanoseconds: receivedNanoseconds,
                         bytes: UInt64(max(0, bytes)), decodeNanoseconds: completed >= receivedNanoseconds ? completed - receivedNanoseconds : 0,
                         admissionEpoch: epoch, owner: ObjectIdentifier(self))
        }
    }
}

/// Private persisted generation marker used only to reject mixed-Clear snapshots.
/// The export schema has no field accepting this type.
nonisolated public struct AnnexDiagnosticsCaptureGeneration: Codable, Hashable, Sendable {
    private let value: AnnexPerformanceRecord.ChatID
    private init(value: AnnexPerformanceRecord.ChatID) { self.value = value }
    init(opaqueBytes: [UInt8]) { value = .init(opaqueDigest: opaqueBytes) }
    var opaqueBytes: [UInt8] { value.opaqueBytes }
    public static func random() -> Self { .init(value: .random()) }
}

/// Single synchronous fence shared by both actors and their UI export lease.
/// Advancing this before the first Clear await invalidates already-running exports.
nonisolated public final class AnnexDiagnosticsCaptureFence: @unchecked Sendable {
    public struct Token: Sendable, Equatable {
        fileprivate let owner: AnnexDiagnosticsCaptureFence
        fileprivate let value: UInt64
        public static func == (lhs: Self, rhs: Self) -> Bool { lhs.owner === rhs.owner && lhs.value == rhs.value }
    }
    private static let shared = AnnexDiagnosticsCaptureFence()
    private let lock: NSLock = NSLock()
    private var generation: UInt64 = 0
    // Internal construction permits independent fixture stores without exposing
    // a second capture authority to app consumers. Production uses shared only.
    init() {}
    nonisolated deinit {}
    func captureToken() -> Token { lock.withLock { Token(owner: self, value: generation) } }
    func advance() { lock.withLock { generation &+= 1 } }
    private func current(_ value: UInt64) -> Bool { lock.withLock { generation == value } }
    public static func capture() -> Token { shared.captureToken() }
    public static func isCurrent(_ token: Token) -> Bool { token.owner.current(token.value) }
    public static func invalidate() { shared.advance() }
}
