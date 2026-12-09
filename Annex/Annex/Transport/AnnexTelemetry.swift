import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Closed vocabulary: no API accepts URLs, identities, paths, prompts or error descriptions.
nonisolated public enum AnnexDiagnosticOperation: String, Codable, CaseIterable, Sendable {
    case appLaunch, foreground, background, navigation, settings, uiAction, discovery, resolve, manualAddress
    case handshake, trustInspection, pairing, restore, revoke, forget, connection, disconnect, reconnect, backoff
    case identity, status, projects, agents, capabilities, history, archive, media, command
    case start, send, steer, queued, interrupt, permission, question, spawn, removeQueued, wake, upload
    case createAgent, agentOptions, agentSettings, updateAgent, helperRequest, changes, updateProject, finishedQuick, grantRequest
    case iconCache, iconFetch
    case http, httpTiming, response, tls, websocket, ping, replay, stream, legacyDiagnostic
    case projectorApply, timelineBuild, markdownParse, conversationBody, messageBody, storeApply, mainActorDelay
    case composerEditTurnDelay, typingConversationBody, scrollGeometry, readingPreference, readingFrameReduce, chatDisplayLinkCallbackGap, chatViewport
    /// The chat header overflowed its bar (#554): widths and insets as numbers, what overflowed as events.
    case headerOverflow
    /// One voice call's start through the system call UI (#1073): stages and the fallback reason as fixed events,
    /// the attempt ordinal, elapsed time and a numeric error code. No IDs, handles, names, error text or content.
    case voiceSystemCallStart
}
/// Only these fixed kinds can produce UI/model performance summaries.
nonisolated public enum AnnexPerformanceOperation: String, CaseIterable, Sendable {
    case projectorApply, timelineBuild, markdownParse, conversationBody, messageBody, storeApply, mainActorDelay
    case composerEditTurnDelay, typingConversationBody, scrollGeometry, readingPreference, readingFrameReduce, chatDisplayLinkCallbackGap, chatViewport
    var diagnostic: AnnexDiagnosticOperation { AnnexDiagnosticOperation(rawValue: rawValue)! }
}
nonisolated public enum AnnexDiagnosticEvent: String, Codable, Sendable {
    case iconHit, iconMiss, iconFailure, iconEviction
    case found, resolved, snapshot, duplicate, gap, replayRequested, firstToken, chunk, completed
    case authenticated, rejected, queued, delivered, cancelled, background, overflow, connected, unsupported
    case headerSumExceedsBar, headerLeadingOutsideBar, headerPrincipalOutsideBar, headerTrailingOutsideBar
    case headerWhileWorking, headerKeyboardVisible, headerAfterResize
    // Voice system call start (#1073): stages reached.
    case callKitRequested, callKitAccepted, callKitStartAction, callKitAudioPrepared, callKitFulfilled
    case callKitDidActivate, callKitConnected, callKitRegistered
    // Why the call fell back to the in-app-only path (or ended before it connected).
    case callKitFallbackRequestRejected, callKitFallbackTimeout, callKitFallbackPrepareGuardRejected
    case callKitFallbackPrepareCategoryFailed, callKitFallbackCancelled, callKitFallbackReset, callKitFallbackNotRegistered
    // The rejecting error's domain, mapped to a fixed label (never the domain string itself).
    case callKitErrorRequestTransaction, callKitErrorCallKit, callKitErrorAudioSession, callKitErrorOSStatus, callKitErrorUnknown
    // CXErrorCodeRequestTransactionError values worth naming (CXError.h).
    case callKitUnentitled, callKitUnknownCallProvider, callKitInvalidAction
    #if DEBUG
    case scenePhaseObserved, transitionQueued, transitionWaiting, transitionStarted, transitionCompleted
    case disconnectStarted, disconnectCompleted, socketCancelStarted, socketCancelCompleted, socketTaskCompleted
    #endif
}
nonisolated public enum AnnexDiagnosticIdentifier: String, CaseIterable, Sendable {
    case peerInstanceID = "peer.service.instance.id"
    case connectionAttemptID = "annex.connection.attempt.id"
    case connectionID = "annex.connection.id"
}
nonisolated public enum AnnexDiagnosticNumber: String, Codable, Sendable {
    case cacheBytes, durationMs
    case statusCode, requestBytes, responseBytes, firstTokenMs, interChunkMs, maxInterChunkMs
    case chunks, bytes, attempt, backoffMs, discoveredCount, dnsMs, connectMs, tlsMs, firstByteMs
    case dnsCompleted, connectCompleted, tlsCompleted, requestSent, responseStarted, connectionReused
    case snapshotBytes, webSocketMessageLimitBytes, transportFrameLimitBytes
    case headerBarWidth, headerLeadingOrigin, headerTrailingInset, headerLeadingReservation, headerPrincipalWidth
    case headerTrailingReservation, headerOverflow, headerSampleAgeMs, headerStateBarWidth
    /// A rejecting error's numeric code (#1073); its domain is an event label, never a string. Numbers are stored
    /// non-negative, so a negative code (an OSStatus, say) is its magnitude with `errorCodeNegative` = 1.
    case errorCode, errorCodeNegative
    #if DEBUG
    case webSocketCloseCode, webSocketTaskState
    #endif
}
nonisolated public enum AnnexDiagnosticFailure: String, Codable, CaseIterable, Sendable {
    case none, cancelled, timeout, offline, dns, connection, tls, trust, identity, authentication
    case forbidden, invalidInput, malformed, tooLarge, overflow, unsupported, busy, conflict
    case outcomeUnknown, storage, server, rejected, unknown, abandoned
    public static func classify(_ error: Error) -> Self {
        if error is CancellationError { return .cancelled }
        if let error = error as? AnnexTransportError {
            switch error {
            case .invalidEndpoint, .invalidPin: return .invalidInput
            case .trustRequired: return .trust
            case .identityMismatch: return .identity
            case .credentialMissing, .unauthorized: return .authentication
            case .forbidden: return .forbidden
            case .unsupportedCapability: return .unsupported
            case .malformedResponse: return .malformed
            case .responseTooLarge, .commandTooLarge: return .tooLarge
            case .queueOverflow: return .overflow
            case .disconnected, .commandNotSent: return .connection
            case .commandOutcomeUnknown, .pairingRevocationOutcomeUnknown: return .outcomeUnknown
            case .commandInFlight: return .busy
            case .duplicateCommandConflict: return .conflict
            case .persistenceFailed: return .storage
            case .rejected(let status, _, _): return status >= 500 ? .server : .rejected
            case .rateLimited: return .busy
            }
        }
        if let error = error as? URLError {
            switch error.code {
            case .cancelled: return .cancelled
            case .timedOut: return .timeout
            case .notConnectedToInternet, .networkConnectionLost: return .offline
            case .cannotFindHost, .dnsLookupFailed: return .dns
            case .cannotConnectToHost: return .connection
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                 .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
                 .clientCertificateRejected, .clientCertificateRequired, .userCancelledAuthentication: return .tls
            default: return .unknown
            }
        }
        return .unknown
    }
}

nonisolated public struct AnnexDiagnosticRecord: Codable, Sendable, Identifiable {
    public let serviceName: String
    public let serviceInstanceID: String
    public let identifiers: [String: String]
    public let traceID: String
    public let id: String
    public let parentID: String?
    public let operation: AnnexDiagnosticOperation
    public let startedAt: Date
    public let durationMs: Double
    public let spanKind: Int
    public let failure: AnnexDiagnosticFailure
    public let measurements: [String: Double]
    public let events: [String]
    /// When each of `events` happened, in milliseconds after `startedAt`. Nil in snapshots from older builds.
    public let eventOffsetsMs: [Double]?
    /// Optional for compatibility with earlier diagnostic snapshots. Both values are closed enums.
    public var uiAction: AnnexUIAction? = nil
}
/// Routine work counted instead of recorded span by span; see `AnnexTelemetry.measureRoutine`.
nonisolated public struct AnnexDiagnosticSummary: Sendable, Equatable {
    public let operation: AnnexDiagnosticOperation
    /// Completed operations, including slow and failed ones.
    public let count: Int
    /// At or over the slow threshold; each of these, and each failure, is also a span.
    public let slow: Int
    public let failed: Int
    public let totalMs: Double
    public let maxMs: Double
    public var messageCount: Int = 0
    public var textBytes: Int = 0
    public var visibleRows: Int = 0
    public var laidOutRows: Int = 0
    public var windowStartUnixMs: Double = 0
    public var windowEndUnixMs: Double = 0
    public var meanMs: Double { count == 0 ? 0 : totalMs / Double(count) }
}
nonisolated public struct AnnexDiagnosticSnapshot: Codable, Sendable {
    public let schemaVersion: Int
    public let enabled: Bool
    public let remoteExportEnabled: Bool
    public let dropped: Int
    public let records: [AnnexDiagnosticRecord]
}

/// Synchronous, bounded, memory-only capture. All mutable state is protected by lock.
/// Observers are Sendable and invoked after releasing it; no timer, disk or queue.
nonisolated final class AnnexSpanBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [AnnexDiagnosticRecord] = []
    private var enabled = false
    private var remoteEnabled = false
    private var generation = 0
    private var dropped = 0
    private let capacity: Int
    private let instanceID: UUID
    private var observers: [UUID: @Sendable (AnnexDiagnosticRecord) -> Void] = [:]
    init(capacity: Int, instanceID: UUID = UUID()) { self.capacity = min(512, max(1, capacity)); self.instanceID = instanceID }
    func observe(_ observer: @escaping @Sendable (AnnexDiagnosticRecord) -> Void) -> UUID {
        lock.withLock { let token = UUID(); observers[token] = observer; return token }
    }
    func removeObserver(_ token: UUID) { _ = lock.withLock { observers.removeValue(forKey: token) } }
    func configure(enabled: Bool) -> Int {
        lock.withLock { self.enabled = enabled; generation += 1; records.removeAll(); dropped = 0; return generation }
    }
    func setRemoteEnabled(_ value: Bool) { lock.withLock { remoteEnabled = value } }
    func captureGeneration() -> Int? { lock.withLock { enabled ? generation : nil } }
    func snapshot() -> AnnexDiagnosticSnapshot {
        lock.withLock { .init(schemaVersion: 1, enabled: enabled, remoteExportEnabled: enabled && remoteEnabled, dropped: dropped, records: records) }
    }
    func drop() { lock.withLock { if enabled { dropped = min(Int.max - 1, dropped + 1) } } }
    func append(_ input: AnnexDiagnosticRecord, generation ticket: Int) {
        let delivery = lock.withLock { () -> (AnnexDiagnosticRecord, [@Sendable (AnnexDiagnosticRecord) -> Void])? in
            guard enabled, ticket == generation else { return nil }
            let durationMs = min(600_000, max(0, input.durationMs))
            let events = input.events.prefix(32).enumerated().compactMap { index, name -> (String, Double)? in
                guard let event = AnnexDiagnosticEvent(rawValue: name) else { return nil }
                let offset = input.eventOffsetsMs.flatMap { index < $0.count ? $0[index] : nil } ?? 0
                return (event.rawValue, offset.isFinite ? min(durationMs, max(0, offset)) : 0)
            }
            let numbers = input.measurements.filter { key, value in
                AnnexDiagnosticNumber.allKeys.contains { $0.rawValue == key } && value.isFinite
            }.mapValues { min(1_000_000_000, max(0, $0)) }
            let identifiers = input.identifiers.filter { key, value in
                AnnexDiagnosticIdentifier.allCases.contains { $0.rawValue == key }
                    && AnnexTelemetryHandshake.canonicalUUID(value) != nil
            }
            let record = AnnexDiagnosticRecord(serviceName: "clubhouse-go", serviceInstanceID: instanceID.uuidString.lowercased(),
                identifiers: identifiers, traceID: input.traceID, id: input.id, parentID: input.parentID,
                operation: input.operation, startedAt: input.startedAt, durationMs: durationMs, spanKind: input.spanKind,
                failure: input.failure, measurements: numbers, events: events.map(\.0), eventOffsetsMs: events.map(\.1),
                uiAction: input.operation == .uiAction ? input.uiAction : nil)
            if records.count == capacity { records.removeFirst(); dropped = min(Int.max - 1, dropped + 1) }
            records.append(record)
            return (record, Array(observers.values))
        }
        // Outside the lock: observers may record into other telemetry.
        if let (record, recipients) = delivery { recipients.forEach { $0(record) } }
    }
}
nonisolated private extension AnnexDiagnosticNumber {
    static let allKeys: [Self] = {
        var keys: [Self] = [.cacheBytes, .durationMs, .statusCode, .requestBytes, .responseBytes, .firstTokenMs, .interChunkMs,
            .maxInterChunkMs, .chunks, .bytes, .attempt, .backoffMs, .discoveredCount, .dnsMs, .connectMs, .tlsMs, .firstByteMs,
            .dnsCompleted, .connectCompleted, .tlsCompleted, .requestSent, .responseStarted, .connectionReused,
            .snapshotBytes, .webSocketMessageLimitBytes, .transportFrameLimitBytes,
            .headerBarWidth, .headerLeadingOrigin, .headerTrailingInset, .headerLeadingReservation, .headerPrincipalWidth,
            .headerTrailingReservation, .headerOverflow, .headerSampleAgeMs, .headerStateBarWidth]
        #if DEBUG
        keys += [.webSocketCloseCode, .webSocketTaskState]
        #endif
        return keys
    }()
}
nonisolated public final class AnnexDiagnosticSpan: @unchecked Sendable {
    fileprivate let context: AnnexTraceContext?
    fileprivate let started: TimeInterval
    fileprivate let generation: Int?
    private let lock = NSLock()
    private var ended = false
    private let clock: @Sendable () -> TimeInterval
    private let wallClock: @Sendable () -> Date
    private let buffer: AnnexSpanBuffer?
    private let operation: AnnexDiagnosticOperation
    private let startedAt: Date
    private let parentID: String?
    private var numbers: [String: Double] = [:]
    private var identifiers: [String: String] = [:]
    private var events: [(String, Date)] = []
    private var failure = AnnexDiagnosticFailure.none
    private var action: AnnexUIAction?
    // The previous SDK allowed 24 attributes including capture.generation.
    private var attributeKeys = Set<String>()
    init(context: AnnexTraceContext?, parentID: String? = nil, operation: AnnexDiagnosticOperation = .http,
         startedAt: Date? = nil, buffer: AnnexSpanBuffer? = nil, generation: Int?,
         clock: @escaping @Sendable () -> TimeInterval, wallClock: @escaping @Sendable () -> Date = { Date() }) {
        self.context = context; self.parentID = parentID; self.operation = operation
        self.buffer = buffer; self.generation = generation; self.clock = clock; self.wallClock = wallClock
        self.startedAt = startedAt ?? wallClock(); started = clock()
    }
    private func admit(_ key: String) -> Bool {
        guard !ended, context != nil, attributeKeys.contains(key) || attributeKeys.count < 23 else { return false }
        attributeKeys.insert(key); return true
    }
    public func number(_ key: AnnexDiagnosticNumber, _ value: Double) {
        guard value.isFinite else { return }
        lock.withLock { if admit(key.rawValue) { numbers[key.rawValue] = min(1_000_000_000, max(0, value)) } }
    }
    public func identifier(_ key: AnnexDiagnosticIdentifier, _ value: UUID) {
        lock.withLock { if admit(key.rawValue) { identifiers[key.rawValue] = value.uuidString.lowercased() } }
    }
    public func event(_ event: AnnexDiagnosticEvent) {
        lock.withLock { if !ended, context != nil, events.count < 32 { events.append((event.rawValue, wallClock())) } }
    }
    fileprivate func uiAction(_ action: AnnexUIAction) {
        lock.withLock { if admit("ui.screen") && admit("ui.control") { self.action = action } }
    }
    public func fail(_ error: Error) { fail(AnnexDiagnosticFailure.classify(error)) }
    public func fail(_ failure: AnnexDiagnosticFailure) {
        lock.withLock { if admit("failure") { self.failure = failure } }
    }
    public var elapsedMs: Double { max(0, (clock() - started) * 1000) }
    fileprivate var isRecording: Bool { lock.withLock { !ended && context != nil } }
    public func end() {
        let record: AnnexDiagnosticRecord? = lock.withLock {
            guard !ended else { return nil }
            ended = true
            guard let context else { return nil }
            let durationMs = min(600_000, max(0, wallClock().timeIntervalSince(startedAt) * 1_000))
            return .init(serviceName: "clubhouse-go", serviceInstanceID: "", identifiers: identifiers,
                         traceID: context.traceID, id: context.spanID, parentID: parentID, operation: operation,
                         startedAt: startedAt, durationMs: durationMs,
                         spanKind: operation == .http || operation == .websocket ? 3 : operation == .stream ? 5 : 1,
                         failure: failure, measurements: numbers, events: events.map(\.0),
                         eventOffsetsMs: events.map { min(durationMs, max(0, $0.1.timeIntervalSince(startedAt) * 1_000)) },
                         uiAction: action)
        }
        if let record, let generation { buffer?.append(record, generation: generation) }
    }
    deinit { end() }
}

nonisolated public final class AnnexTelemetry: @unchecked Sendable {
    public static let shared = AnnexTelemetry()
    public let instanceID: UUID
    public var isEnabled: Bool { exporter.captureGeneration() != nil }
    /// Capture the user chose in Connection diagnostics.
    private var localCapture = false
    /// Capture because the user enrolled in developer feedback, whose telemetry exports these records.
    private var enrolledCapture = false
    private var enrolledOwners: Set<UUID> = []
    public var capturesForEnrollment: Bool { lock.withLock { enrolledCapture } }
    @TaskLocal public static var current: AnnexDiagnosticSpan?
    private let lock = NSLock()
    private let exporter: AnnexSpanBuffer
    private var active: [AnnexDiagnosticSpan] = []
    private var summaries: [AnnexDiagnosticOperation: AnnexDiagnosticSummary] = [:]
    private let clock: @Sendable () -> TimeInterval
    private let wallClock: @Sendable () -> Date
    private var summaryWindowStart: Date
    public init(capacity: Int = 256, instanceID: UUID = UUID(), clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }, wallClock: @escaping @Sendable () -> Date = { Date() }) {
        self.wallClock = wallClock; summaryWindowStart = wallClock()
        let instanceID = AnnexTelemetryHandshake.canonicalUUID(instanceID.uuidString.lowercased()) == nil ? UUID() : instanceID
        self.clock = clock; self.instanceID = instanceID
        let exporter = AnnexSpanBuffer(capacity: capacity, instanceID: instanceID); self.exporter = exporter

    }
    private static func randomHex(bytes: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        var values = (0..<bytes).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        while values.allSatisfy({ $0 == 0 }) {
            values = (0..<bytes).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        }
        return values.map { String(format: "%02x", $0) }.joined()
    }
    public func setRemoteExportEnabled(_ enabled: Bool) { exporter.setRemoteEnabled(enabled) }
    /// The user's Connection diagnostics choice. Capture stays on while enrolled (`setEnrolledCapture`).
    public func setEnabled(_ enabled: Bool) { lock.withLock { localCapture = enabled; reconfigureLocked() } }
    /// A bridge releases only its own capture lease. Disposing an older bridge cannot turn off
    /// capture required by a newer bridge, or the user's separate local capture choice.
    public func setEnrolledCapture(_ enabled: Bool, owner: UUID) {
        lock.withLock {
            if enabled { enrolledOwners.insert(owner) } else { enrolledOwners.remove(owner) }
            updateEnrolledCaptureLocked()
        }
    }
    private func updateEnrolledCaptureLocked() {
        let enabled = !enrolledOwners.isEmpty
        guard enrolledCapture != enabled else { return }
        let wasOn = localCapture || enrolledCapture
        enrolledCapture = enabled
        if wasOn != (localCapture || enrolledCapture) { reconfigureLocked() }
    }
    /// Independent observers cannot replace each other; removing one leaves the others installed.
    @discardableResult public func observeRecords(_ observer: @escaping @Sendable (AnnexDiagnosticRecord) -> Void) -> UUID { exporter.observe(observer) }
    public func removeRecordObserver(_ token: UUID) { exporter.removeObserver(token) }
    public func clear() { lock.withLock { reconfigureLocked() } }
    private func reconfigureLocked() {
        _ = exporter.configure(enabled: localCapture || enrolledCapture) // Fence late completion before ending old scopes.
        active.forEach { $0.end() }; active.removeAll(); summaries.removeAll(); summaryWindowStart = wallClock()
    }
    public func snapshot() -> AnnexDiagnosticSnapshot { expire(); return exporter.snapshot() }
    public func exportJSON(maximumBytes: Int = 512 * 1024) throws -> Data {
        let data = try JSONEncoder().encode(snapshot())
        guard data.count <= min(512 * 1024, max(0, maximumBytes)) else { throw AnnexTransportError.responseTooLarge }
        return data
    }
    private func expire() {
        lock.withLock {
            active.removeAll { scope in
                if scope.elapsedMs >= 600_000 { scope.fail(.timeout); scope.end(); return true }
                return !scope.isRecording
            }
        }
    }
    public func begin(_ operation: AnnexDiagnosticOperation, parent: AnnexDiagnosticSpan? = AnnexTelemetry.current, remoteParent: AnnexTraceContext? = nil,
                      startedAt: Date? = nil) -> AnnexDiagnosticSpan {
        expire()
        return lock.withLock {
            guard let generation = exporter.captureGeneration(), active.count < 128 else {
                exporter.drop(); return AnnexDiagnosticSpan(context: nil, generation: nil, clock: clock)
            }
            // An explicit child of pre-clear/disabled work must not reappear in a new capture.
            if let parent, parent.generation != generation {
                return AnnexDiagnosticSpan(context: nil, generation: nil, clock: clock)
            }
            let inherited = remoteParent ?? parent?.context
            let traceID = inherited?.traceID ?? Self.randomHex(bytes: 16)
            let spanID = Self.randomHex(bytes: 8)
            // AlwaysOn sampling previously sampled even a remote unsampled parent.
            let flags = "01"
            let context = AnnexTraceContext(traceparent: "00-\(traceID)-\(spanID)-\(flags)")
            let result = AnnexDiagnosticSpan(context: context, parentID: inherited?.spanID, operation: operation,
                startedAt: startedAt, buffer: exporter, generation: generation, clock: clock, wallClock: wallClock)
            active.append(result); return result
        }
    }
    /// Called only after the request's exact pinned endpoint has been validated.
    /// Capture off strips all trace headers; no baggage is ever propagated.
    public func inject(into request: inout URLRequest, span: AnnexDiagnosticSpan? = AnnexTelemetry.current) {
        request.setValue(nil, forHTTPHeaderField: "traceparent")
        request.setValue(nil, forHTTPHeaderField: "tracestate")
        request.setValue(nil, forHTTPHeaderField: "baggage")
        request.setValue(traceparent(for: span), forHTTPHeaderField: "traceparent")
    }
    public func traceparent(for span: AnnexDiagnosticSpan?) -> String? {
        guard let generation = exporter.captureGeneration(), span?.generation == generation,
              let context = span?.context else { return nil }
        return context.traceparent
    }
    public func record(_ operation: AnnexDiagnosticOperation, event: AnnexDiagnosticEvent? = nil) {
        let span = begin(operation); if let event { span.event(event) }; span.end()
    }
    /// Call once inside the user action, before its work. This counts intent, not command completion or view appearance.
    /// It uses the same capture/enrollment generation fence and bounded ring as every other diagnostic record.
    public func recordAction(screen: AnnexUIAction.Screen, control: AnnexUIAction.Control) {
        let span = begin(.uiAction)
        span.uiAction(.init(screen: screen, control: control))
        span.end()
    }
    public func measure<T>(_ operation: AnnexDiagnosticOperation, isolation: isolated (any Actor)? = #isolation,
                           body: () async throws -> T) async rethrows -> T {
        let span = begin(operation)
        defer { span.end() }
        do { return try await Self.$current.withValue(span) { try await body() } }
        catch { span.fail(error); throw error }
    }
    /// For frequent routine work, such as the WebSocket ping every 20 s per desktop, which as one span
    /// each would push useful spans out of the ring (and the feedback incident window) within the hour.
    /// Every run is counted in a summary (`drainSummaries`); only failed runs and runs at or over
    /// `slowMs` become a span, backdated to when the work started.
    public func measureRoutine<T>(_ operation: AnnexDiagnosticOperation, slowMs: Double, isolation: isolated (any Actor)? = #isolation,
                                  body: () async throws -> T) async rethrows -> T {
        let parent = Self.current, startedAt = Date(), started = clock()
        func finish(_ failure: AnnexDiagnosticFailure) {
            let elapsed = max(0, (clock() - started) * 1000)
            let slow = elapsed >= slowMs
            guard summarize(operation, elapsed, slow: slow, failed: failure != .none), slow || failure != .none else { return }
            let span = begin(operation, parent: parent, startedAt: startedAt)
            if failure != .none { span.fail(failure) }
            span.end()
        }
        do { let value = try await body(); finish(.none); return value }
        catch { finish(AnnexDiagnosticFailure.classify(error)); throw error }
    }
    /// High-frequency local work is aggregated, never one span per chunk/body pass. The caller supplies only a count.
    /// Synchronous timing covers construction/model work, not subsequent SwiftUI layout or GPU rendering.
    public func measurePerformance<T>(_ operation: AnnexPerformanceOperation, messageCount: Int = 0, textBytes: Int = 0, body: () throws -> T) rethrows -> T {
        guard let generation = exporter.captureGeneration() else { return try body() }
        let started = clock()
        defer {
            let elapsed = max(0, (clock() - started) * 1000)
            _ = summarize(operation.diagnostic, elapsed, slow: elapsed >= 16, failed: false,
                          messageCount: messageCount, textBytes: textBytes, generation: generation)
        }
        return try body()
    }
    /// Scheduling delay is supplied by a monotonic-clock probe; never records a stack or free-form label.
    public func recordMainActorDelay(durationMs: Double, messageCount: Int) {
        guard durationMs.isFinite else { return }
        _ = summarize(.mainActorDelay, max(0, durationMs), slow: durationMs >= 100, failed: false, messageCount: messageCount)
    }
    /// From a composer's binding edit to the next queued main-thread turn. This is a scheduling
    /// proxy, not key delivery or presentation latency. No text, lengths or input identities are accepted.
    public func recordComposerEdit(messageCount: Int) {
        guard let generation = exporter.captureGeneration() else { return }
        let started = clock()
        DispatchQueue.main.async { [self] in
            let ms = max(0, (clock() - started) * 1_000)
            _ = summarize(.composerEditTurnDelay, ms, slow: ms >= 100, failed: false,
                          messageCount: messageCount, generation: generation)
        }
    }
    /// External monotonic-clock samples and row counts, bounded just like synchronous measurements.
    public func recordPerformance(_ operation: AnnexPerformanceOperation, durationMs: Double, messageCount: Int = 0,
                                  visibleRows: Int = 0, laidOutRows: Int = 0) {
        guard durationMs.isFinite else { return }
        let threshold: Double = operation == .chatDisplayLinkCallbackGap ? 50 : 16
        _ = summarize(operation.diagnostic, max(0, durationMs), slow: durationMs >= threshold, failed: false,
                      messageCount: messageCount, visibleRows: visibleRows, laidOutRows: laidOutRows)
    }
    /// Returns and resets the routine summaries counted since the last call (or since capture changed).
    public func drainSummaries() -> [AnnexDiagnosticSummary] {
        lock.withLock {
            let end = wallClock()
            defer { summaries.removeAll(); summaryWindowStart = end }
            return summaries.values.map { value in
                var value = value
                value.windowStartUnixMs = summaryWindowStart.timeIntervalSince1970 * 1_000
                value.windowEndUnixMs = max(summaryWindowStart, end).timeIntervalSince1970 * 1_000
                return value
            }.sorted { $0.operation.rawValue < $1.operation.rawValue }
        }
    }
    /// False, counting nothing, while capture is off.
    private func summarize(_ operation: AnnexDiagnosticOperation, _ ms: Double, slow: Bool, failed: Bool, messageCount: Int = 0, textBytes: Int = 0, visibleRows: Int = 0, laidOutRows: Int = 0, generation: Int? = nil) -> Bool {
        lock.withLock {
            guard let current = exporter.captureGeneration(), generation == nil || generation == current else { return false }
            let ms = min(600_000, ms), old = summaries[operation]
            summaries[operation] = AnnexDiagnosticSummary(operation: operation, count: min(1_000_000, (old?.count ?? 0) + 1),
                slow: min(1_000_000, (old?.slow ?? 0) + (slow ? 1 : 0)), failed: min(1_000_000, (old?.failed ?? 0) + (failed ? 1 : 0)),
                totalMs: min(1e12, (old?.totalMs ?? 0) + ms), maxMs: max(old?.maxMs ?? 0, ms), messageCount: max(old?.messageCount ?? 0, min(1_000_000, max(0, messageCount))),
                textBytes: max(old?.textBytes ?? 0, min(1_000_000_000, max(0, textBytes))),
                visibleRows: max(old?.visibleRows ?? 0, min(1_000_000, max(0, visibleRows))),
                laidOutRows: max(old?.laidOutRows ?? 0, min(1_000_000, max(0, laidOutRows))))
            return true
        }
    }
}

nonisolated extension AnnexReadRoute {
    var diagnosticOperation: AnnexDiagnosticOperation {
        switch self {
        case .identity: .identity
        case .status: .status
        case .projects: .projects
        case .capabilities, .network: .capabilities
        case .agents, .agentState: .agents
        case .chat, .chatHistory: .history
        case .chatSessions, .sessions, .transcript: .archive
        case .chatContent, .chatLink, .chatStat: .media
        case .createOptions: .agentOptions
        case .agentSettings, .helperRouting, .dispatcherSettings, .groupRoles, .groupRoleOutcome: .agentSettings
        case .handoffs, .handoffTargets: .history
        case .gitStatus, .gitDiff: .changes
        }
    }
}
nonisolated extension AnnexCommand {
    var diagnosticOperation: AnnexDiagnosticOperation {
        switch kind {
        case .send(_, _, _, let delivery, _): delivery == .steer ? .steer : delivery == .queued ? .queued : .send
        case .start, .providerStartV2: .start
        case .stop, .interrupt: .interrupt
        case .removeQueued: .removeQueued
        case .permission: .permission
        case .question: .question
        case .spawn: .spawn
        case .create: .createAgent
        case .groupCreate, .handoff: .command
        case .update: .updateAgent
        case .setModel, .setLevel, .setDispatcherEnabled, .providerPreviewV2, .providerChangeV2,
             .updateDispatcher, .setDispatcherModels, .clearDispatcherChat, .forgetDispatcherEverything: .command
        case .helperApprove, .helperDecline: .helperRequest
        case .answerGrant: .grantRequest
        case .requestAppUpdate, .checkAppUpdate, .cancelAppUpdate: .command
        case .setProjectPinned, .setProjectInactive: .updateProject
        case .dismissFinishedQuick, .clearFinishedQuick: .finishedQuick
        }
    }
}
