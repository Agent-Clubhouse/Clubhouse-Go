import Foundation
import CryptoKit

/// Fixed failures only. Never persist/print a caught Foundation or transport error.
nonisolated public enum AnnexDiagnosticsFailure: String, Error, Equatable, Codable, Sendable {
    case unsupportedSchema, corrupt, oversized, mixedGeneration, changedDuringRead
    case cancelled, tooManyLabels, exportBusy, noRecords, unavailable
}

/// Separate types prevent assigning a chat/session/correlation alias to the
/// wrong exported field. Raw persisted labels cannot initialize them publicly.
nonisolated public struct AnnexDiagnosticsChatAlias: Codable, Sendable, Equatable {
    private let value: AnnexPerformanceRecord.ChatID
    fileprivate init(_ value: AnnexPerformanceRecord.ChatID) { self.value = value }
    public init(from decoder: Decoder) throws { value = try decoder.singleValueContainer().decode(AnnexPerformanceRecord.ChatID.self) }
    public func encode(to encoder: Encoder) throws { var container = encoder.singleValueContainer(); try container.encode(value) }
}
nonisolated public struct AnnexDiagnosticsSessionAlias: Codable, Sendable, Equatable {
    private let value: AnnexPerformanceRecord.ChatID
    fileprivate init(_ value: AnnexPerformanceRecord.ChatID) { self.value = value }
    public init(from decoder: Decoder) throws { value = try decoder.singleValueContainer().decode(AnnexPerformanceRecord.ChatID.self) }
    public func encode(to encoder: Encoder) throws { var container = encoder.singleValueContainer(); try container.encode(value) }
}
nonisolated public struct AnnexDiagnosticsCorrelationAlias: Codable, Sendable, Equatable {
    private let value: AnnexPerformanceRecord.ChatID
    fileprivate init(_ value: AnnexPerformanceRecord.ChatID) { self.value = value }
    public init(from decoder: Decoder) throws { value = try decoder.singleValueContainer().decode(AnnexPerformanceRecord.ChatID.self) }
    public func encode(to encoder: Encoder) throws { var container = encoder.singleValueContainer(); try container.encode(value) }
}

/// Export has a separate schema so private clocks, generations, sequences and
/// correlation ordinals cannot accidentally be emitted by the storage encoder.
nonisolated public struct AnnexDiagnosticsExportRecord: Codable, Sendable {
    public enum Source: String, Codable, Sendable { case base, detailed }
    public struct Stall: Codable, Sendable {
        public let millisecondsSinceStart: UInt64
        public let durationMilliseconds: Int
        public let screen: AnnexPerformanceRecord.Screen
        public let activity: AnnexDetailedPerformanceRecord.Activity
        public let mainThreadMicroseconds: UInt64?
        public let observedTrigger: AnnexDetailedPerformanceRecord.Trigger
        public let correlation: AnnexDiagnosticsCorrelationAlias?
    }
    public struct Interval: Codable, Sendable {
        public let intervalMilliseconds: Int
        public let redraws: [Int]
        public let events: [Int]
        public let work: [AnnexPerformanceRecord.Timing]
        public let state: AnnexPerformanceRecord.State
        public let stalls: [Stall]
        public let droppedStalls: Int
        public let workspace: AnnexPerformanceRecord.Workspace?
    }
    public struct Update: Codable, Sendable {
        public let kind: AnnexDetailedPerformanceRecord.UpdateKind
        public let event: AnnexPerformanceRecord.Event
        public let correlation: AnnexDiagnosticsCorrelationAlias?
        public let bytes: UInt64
        public let decodeMicroseconds: UInt64
        public let queueMicroseconds: UInt64
        public let elapsedMicroseconds: UInt64
        public let projection: AnnexPerformanceRecord.Timing
        public let application: AnnexPerformanceRecord.Timing
        public let projectionObservation: AnnexDetailedPerformanceRecord.Observation
        public let applicationObservation: AnnexDetailedPerformanceRecord.Observation
        public let applicationExpected: Bool
        public let chunkPosition: AnnexDetailedPerformanceRecord.ChunkPosition
    }
    public struct Work: Codable, Sendable {
        public let activity: AnnexDetailedPerformanceRecord.Activity
        public let correlation: AnnexDiagnosticsCorrelationAlias?
        public let elapsedMicroseconds: UInt64
        public let delivery: AnnexDetailedPerformanceRecord.Delivery
    }
    public struct Presentation: Codable, Sendable {
        public let kind: AnnexDetailedPerformanceRecord.PresentationKind
        public let correlation: AnnexDiagnosticsCorrelationAlias?
        public let elapsedMicroseconds: UInt64
        public let observation: AnnexDetailedPerformanceRecord.Observation
    }
    public enum Payload: Codable, Sendable {
        case lifecycle(AnnexDetailedPerformanceRecord.Lifecycle, AnnexDetailedPerformanceRecord.Build?)
        case update(Update)
        case work(Work)
        case network(AnnexDetailedPerformanceRecord.Network)
        case refresh(AnnexDetailedPerformanceRecord.Refresh)
        case stall(Stall)
        case interval(Interval)
        case resources(AnnexDetailedPerformanceRecord.Resources)
        case frames(AnnexDetailedPerformanceRecord.Frames)
        case interaction(AnnexDetailedPerformanceRecord.InputLatency)
        case overflow(AnnexDetailedPerformanceRecord.Overflow)
        case presentation(Presentation)
    }
    public let sequence: UInt64
    public let millisecondsSinceStart: UInt64
    public let source: Source
    public let session: AnnexDiagnosticsSessionAlias?
    public let chat: AnnexDiagnosticsChatAlias?
    public let screen: AnnexPerformanceRecord.Screen
    public let agentKind: AnnexPerformanceRecord.AgentKind
    public let provider: AnnexPerformanceRecord.Provider
    public let payload: Payload
}

nonisolated public struct AnnexDiagnosticsExportHeader: Codable, Sendable {
    public let schema: UInt16
    public let startMinuteMilliseconds: Int64
    public let retainedMilliseconds: UInt64
    public let missingSegments: UInt16
    public init(origin: Int64, end: Int64, missingSegments: UInt16 = 0) {
        schema = 3; startMinuteMilliseconds = origin / 60_000 * 60_000
        retainedMilliseconds = end >= origin ? UInt64(end - origin) : 0
        self.missingSegments = missingSegments
    }
}

nonisolated public enum AnnexDiagnosticsExportLine: Codable, Sendable {
    case header(AnnexDiagnosticsExportHeader)
    case record(AnnexDiagnosticsExportRecord)
}

/// The ONE identity/time transform used by in-app export and the Mac executable.
/// No raw JSON pass-through. Each invocation has independent alias namespaces.
nonisolated public struct AnnexDiagnosticsExportTransform {
    private let origin: Int64
    private let key: SymmetricKey
    private let encoder: JSONEncoder
    private var nextSequence: UInt64 = 0
    private var chats: [AnnexPerformanceRecord.ChatID: AnnexDiagnosticsChatAlias] = [:]
    private var sessions: [AnnexPerformanceRecord.ChatID: AnnexDiagnosticsSessionAlias] = [:]
    public init(origin: Int64) {
        self.origin = origin; key = SymmetricKey(size: .bits256)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        self.encoder = encoder
    }
    private func relative(_ value: Int64) -> UInt64 { value >= origin ? UInt64(value - origin) : 0 }
    private mutating func chat(_ value: AnnexPerformanceRecord.ChatID?) throws -> AnnexDiagnosticsChatAlias? {
        guard let value else { return nil }
        if let known = chats[value] { return known }
        guard chats.count < 512 else { throw AnnexDiagnosticsFailure.tooManyLabels }
        let alias = AnnexDiagnosticsChatAlias(.random()); chats[value] = alias; return alias
    }
    private mutating func session(_ value: AnnexPerformanceRecord.ChatID) throws -> AnnexDiagnosticsSessionAlias {
        if let known = sessions[value] { return known }
        guard sessions.count < 256 else { throw AnnexDiagnosticsFailure.tooManyLabels }
        let alias = AnnexDiagnosticsSessionAlias(.random()); sessions[value] = alias; return alias
    }
    private struct Correlation: Encodable { let session: AnnexPerformanceRecord.ChatID; let local: AnnexDiagnosticsLocalCorrelation }
    private func correlation(_ value: AnnexDiagnosticsLocalCorrelation?, session: AnnexPerformanceRecord.ChatID) throws -> AnnexDiagnosticsCorrelationAlias? {
        guard let value else { return nil }
        let bytes = try encoder.encode(Correlation(session: session, local: value))
        return AnnexDiagnosticsCorrelationAlias(.init(opaqueDigest: Array(HMAC<SHA256>.authenticationCode(for: bytes, using: key))))
    }
    private func interval(_ value: AnnexPerformanceRecord) throws -> AnnexDiagnosticsExportRecord.Interval {
        try Self.validate(value)
        return .init(intervalMilliseconds: value.intervalMilliseconds, redraws: value.redraws, events: value.events,
                     work: value.work, state: value.state, stalls: value.stalls.map {
                         .init(millisecondsSinceStart: relative($0.unixMilliseconds), durationMilliseconds: $0.durationMilliseconds,
                               screen: $0.screen, activity: Self.activity($0.activity), mainThreadMicroseconds: nil, observedTrigger: .unknown, correlation: nil)
                     }, droppedStalls: value.droppedStalls, workspace: value.workspace)
    }
    private static func activity(_ value: AnnexPerformanceRecord.Activity) -> AnnexDetailedPerformanceRecord.Activity {
        switch value {
        case .snapshotApply: .snapshotApply
        case .eventApply: .eventApply
        case .transcriptProjection: .transcriptProjection
        case .layout: .layout
        case .unknown: .unknown
        }
    }
    private static func validTiming(_ value: AnnexPerformanceRecord.Timing) -> Bool {
        value.count >= 0 && value.maxMicroseconds <= value.totalMicroseconds
    }
    public static func validate(_ value: AnnexPerformanceRecord) throws {
        guard value.schema == 1 else { throw AnnexDiagnosticsFailure.unsupportedSchema }
        guard value.unixMilliseconds >= 0, value.unixMilliseconds <= 253_402_300_799_999,
              value.stalls.allSatisfy({ $0.unixMilliseconds >= 0 && $0.unixMilliseconds <= 253_402_300_799_999 }),
              value.redraws.count == AnnexPerformanceRecord.Part.allCases.count,
              value.events.count == AnnexPerformanceRecord.Event.allCases.count,
              value.work.count == AnnexPerformanceRecord.Work.allCases.count, value.stalls.count <= 20,
              value.redraws.allSatisfy({ $0 >= 0 }), value.events.allSatisfy({ $0 >= 0 }),
              value.intervalMilliseconds >= 0, value.droppedStalls >= 0, value.state.mountedRows >= 0,
              value.state.transcriptItems >= 0, value.state.transcriptBytes >= 0, value.state.toolOutputs >= 0,
              value.state.toolOutputBytes >= 0, value.state.largestItemBytes >= 0,
              value.state.thermal >= -1, value.state.thermal <= 3,
              value.stalls.allSatisfy({ $0.durationMilliseconds >= 100 }), value.work.allSatisfy({ validTiming($0) })
        else { throw AnnexDiagnosticsFailure.corrupt }
        if let workspace = value.workspace {
            guard workspace.snapshotCount >= 0, workspace.snapshotBytes >= 0, workspace.restRefreshCount >= 0,
                  validTiming(workspace.decode), validTiming(workspace.apply), validTiming(workspace.catalog) else { throw AnnexDiagnosticsFailure.corrupt }
        }
    }
    public mutating func transform(_ value: AnnexPerformanceRecord) throws -> AnnexDiagnosticsExportRecord {
        let payload = try interval(value), label = try chat(value.chat)
        nextSequence += 1
        return .init(sequence: nextSequence, millisecondsSinceStart: relative(value.unixMilliseconds), source: .base,
                     session: nil, chat: label, screen: value.screen, agentKind: value.agentKind, provider: value.provider, payload: .interval(payload))
    }
    public mutating func transform(_ value: AnnexDetailedPerformanceRecord) throws -> AnnexDiagnosticsExportRecord {
        guard value.schema == 3 else { throw AnnexDiagnosticsFailure.unsupportedSchema }
        let payload: AnnexDiagnosticsExportRecord.Payload
        switch value.payload {
        case .lifecycle(let phase, let build): payload = .lifecycle(phase, build)
        case .update(let update): payload = .update(.init(kind: update.kind, event: update.event,
            correlation: try correlation(update.receipt, session: value.session), bytes: update.bytes,
            decodeMicroseconds: update.decodeMicroseconds, queueMicroseconds: update.queueMicroseconds, elapsedMicroseconds: update.elapsedMicroseconds,
            projection: update.projection, application: update.application,
            projectionObservation: update.projectionObservation, applicationObservation: update.applicationObservation, applicationExpected: update.applicationExpected, chunkPosition: update.chunkPosition))
        case .work(let work): payload = .work(.init(activity: work.activity, correlation: try correlation(work.receipt, session: value.session), elapsedMicroseconds: work.elapsedMicroseconds, delivery: work.delivery))
        case .network(let network): payload = .network(network)
        case .refresh(let refresh): payload = .refresh(refresh)
        case .stall(let stall): payload = .stall(.init(millisecondsSinceStart: relative(stall.startMilliseconds),
            durationMilliseconds: stall.durationMilliseconds, screen: value.screen, activity: stall.activity, mainThreadMicroseconds: stall.mainThreadMicroseconds,
            observedTrigger: stall.observedTrigger, correlation: try correlation(stall.triggerReceipt, session: value.session)))
        case .interval(let base): payload = .interval(try interval(base))
        case .resources(let resources): payload = .resources(resources)
        case .frames(let frames): payload = .frames(frames)
        case .interaction(let input): payload = .interaction(input)
        case .overflow(let overflow): payload = .overflow(overflow)
        case .presentation(let presentation): payload = .presentation(.init(kind: presentation.kind,
            correlation: try correlation(presentation.receipt, session: value.session), elapsedMicroseconds: presentation.elapsedMicroseconds,
            observation: presentation.observation))
        }
        let label = try chat(value.chat), session = try session(value.session)
        nextSequence += 1
        return .init(sequence: nextSequence, millisecondsSinceStart: relative(value.unixMilliseconds), source: .detailed,
                     session: session, chat: label, screen: value.screen, agentKind: value.agentKind, provider: value.provider, payload: payload)
    }
}
