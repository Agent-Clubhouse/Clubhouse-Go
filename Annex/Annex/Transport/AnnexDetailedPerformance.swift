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
            case "snapshot": .snapshot
            case "chat:event": .chatEvent
            case "agent:status", "agent:completed": .status
            case "agent:spawned", "agent:deleted", "project-links:changed", "dispatcher:changed": .catalog
            case "permission:request", "permission:response": .grant
            case "network:changed": .network
            default: .other
            }
        }
    }
    public enum Endpoint: String, Codable, Sendable { case socket, fullCatalog, dirtyProject, history, helperPermission, wakePermission, other }
    public enum RefreshReason: String, Codable, Sendable { case snapshot, safety, fullCatalog, dirtyProject, helperPermission, history, wakePermission, reconnect, other }
    public enum Lifecycle: String, Codable, Sendable { case foreground, background, captureStarted, captureStopped }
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
    public struct Update: Codable, Sendable {
        public var kind: UpdateKind
        public var event: AnnexPerformanceRecord.Event
        public var receipt: AnnexDiagnosticsLocalCorrelation?
        public var bytes: UInt64
        public var decodeMicroseconds: UInt64
        public var queueMicroseconds: UInt64
        public var elapsedMicroseconds: UInt64
        public init(kind: UpdateKind, event: AnnexPerformanceRecord.Event = .other, receipt: AnnexDiagnosticsLocalCorrelation? = nil,
                    bytes: UInt64 = 0, decodeMicroseconds: UInt64 = 0, queueMicroseconds: UInt64 = 0, elapsedMicroseconds: UInt64 = 0) {
            self.kind = kind; self.event = event; self.receipt = receipt; self.bytes = bytes
            self.decodeMicroseconds = decodeMicroseconds; self.queueMicroseconds = queueMicroseconds
            self.elapsedMicroseconds = elapsedMicroseconds
        }
    }
    public struct Work: Codable, Sendable {
        public var activity: Activity
        public var receipt: AnnexDiagnosticsLocalCorrelation?
        public var elapsedMicroseconds: UInt64
        public init(_ activity: Activity, receipt: AnnexDiagnosticsLocalCorrelation? = nil, elapsedMicroseconds: UInt64) {
            self.activity = activity; self.receipt = receipt; self.elapsedMicroseconds = elapsedMicroseconds
        }
    }
    public struct Network: Codable, Sendable {
        public var endpoint: Endpoint
        public var phase: Phase
        public var elapsedMicroseconds: UInt64
        public var bytes: UInt64
        public var attempt: UInt32
        public var delayMilliseconds: UInt64
        public init(endpoint: Endpoint, phase: Phase, elapsedMicroseconds: UInt64 = 0,
                    bytes: UInt64 = 0, attempt: UInt32 = 0, delayMilliseconds: UInt64 = 0) {
            self.endpoint = endpoint; self.phase = phase; self.elapsedMicroseconds = elapsedMicroseconds
            self.bytes = bytes; self.attempt = attempt; self.delayMilliseconds = delayMilliseconds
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
        public init(_ value: AnnexPerformanceRecord.Stall, activity: Activity) {
            startMilliseconds = value.unixMilliseconds; durationMilliseconds = value.durationMilliseconds; self.activity = activity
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
    }
    public struct Overflow: Codable, Sendable {
        public var coalesced: UInt64 = 0
        public var updates: UInt64 = 0
        public var critical: UInt64 = 0
        public init() {}
        public var isEmpty: Bool { coalesced == 0 && updates == 0 && critical == 0 }
    }
    public var schema: UInt16 = 2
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
    public static let byteCapacity = 512 * 1_024
    public private(set) var pendingBytes = 0
    private var entries = Array<AnnexDetailedPerformanceRecord?>(repeating: nil, count: capacity)
    public private(set) var count = 0
    public private(set) var dropped = AnnexDetailedPerformanceRecord.Overflow()
    public init() {}
    private func priority(_ payload: AnnexDetailedPerformanceRecord.Payload) -> Int {
        switch payload {
        case .interval, .frames, .interaction: 0
        case .update(let update): update.kind == .snapshot ? 2 : 1
        case .work, .resources: 1
        case .lifecycle, .network, .refresh, .stall, .overflow: 2
        }
    }
    private mutating func discard(_ priority: Int) {
        switch priority {
        case 0: dropped.coalesced &+= 1
        case 1: dropped.updates &+= 1
        default: dropped.critical &+= 1
        }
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
        guard bytes <= Self.byteCapacity else { discard(incoming); return }
        // One entry is reserved for the overflow record supplied by the drain.
        while count >= Self.capacity - 1 || pendingBytes + bytes > Self.byteCapacity {
            var victim: Int?
            for category in 0..<incoming {
                if let index = entries.firstIndex(where: { $0.map { priority($0.payload) == category } == true }) { victim = index; break }
            }
            guard let victim, let old = entries[victim] else { discard(incoming); return }
            discard(priority(old.payload)); pendingBytes -= cost(old); entries[victim] = nil; count -= 1
        }
        if let empty = entries.firstIndex(where: { $0 == nil }) {
            entries[empty] = record; count += 1; pendingBytes += bytes
        }
    }
    public mutating func take() -> (records: [AnnexDetailedPerformanceRecord], dropped: AnnexDetailedPerformanceRecord.Overflow) {
        // Evictions can replace an earlier slot; restore the capture timeline order.
        let result = entries.compactMap { $0 }.sorted { $0.uptimeMicroseconds < $1.uptimeMicroseconds }
        let lost = dropped
        entries = Array(repeating: nil, count: Self.capacity); count = 0; pendingBytes = 0; dropped = .init()
        return (result, lost)
    }
}

/// Locked numeric admission only. No target, content, callbacks, objects or disk
/// handles cross the transport/main-actor boundary through this gate.
nonisolated public enum AnnexDetailedPerformanceAdmission {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var active = false
    nonisolated(unsafe) private static var ordinal: UInt64 = 0
    public static func setActive(_ value: Bool) { lock.withLock { active = value } }
    public static func receipt(bytes: Int, receivedNanoseconds: UInt64) -> AnnexPerformanceReceipt? {
        lock.withLock {
            guard active else { return nil }
            ordinal &+= 1
            return .init(ordinal: .init(value: ordinal), receivedNanoseconds: receivedNanoseconds,
                         bytes: UInt64(max(0, bytes)), decodeNanoseconds: DispatchTime.now().uptimeNanoseconds - receivedNanoseconds)
        }
    }
}

/// Local-only receipt attached to a decoded envelope, never its Codable keys.
/// Bytes are known before decode; no content traversal/re-encoding is necessary.
nonisolated public struct AnnexPerformanceReceipt: Sendable, Equatable {
    public let ordinal: AnnexDiagnosticsLocalCorrelation
    public let receivedNanoseconds: UInt64, bytes: UInt64, decodeNanoseconds: UInt64
    public init(ordinal: AnnexDiagnosticsLocalCorrelation, receivedNanoseconds: UInt64, bytes: UInt64, decodeNanoseconds: UInt64) {
        self.ordinal = ordinal; self.receivedNanoseconds = receivedNanoseconds; self.bytes = bytes; self.decodeNanoseconds = decodeNanoseconds
    }
}

/// Constructed only by local recorder admission, never from server IDs/sequences.
nonisolated public struct AnnexDiagnosticsLocalCorrelation: Codable, Hashable, Sendable {
    private let value: UInt64
    fileprivate init(value: UInt64) { self.value = value }
}

/// Private persisted generation marker used only to reject mixed-Clear snapshots.
/// The export schema has no field accepting this type.
nonisolated public struct AnnexDiagnosticsCaptureGeneration: Codable, Hashable, Sendable {
    private let value: AnnexPerformanceRecord.ChatID
    private init(value: AnnexPerformanceRecord.ChatID) { self.value = value }
    public static func random() -> Self { .init(value: .random()) }
}

/// Single synchronous fence shared by both actors and their UI export lease.
/// Advancing this before the first Clear await invalidates already-running exports.
nonisolated public enum AnnexDiagnosticsCaptureFence {
    public struct Token: Sendable, Equatable { fileprivate let value: UInt64 }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var generation: UInt64 = 0
    public static func capture() -> Token { lock.withLock { Token(value: generation) } }
    public static func isCurrent(_ token: Token) -> Bool { lock.withLock { token.value == generation } }
    public static func invalidate() { lock.withLock { generation &+= 1 } }
}
