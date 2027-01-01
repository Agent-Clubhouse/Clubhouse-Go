import Foundation
#if canImport(UIKit) && !os(watchOS)
import UIKit
#endif

/// Supplies the enrollment access token. `Client` conforms; tests may inject another provider.
public protocol TelemetryAccess: Sendable {
    var enrollmentSignal: EnrollmentSignal { get }
    func telemetryToken(refresh: Bool) async -> String?
}
extension Client: TelemetryAccess {}

public enum TelemetrySeverity: Int, Sendable {
    case trace = 1, debug = 5, info = 9, warn = 13, error = 17, fatal = 21
    var text: String { switch self { case .trace: "TRACE"; case .debug: "DEBUG"; case .info: "INFO"; case .warn: "WARN"; case .error: "ERROR"; case .fatal: "FATAL" } }
}
public enum TelemetrySpanKind: Int, Sendable { case internalKind = 1, server, client, producer, consumer }
public enum TelemetrySpanStatus: Sendable, Equatable { case unset, ok, error }

public struct TelemetrySpanContext: Sendable, Equatable {
    public let traceID: String
    public let spanID: String
    public init(traceID: String, spanID: String) throws {
        guard isTelemetryID(traceID, length: 32), isTelemetryID(spanID, length: 16) else { throw FramebriarError.invalidInput }
        self.traceID = traceID; self.spanID = spanID
    }
    init(unchecked traceID: String, _ spanID: String) { self.traceID = traceID; self.spanID = spanID }
    /// False for the empty context of a span that never recorded (telemetry was off when it started).
    var isValid: Bool { isTelemetryID(traceID, length: 32) && isTelemetryID(spanID, length: 16) }
}
/// A W3C trace or span id: exactly `length` lowercase hex characters, not all zeros.
func isTelemetryID(_ value: String, length: Int) -> Bool {
    var count = 0, nonZero = false
    for byte in value.utf8 {
        guard count < length, (48...57).contains(byte) || (97...102).contains(byte) else { return false }
        count += 1
        if byte != 48 { nonZero = true }
    }
    return count == length && nonZero
}

/// A span already recorded elsewhere, e.g. a host's local incident ring buffer. Exported with its
/// events (at most 32, 16 attributes each) through the same queue, ring and status handling.
public struct RecordedSpan: Sendable {
    public struct Event: Sendable {
        public let name: String, time: Date, attributes: TelemetryAttributes
        public init(name: String, time: Date, attributes: TelemetryAttributes = [:]) { self.name = name; self.time = time; self.attributes = attributes }
    }
    public let context: TelemetrySpanContext
    public let parentSpanID: String?
    public let name: String
    public let kind: TelemetrySpanKind
    public let start: Date, end: Date
    public let attributes: TelemetryAttributes
    public let events: [Event]
    public let status: TelemetrySpanStatus
    public init(context: TelemetrySpanContext, parentSpanID: String? = nil, name: String, kind: TelemetrySpanKind = .internalKind,
                start: Date, end: Date, attributes: TelemetryAttributes = [:], events: [Event] = [], status: TelemetrySpanStatus = .unset) throws {
        guard start.timeIntervalSince1970.isFinite, end.timeIntervalSince1970.isFinite,
              end >= start, parentSpanID.map({ isTelemetryID($0, length: 16) }) ?? true else { throw FramebriarError.invalidInput }
        self.context = context; self.parentSpanID = parentSpanID; self.name = name; self.kind = kind
        self.start = start; self.end = end; self.attributes = attributes; self.events = events; self.status = status
    }
}

/// Enrolled-user telemetry (traces, logs, delta metrics) for Swift apps, sent as standard OTLP/HTTP
/// JSON to the enrollment route `{endpoint}/v1/otlp/v1/{traces,logs,metrics}` with the current
/// enrollment access token (docs/telemetry.md). Memory only: nothing is written to disk and nothing
/// survives a relaunch. Not enrolled, disconnected, revoked or a 403 => every call is a no-op.
public final class Telemetry: @unchecked Sendable {
    public enum Mode: Sendable { case continuous, excerptOnly }
    public struct Stats: Sendable {
        public let sent: Int, dropped: Int, requests: Int, buffered: Int, bufferedBytes: Int, series: Int
        public let forbidden: Bool, blockedUntil: Date, nextFlushAt: Date?, ringLogs: Int, ringSpans: Int
        /// Why records aren't leaving right now. `noToken` includes a paused Client.
        public let blockedReason: BlockedReason
        /// Last 2xx from the gateway in this process.
        public let lastSuccessAt: Date?
    }
    public enum BlockedReason: String, Sendable { case none, noToken = "no-token", backoff, forbidden, disabled }

    /// Instances alive in this process that haven't been disposed. Hosts can assert on this in tests:
    /// expect one per Client.
    public static var liveInstanceCount: Int { liveInstances.withLock { $0 } }
    private static let liveInstances = LiveInstanceCount()
    public static let sdkVersion = "0.1.0"
    @TaskLocal static var activeSpan: TelemetrySpanContext?

    public let sessionID: String
    public let mode: Mode
    public let serviceVersion: String?
    private let access: any TelemetryAccess
    private let transport: any HTTPTransport
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async -> Void
    private let random: @Sendable () -> Double
    private let base: URL
    private let common: TelemetryAttributes
    private let commonKeyValues: [KeyValue]
    private let resource: [KeyValue]
    private let scope = ["name": "framebriar.swift", "version": Telemetry.sdkVersion]
    private var observer: UUID?
    private var lifecycle: [NSObjectProtocol] = []

    private enum EntryState { case local, queued, inflight, sent, rejected }
    private enum Payload { case span(SpanRecord), log(LogRecordData), metric(Instrument, MetricPoint) }
    private enum MetricPoint { case number(NumberPoint), exponential(ExponentialPoint) }
    private final class Entry { let payload: Payload; let at: Date; var state = EntryState.local; init(_ p: Payload, _ at: Date) { payload = p; self.at = at } }
    private struct RingSlot { let seq: UInt64; let entry: Entry }
    private struct Item { var payload: Payload; let size: Int; let entry: Entry? }
    /// FIFO whose head advances instead of shifting the tail, so evicting the oldest record or taking a
    /// batch costs the records removed, not the records left. The dead prefix is reclaimed once it is
    /// at least half as long as the live part, which keeps removal amortized O(1).
    private struct HeadQueue<Element> {
        private var storage: [Element?] = []
        private var head = 0
        var count: Int { storage.count - head }
        var isEmpty: Bool { head == storage.count }
        subscript(offset: Int) -> Element { storage[head + offset]! }
        mutating func append(_ element: Element) { storage.append(element) }
        mutating func prepend(_ elements: [Element]) {
            guard !elements.isEmpty else { return }
            storage.replaceSubrange(0..<head, with: elements.map { Optional($0) }); head = 0
        }
        mutating func removeFirst(_ n: Int) {
            guard n > 0 else { return }
            let end = head + n
            for i in head..<end { storage[i] = nil }
            head = end
            if head == storage.count { storage.removeAll(keepingCapacity: true); head = 0 }
            else if head * 2 >= storage.count - head { storage.removeFirst(head); head = 0 }
        }
        mutating func popFirst(_ n: Int) -> [Element] {
            var taken: [Element] = []
            taken.reserveCapacity(n)
            for i in head..<head + n { taken.append(storage[i]!) }
            removeFirst(n)
            return taken
        }
        mutating func removeAll(where shouldRemove: (Element) -> Bool) {
            if head > 0 { storage.removeFirst(head); head = 0 }
            storage.removeAll { shouldRemove($0!) }
        }
        mutating func reset() { storage.removeAll(keepingCapacity: true); head = 0 }
    }
    fileprivate struct SeriesKey: Hashable {
        let attributes: [KeyValue]
        static func == (lhs: SeriesKey, rhs: SeriesKey) -> Bool {
            guard lhs.attributes.count == rhs.attributes.count else { return false }
            for i in 0..<lhs.attributes.count {
                let a = lhs.attributes[i], b = rhs.attributes[i]
                guard a.key == b.key else { return false }
                switch (a.value.value, b.value.value) {
                case (.string(let s1), .string(let s2)): if s1 != s2 { return false }
                case (.int(let i1), .int(let i2)): if i1 != i2 { return false }
                case (.double(let d1), .double(let d2)): if d1.bitPattern != d2.bitPattern { return false }
                case (.bool(let b1), .bool(let b2)): if b1 != b2 { return false }
                default: return false
                }
            }
            return true
        }
        func hash(into hasher: inout Hasher) {
            hasher.combine(attributes.count)
            for kv in attributes {
                hasher.combine(kv.key)
                switch kv.value.value {
                case .string(let s): hasher.combine(0); hasher.combine(s)
                case .int(let i): hasher.combine(1); hasher.combine(i)
                case .double(let d): hasher.combine(2); hasher.combine(d.bitPattern)
                case .bool(let b): hasher.combine(3); hasher.combine(b)
                }
            }
        }
    }
    private static let overflowAttributes = [KeyValue("otel.metric.overflow", true)]
    private static let overflowSeriesKey = SeriesKey(attributes: overflowAttributes)
    fileprivate enum InstrumentKind { case counter, gauge, histogram }
    fileprivate final class Series {
        let attributes: [KeyValue]
        private var cachedSortKey: String?
        var sortKey: String {
            if let k = cachedSortKey { return k }
            let k = attributes.isEmpty ? "" : attributes.map { "\($0.key)=\($0.value.value)" }.sorted().joined(separator: "\u{1}")
            cachedSortKey = k
            return k
        }
        var value = 0.0
        var histogram: ExponentialHistogram?
        init(_ a: [KeyValue], histogram: Bool) {
            attributes = a; self.histogram = histogram ? ExponentialHistogram() : nil
        }
    }
    fileprivate final class Instrument: @unchecked Sendable {
        let kind: InstrumentKind, name: String, unit: String?, summary: String?
        // Empty dataPoints leaves exactly the per-instrument framing. Measured once under the queue lock.
        lazy var framingBytes = (try? JSONEncoder().encode(MetricOut(self)).count) ?? TelemetryLimits.itemBytes
        var emptySeries: Series?
        var series: [SeriesKey: Series] = [:]
        var seriesCount: Int { series.count + (emptySeries != nil ? 1 : 0) }
        init(_ k: InstrumentKind, _ n: String, _ u: String?, _ d: String?) { kind = k; name = n; unit = u; summary = d }
        func clearSeries() { emptySeries = nil; series.removeAll(keepingCapacity: true) }
    }

    private let lock = NSLock()
    private var queue = HeadQueue<Item>()
    private var queuedBytes = 0
    private let sizeEncoder = JSONEncoder() // only used under `lock`
    private var logRing = HeadQueue<RingSlot>()
    private var spanRing = HeadQueue<RingSlot>()
    private var ringSeq: UInt64 = 0
    private var ringMonotonic = true
    private var ringLastAt = Date.distantPast
    private var instruments: [String: Instrument] = [:]
    private var seriesTotal = 0
    private var windowStart: Date
    private var epoch = 0
    private var forbidden = false
    private var disposed = false
    private var lastToken: String?
    private var blockedUntil = Date.distantPast
    private var blockedForToken = false // only a missing token; a background pass may still use its cached one
    private var failures = 0
    private var splitting = false
    private var batchLimit = TelemetryLimits.batchBytes
    private var urgent = false
    private var soon = false
    private var timer: Task<Void, Never>?
    private var timerAt: Date?
    private var inflight: Task<Bool, Never>?
    private var inflightID: UInt64 = 0
    private var sent = 0, dropped = 0, requests = 0
    private var lastSuccessAt: Date?
    private var counted = true

    /// - Parameters:
    ///   - appVersion: human version (e.g. CFBundleShortVersionString); with `appBuild` it becomes
    ///     `service.version = "<version>+<build>"`. Without it, the configuration's build SHA is used.
    ///   - commonAttributes: added to every log and span, e.g. `app.telemetry.schema_version`.
    ///   - observeAppLifecycle: on iOS, flush when the app enters the background or terminates.
    public init(client access: any TelemetryAccess, configuration: Configuration, mode: Mode = .continuous,
                appVersion: String? = nil, appBuild: String? = nil, environment: String? = nil,
                commonAttributes: TelemetryAttributes = [:], sessionID: String = FramebriarSession.id,
                transport: any HTTPTransport = URLSessionTransport(), observeAppLifecycle: Bool = true,
                now: @escaping @Sendable () -> Date = { Date() },
                sleep: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64(max(0, $0) * 1e9)) },
                random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) }) throws {
        let token = "^[A-Za-z0-9._-]{1,32}$"
        guard matches(sessionID, "^[A-Za-z0-9_-]{1,64}$"), appVersion.map({ matches($0, token) }) ?? true,
              appBuild.map({ matches($0, token) }) ?? true, environment.map({ matches($0, "^[a-z0-9-]{1,32}$") }) ?? true else { throw FramebriarError.invalidConfiguration }
        self.access = access; self.transport = transport; self.now = now; self.sleep = sleep; self.random = random
        self.sessionID = sessionID; self.mode = mode
        let version = appVersion.map { v in appBuild.map { "\(v)+\($0)" } ?? v } ?? configuration.buildSHA
        serviceVersion = version.flatMap { matches($0, "^[A-Za-z0-9._+-]{1,40}$") ? $0 : nil }
        base = configuration.endpoint.appendingPathComponent("v1/otlp/v1")
        common = commonAttributes
        commonKeyValues = telemetryAttributes(commonAttributes)
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "amd64"
        #endif
        var r: TelemetryAttributes = ["service.name": .string(configuration.gameID), "session.id": .string(sessionID),
            "telemetry.sdk.name": "framebriar", "telemetry.sdk.language": "swift", "telemetry.sdk.version": .string(Telemetry.sdkVersion),
            "os.type": "darwin", "host.arch": .string(arch)]
        if let serviceVersion { r["service.version"] = .string(serviceVersion) }
        if let environment { r["deployment.environment.name"] = .string(environment) }
        resource = r.keys.sorted().map { KeyValue($0, r[$0]!) }
        windowStart = now()
        observer = access.enrollmentSignal.observe { [weak self] enrolled in
            guard let self else { return }
            // Re-enrollment lifts a 403 stop; losing enrollment forgets everything immediately.
            self.lock.withLock { self.forbidden = false; if !enrolled { self.clearAllLocked() } }
        }
        if observeAppLifecycle { installLifecycleObservers() }
        Telemetry.liveInstances.withLock { $0 += 1 }
    }
    deinit {
        if counted { Telemetry.liveInstances.withLock { $0 -= 1 } }
        if let observer { access.enrollmentSignal.removeObserver(observer) }
        for token in lifecycle { NotificationCenter.default.removeObserver(token) }
        timer?.cancel(); inflight?.cancel()
    }

    /// True while recording: enrolled, not disposed and not stopped by a 403.
    public var isEnabled: Bool { lock.withLock { enabledLocked() } }
    /// Whether the client is enrolled now, even if this instance was disposed or stopped by a 403.
    public var isEnrolled: Bool { access.enrollmentSignal.isEnrolled(at: now()) }
    private func enabledLocked() -> Bool {
        guard !disposed, !forbidden else { return false }
        // Clock expiry has no enrollment-change callback. Forget records on first observation.
        guard access.enrollmentSignal.isEnrolled(at: now()) else {
            if !queue.isEmpty || seriesTotal > 0 || !logRing.isEmpty || !spanRing.isEmpty || lastToken != nil {
                clearAllLocked()
            }
            return false
        }
        return true
    }

    private func resolvedAttributes(_ attributes: TelemetryAttributes) -> [KeyValue] {
        if common.isEmpty { return telemetryAttributes(attributes) }
        if attributes.isEmpty { return commonKeyValues }
        return telemetryAttributes(common.merging(attributes) { $1 })
    }

    // MARK: traces

    /// Starts a span. Parent defaults to the span active in `withSpan`; pass `parent: nil` explicitly via `root: true`.
    public func startSpan(_ name: String, attributes: TelemetryAttributes = [:], parent: TelemetrySpanContext? = nil,
                          root: Bool = false, kind: TelemetrySpanKind = .internalKind, start: Date? = nil) -> TelemetrySpan {
        guard isEnabled else { return TelemetrySpan(noop: ()) }
        // A context from a span that never recorded (or with invalid/all-zero ids) is not a parent.
        let parent = root ? nil : (parent.flatMap { $0.isValid ? $0 : nil } ?? Telemetry.activeSpan.flatMap { $0.isValid ? $0 : nil })
        let context = TelemetrySpanContext(unchecked: parent?.traceID ?? randomHex(bytes: 16), randomHex(bytes: 8))
        let startDate = start ?? now()
        let record = SpanRecord(traceId: context.traceID, spanId: context.spanID, parentSpanId: parent?.spanID,
                                name: telemetryName(name, fallback: "span"), kind: kind.rawValue, startTimeUnixNano: nanos(startDate),
                                endTimeUnixNano: "", attributes: resolvedAttributes(attributes), events: [],
                                status: SpanStatusRecord(code: 0))
        return TelemetrySpan(telemetry: self, record: record, context: context, epoch: lock.withLock { epoch }, start: startDate)
    }
    /// Runs `operation` inside a span that is the default parent for nested spans and logs in this task.
    /// A thrown error marks the span as an error with only the Swift error type recorded.
    public func withSpan<T: Sendable>(_ name: String, attributes: TelemetryAttributes = [:], kind: TelemetrySpanKind = .internalKind,
                                      operation: (TelemetrySpan) async throws -> T) async rethrows -> T {
        let span = startSpan(name, attributes: attributes, kind: kind)
        do {
            let value = try await Telemetry.$activeSpan.withValue(span.isRecording ? span.context : Telemetry.activeSpan) { try await operation(span) }
            span.end(); return value
        } catch { span.recordError(error); span.setStatus(.error); span.end(); throw error }
    }
    /// Exports a span recorded by the host (for example its incident ring), keeping its events.
    public func record(_ span: RecordedSpan) {
        let events = span.events.prefix(TelemetryLimits.events).map {
            SpanEventRecord(timeUnixNano: nanos($0.time), name: telemetryName($0.name, fallback: "event"),
                            attributes: telemetryAttributes($0.attributes, max: TelemetryLimits.eventAttributes))
        }
        let record = SpanRecord(traceId: span.context.traceID, spanId: span.context.spanID, parentSpanId: span.parentSpanID,
                                name: telemetryName(span.name, fallback: "span"), kind: span.kind.rawValue, startTimeUnixNano: nanos(span.start),
                                endTimeUnixNano: nanos(span.end), attributes: resolvedAttributes(span.attributes),
                                events: events.isEmpty ? nil : Array(events), status: SpanStatusRecord(code: span.status.code))
        lock.withLock {
            guard enabledLocked() else { return }
            // The context of a span that never recorded would export empty ids, which fails its whole batch.
            guard span.context.isValid else { dropped += 1; return }
            emitLocked(.span(record))
        }
    }
    fileprivate func finish(_ record: SpanRecord, epoch born: Int) {
        lock.withLock { if born == epoch, enabledLocked() { emitLocked(.span(record)) } }
    }
    fileprivate var clock: Date { now() }

    // MARK: logs

    /// `event` is a constant event name (`app.session.start`, `app.error`); it becomes the log body.
    public func log(_ severity: TelemetrySeverity = .info, _ event: String, _ attributes: TelemetryAttributes = [:],
                    parent: TelemetrySpanContext? = nil) {
        let parent = parent.flatMap { $0.isValid ? $0 : nil } ?? Telemetry.activeSpan.flatMap { $0.isValid ? $0 : nil }
        lock.withLock {
            guard enabledLocked() else { return }
            emitLocked(.log(logRecord(severity, event, resolvedAttributes(attributes), parent: parent)))
        }
    }
    /// `app.error` with a closed `app.error.class`. Swift errors contribute only their type name, never a message.
    public func recordError(class errorClass: String, _ error: (any Error)? = nil, attributes: TelemetryAttributes = [:], severity: TelemetrySeverity = .error) {
        var attrs = attributes; attrs["app.error.class"] = .string(errorClass)
        if let error { attrs["exception.type"] = .string(String(describing: type(of: error))) }
        log(severity, "app.error", attrs)
    }
    private func logRecord(_ severity: TelemetrySeverity, _ body: String, _ attributes: [KeyValue], parent: TelemetrySpanContext?) -> LogRecordData {
        let t = nanos(now())
        return LogRecordData(timeUnixNano: t, observedTimeUnixNano: t, severityNumber: severity.rawValue, severityText: severity.text,
                             body: LogBody(stringValue: telemetryText(body, max: TelemetryLimits.bodyChars)),
                             attributes: attributes, traceId: parent?.traceID, spanId: parent?.spanID)
    }

    // MARK: metrics (delta temporality; off in excerpt-only mode)

    public func counter(_ name: String, unit: String? = nil, description: String? = nil) -> TelemetryInstrument { instrument(.counter, name, unit, description) }
    public func gauge(_ name: String, unit: String? = nil, description: String? = nil) -> TelemetryInstrument { instrument(.gauge, name, unit, description) }
    public func histogram(_ name: String, unit: String? = nil, description: String? = nil) -> TelemetryInstrument { instrument(.histogram, name, unit, description) }
    private func instrument(_ kind: InstrumentKind, _ name: String, _ unit: String?, _ description: String?) -> TelemetryInstrument {
        guard mode == .continuous, matches(name, "^[A-Za-z][A-Za-z0-9_./-]{0,127}$") else { return TelemetryInstrument(telemetry: nil, instrument: nil, name: name) }
        return lock.withLock {
            if let existing = instruments[name] {
                return TelemetryInstrument(telemetry: existing.kind == kind ? self : nil, instrument: existing.kind == kind ? existing : nil, name: name)
            }
            guard instruments.count < TelemetryLimits.instruments else { return TelemetryInstrument(telemetry: nil, instrument: nil, name: name) }
            let created = Instrument(kind, name, unit.map { telemetryText($0, max: 63) }, description.map { telemetryText($0) })
            instruments[name] = created
            return TelemetryInstrument(telemetry: self, instrument: created, name: name)
        }
    }
    fileprivate func measure(_ inst: Instrument, _ value: Double, _ attributes: TelemetryAttributes) {
        guard value.isFinite else { return }
        lock.withLock {
            guard enabledLocked(), inst.kind != .counter || value >= 0 else { return }
            let list = attributes.isEmpty ? [] : telemetryAttributes(attributes)
            let series: Series
            if list.isEmpty {
                guard let resolved = emptySeriesLocked(for: inst) else { return }
                series = resolved
            } else {
                let key = SeriesKey(attributes: list)
                if let existing = inst.series[key] {
                    series = existing
                } else if inst.seriesCount >= TelemetryLimits.series - 1 || seriesTotal >= TelemetryLimits.totalSeries {
                    guard let overflow = overflowSeriesLocked(for: inst) else { return }
                    series = overflow
                } else {
                    if queue.isEmpty && seriesTotal == 0 { windowStart = now() }
                    let created = Series(list, histogram: inst.kind == .histogram)
                    inst.series[key] = created; seriesTotal += 1
                    pressureLocked()
                    series = created
                }
            }
            switch inst.kind {
            case .counter: series.value += value
            case .gauge: series.value = value
            case .histogram: series.histogram?.record(value)
            }
        }
    }
    private func emptySeriesLocked(for inst: Instrument) -> Series? {
        if let existing = inst.emptySeries { return existing }
        if inst.seriesCount >= TelemetryLimits.series - 1 || seriesTotal >= TelemetryLimits.totalSeries {
            return overflowSeriesLocked(for: inst)
        }
        if queue.isEmpty && seriesTotal == 0 { windowStart = now() }
        let created = Series([], histogram: inst.kind == .histogram)
        inst.emptySeries = created; seriesTotal += 1
        pressureLocked()
        return created
    }
    private func overflowSeriesLocked(for inst: Instrument) -> Series? {
        if let existing = inst.series[Self.overflowSeriesKey] { return existing }
        guard seriesTotal < TelemetryLimits.totalSeries else { dropped += 1; return nil }
        if queue.isEmpty && seriesTotal == 0 { windowStart = now() }
        let created = Series(Self.overflowAttributes, histogram: inst.kind == .histogram)
        inst.series[Self.overflowSeriesKey] = created; seriesTotal += 1
        pressureLocked()
        return created
    }
    private func collectMetricsLocked() {
        let end = now()
        guard seriesTotal > 0 else { windowStart = end; return }
        let start = nanos(windowStart), time = nanos(end)
        windowStart = end
        for (_, inst) in instruments.sorted(by: { $0.key < $1.key }) {
            let total = inst.seriesCount
            guard total > 0 else { continue }
            var all: [Series] = []
            all.reserveCapacity(total)
            if let empty = inst.emptySeries { all.append(empty) }
            all.append(contentsOf: inst.series.values)
            if all.count > 1 { all.sort { $0.sortKey < $1.sortKey } }
            for series in all {
                let point: MetricPoint
                if let h = series.histogram {
                    guard h.count > 0 else { continue }
                    point = .exponential(h.point(attributes: series.attributes, start: start, time: time))
                } else { point = .number(NumberPoint(attributes: series.attributes, startTimeUnixNano: start, timeUnixNano: time, asDouble: series.value)) }
                enqueueLocked(.metric(inst, point), entry: nil)
            }
            inst.clearSeries()
        }
        seriesTotal = 0
    }

    // MARK: feedback correlation (docs/correlation.md)

    /// Call after `Client.enqueue` commits the report. Emits the `feedback.submitted` marker (with the
    /// incident trace when known), sends the consented diagnostics excerpt and flushes now.
    @discardableResult
    public func feedbackSubmitted(reportID: UUID, trace: FeedbackIncident.Trace? = nil, includeDiagnostics: Bool = true) async -> Bool {
        let id = reportID.uuidString.lowercased()
        let ok: Bool = lock.withLock {
            guard enabledLocked() else { return false }
            if includeDiagnostics {
                pruneLocked()
                var picked: [Entry] = []
                var ids = Set<ObjectIdentifier>()
                forEachRingEntryLocked { entry in
                    if entry.state == .local || entry.state == .queued {
                        picked.append(entry)
                        if entry.state == .queued { ids.insert(ObjectIdentifier(entry)) }
                    }
                }
                // A still-queued original is replaced by its tagged copy, so nothing goes out twice.
                if !ids.isEmpty {
                    queue.removeAll { item in
                        guard let e = item.entry, ids.contains(ObjectIdentifier(e)) else { return false }
                        queuedBytes -= item.size; return true
                    }
                }
                for entry in picked { enqueueLocked(tag(entry.payload, id), entry: entry) }
            }
            // A decoded `Trace` skips its validating initializer, so check again before it reaches the wire.
            let parent = trace.flatMap { try? TelemetrySpanContext(traceID: $0.traceId, spanID: $0.spanId) }
            let marker = Payload.log(logRecord(.info, "feedback.submitted", resolvedAttributes(["feedback.report.id": .string(id)]), parent: parent))
            let entry = Entry(marker, now())
            appendRingLocked(entry)
            pruneLocked()
            enqueueLocked(marker, entry: entry)
            urgent = true
            return true
        }
        guard ok else { return false }
        await flush()
        return true
    }
    private func tag(_ payload: Payload, _ id: String) -> Payload {
        func tagInPlace(_ list: inout [KeyValue]) {
            let maxKeep = TelemetryLimits.attributes - 2
            var w = 0
            for i in 0..<list.count where w < maxKeep {
                let kv = list[i]
                if kv.key != "feedback.report.id" && kv.key != "feedback.excerpt" {
                    list[w] = kv
                    w += 1
                }
            }
            if w < list.count { list.removeLast(list.count - w) }
            list.append(KeyValue("feedback.report.id", .string(id)))
            list.append(KeyValue("feedback.excerpt", true))
        }
        switch payload {
        case .span(var s): tagInPlace(&s.attributes); return .span(s)
        case .log(var l): tagInPlace(&l.attributes); return .log(l)
        case .metric: return payload
        }
    }
    /// Recent distinct traces (newest first) from the local ring, for a `FeedbackIncident` snapshot.
    public func recentTraces(window: TimeInterval = TelemetryLimits.ringWindow, limit: Int = 8) -> [FeedbackIncident.Trace] {
        lock.withLock {
            guard enabledLocked() else { return [] }
            let cutoff = now().addingTimeInterval(-window)
            var seen = Set<String>(), out: [FeedbackIncident.Trace] = []
            var idx = spanRing.count - 1
            while idx >= 0 && out.count < limit {
                let entry = spanRing[idx].entry
                idx -= 1
                guard entry.at >= cutoff, case .span(let s) = entry.payload, !seen.contains(s.traceId),
                      let trace = try? FeedbackIncident.Trace(traceId: s.traceId, spanId: s.spanId) else { continue }
                seen.insert(s.traceId); out.append(trace)
            }
            return out
        }
    }

    /// The ring's recent spans and logs as report diagnostics, including events already exported: the
    /// report keeps its own copy. Mapped through the allowlist; unknown attributes are dropped and counted.
    /// Sends nothing. Nil when enrollment has expired or the ring has nothing in the window.
    public func diagnosticsSnapshot(window: TimeInterval = TelemetryLimits.ringWindow) -> FeedbackDiagnostics? {
        let (records, end): ([(Date, Payload)], Date) = lock.withLock {
            guard enabledLocked() else { return ([], now()) }
            pruneLocked()
            let end = now(), cutoff = end.addingTimeInterval(-window)
            var out: [(Date, Payload)] = []
            out.reserveCapacity(logRing.count + spanRing.count)
            forEachRingEntryLocked { entry in
                if entry.at >= cutoff { out.append((entry.at, entry.payload)) }
            }
            return (out, end)
        }
        guard !records.isEmpty else { return nil }
        let entries = records.compactMap { at, payload -> FeedbackDiagnostics.Entry? in
            switch payload {
            case .log(let l):
                var attrs = diagnosticAttrs(l.attributes)
                if let trace = l.traceId { attrs["traceId"] = .string(trace) }
                if let span = l.spanId { attrs["spanId"] = .string(span) }
                let level: FeedbackDiagnostics.Level = l.severityNumber >= TelemetrySeverity.error.rawValue ? .error
                    : l.severityNumber >= TelemetrySeverity.warn.rawValue ? .warn : l.severityNumber >= TelemetrySeverity.info.rawValue ? .info : .debug
                return .init(at: at, level: level, ns: diagnosticNamespace(l.body.stringValue), event: l.body.stringValue, attrs: attrs)
            case .span(let s):
                var attrs = diagnosticAttrs(s.attributes)
                attrs["traceId"] = .string(s.traceId); attrs["spanId"] = .string(s.spanId)
                if let start = Double(s.startTimeUnixNano), let stop = Double(s.endTimeUnixNano), stop >= start {
                    attrs["durationMs"] = .number(((stop - start) / 1_000_000).rounded())
                }
                return .init(at: at, level: s.status.code == TelemetrySpanStatus.error.code ? .error : .info,
                             ns: diagnosticNamespace(s.name), event: s.name, attrs: attrs)
            case .metric: return nil
            }
        }
        return FeedbackDiagnostics(windowStart: end.addingTimeInterval(-window), windowEnd: end, entries: entries)
    }
    private func diagnosticNamespace(_ name: String) -> String {
        name.split(separator: ".", maxSplits: 1).first.flatMap { $0.count < name.count ? String($0) : nil } ?? "app"
    }
    // OTel names for allowlisted concepts; every other key reaches the allowlist as-is and is counted there.
    private static let diagnosticAttrAliases = ["http.response.status_code": "statusCode", "error.type": "failure", "app.error.class": "failure"]
    private func diagnosticAttrs(_ list: [KeyValue]) -> [String: FeedbackDiagnostics.Value] {
        var out: [String: FeedbackDiagnostics.Value] = [:]
        for item in list {
            let key = Self.diagnosticAttrAliases[item.key] ?? item.key
            switch item.value.value {
            case .int(let i): out[key] = .number(Double(i))
            case .double(let d): out[key] = .number(d)
            case .string(let s): out[key] = .string(s)
            case .bool(let b): out[key] = .string(b ? "true" : "false")
            }
        }
        return out
    }

    // MARK: queue and ring

    private func emitLocked(_ payload: Payload) {
        let bytes = size(payload)
        guard bytes <= TelemetryLimits.itemBytes else { dropped += 1; return }
        let entry = Entry(payload, now())
        appendRingLocked(entry)
        pruneLocked()
        if mode == .continuous { enqueueLocked(payload, entry: entry, size: bytes) }
    }
    private func appendRingLocked(_ entry: Entry) {
        ringSeq &+= 1
        if entry.at < ringLastAt { ringMonotonic = false } else { ringLastAt = entry.at }
        let slot = RingSlot(seq: ringSeq, entry: entry)
        if case .log = entry.payload { logRing.append(slot) } else { spanRing.append(slot) }
    }
    private func forEachRingEntryLocked(_ visit: (Entry) -> Void) {
        let lc = logRing.count, sc = spanRing.count
        var i = 0, j = 0
        while i < lc && j < sc {
            if logRing[i].seq < spanRing[j].seq {
                visit(logRing[i].entry); i += 1
            } else {
                visit(spanRing[j].entry); j += 1
            }
        }
        while i < lc { visit(logRing[i].entry); i += 1 }
        while j < sc { visit(spanRing[j].entry); j += 1 }
    }
    private func size(_ payload: Payload) -> Int {
        switch payload {
        case .span(let s):
            if let fast = fastSpanJSONBytes(s) { return fast }
            return (try? sizeEncoder.encode(s).count) ?? .max
        case .log(let l):
            if let fast = fastLogJSONBytes(l) { return fast }
            return (try? sizeEncoder.encode(l).count) ?? .max
        case .metric(_, .number(let p)):
            return (try? sizeEncoder.encode(p).count) ?? .max
        case .metric(_, .exponential(let p)):
            return (try? sizeEncoder.encode(p).count) ?? .max
        }
    }
    /// `size` is the payload's encoded size when the caller has already measured it.
    private func enqueueLocked(_ payload: Payload, entry: Entry?, size known: Int? = nil) {
        let bytes = known ?? size(payload)
        guard bytes <= TelemetryLimits.itemBytes else { dropped += 1; return }
        if case .metric(let instrument, _) = payload {
            guard bytes + instrument.framingBytes <= TelemetryLimits.itemBytes else { dropped += 1; return }
        } else if queue.isEmpty && seriesTotal == 0 { windowStart = now() }
        entry?.state = .queued
        queue.append(Item(payload: payload, size: bytes, entry: entry)); queuedBytes += bytes
        evictLocked(); pressureLocked()
    }
    private func evictLocked() {
        var evicted = 0
        while queuedBytes > TelemetryLimits.bufferBytes, evicted < queue.count {
            let old = queue[evicted]; queuedBytes -= old.size; dropped += 1; old.entry?.state = .local
            evicted += 1
        }
        if evicted > 0 { queue.removeFirst(evicted) }
    }
    private func pruneRingLocked(_ ring: inout HeadQueue<RingSlot>, limit: Int, cutoff: Date) {
        guard !ring.isEmpty else { return }
        if ringMonotonic {
            var drop = 0
            let total = ring.count
            while drop < total, (total - drop > limit || ring[drop].entry.at < cutoff) {
                drop += 1
            }
            if drop > 0 { ring.removeFirst(drop) }
        } else {
            var remaining = ring.count
            ring.removeAll { slot in
                if slot.entry.at >= cutoff && remaining <= limit { return false }
                remaining -= 1
                return true
            }
        }
    }
    private func pruneLocked() {
        let cutoff = now().addingTimeInterval(-TelemetryLimits.ringWindow)
        pruneRingLocked(&logRing, limit: TelemetryLimits.ringLogs, cutoff: cutoff)
        pruneRingLocked(&spanRing, limit: TelemetryLimits.ringSpans, cutoff: cutoff)
    }
    private func clearAllLocked() {
        epoch += 1
        inflight?.cancel(); inflight = nil
        queue.reset(); queuedBytes = 0
        logRing.reset(); spanRing.reset(); ringMonotonic = true; ringLastAt = .distantPast
        urgent = false; soon = false; lastToken = nil
        for inst in instruments.values { inst.clearSeries() }
        seriesTotal = 0; blockedUntil = .distantPast; blockedForToken = false; failures = 0; splitting = false; batchLimit = TelemetryLimits.batchBytes
        windowStart = now(); timer?.cancel(); timer = nil; timerAt = nil
    }
    private func pressureLocked() {
        armLocked(max(blockedUntil, windowStart.addingTimeInterval(TelemetryLimits.flushInterval)))
        guard now() >= blockedUntil, !soon,
              queue.count + seriesTotal >= TelemetryLimits.flushItems || queuedBytes >= TelemetryLimits.flushBytes else { return }
        soon = true
        let ticket = epoch
        Task { [weak self] in
            guard let self else { return }
            let live: Bool = self.lock.withLock {
                guard self.epoch == ticket else { return false }
                self.soon = false
                return true
            }
            if live { await self.flush() }
        }
    }
    private func armLocked(_ at: Date) {
        guard !disposed, timerAt.map({ at < $0 }) ?? true else { return }
        timer?.cancel(); timerAt = at
        let delay = at.timeIntervalSince(now()), sleep = self.sleep, ticket = epoch
        timer = Task { [weak self] in
            await sleep(delay)
            guard let self else { return }
            let live: Bool = self.lock.withLock {
                guard !Task.isCancelled, self.epoch == ticket else { return false }
                self.timer = nil; self.timerAt = nil
                return true
            }
            if live { await self.flush() }
        }
    }
    private func backoffLocked(_ seconds: TimeInterval, token: Bool = false) {
        // A record queued during the request may have armed an earlier timer. It would
        // wake inside the backoff, skip the send and leave the retry unscheduled.
        blockedUntil = now().addingTimeInterval(seconds); blockedForToken = token
        timer?.cancel(); timerAt = nil
        armLocked(blockedUntil)
    }
    private func exponentialDelay() -> TimeInterval {
        let base = min(TelemetryLimits.maxBackoff, 5 * pow(2, Double(min(failures, 7)))); failures += 1
        return min(TelemetryLimits.maxBackoff, (base * (1 + 0.2 * random())).rounded())
    }

    // MARK: export

    /// One bounded pass: at most one batch (≤248 KiB), one OTLP request per signal present.
    @discardableResult public func flush() async -> Bool { await flush(background: false) }

    /// Flush while the app is going to the background. The client is usually paused by then, so the
    /// last access token obtained in this process is reused (in memory only); a 401 keeps the batch.
    @discardableResult public func flushForBackground() async -> Bool {
        for _ in 0..<4 {
            guard await flush(background: true), lock.withLock({ !queue.isEmpty }) else { break }
        }
        return lock.withLock { queue.isEmpty }
    }

    private func flush(background: Bool) async -> Bool {
        let task: Task<Bool, Never> = lock.withLock {
            if let inflight { return inflight }
            inflightID &+= 1
            let id = inflightID
            let task = Task { [weak self] in
                let result = await self?.pass(background: background) ?? false
                self?.lock.withLock { if self?.inflightID == id { self?.inflight = nil } }
                return result
            }
            inflight = task; return task
        }
        return await task.value
    }

    private enum Signal: String, CaseIterable { case traces, logs, metrics }
    private lazy var envelopeBytes = Dictionary(uniqueKeysWithValues: Signal.allCases.map { signal in
        (signal, (try? encode(signal, []).count) ?? TelemetryLimits.batchBytes)
    })
    private func pass(background: Bool) async -> Bool {
        enum Plan { case stop(Bool), send([Item], Int, String?) }
        let plan: Plan = lock.withLock {
            guard enabledLocked() else { return .stop(false) }
            guard now() >= blockedUntil || (background && blockedForToken && lastToken != nil) else { return .stop(false) }
            collectMetricsLocked()
            timer?.cancel(); timer = nil; timerAt = nil
            guard !queue.isEmpty else { return .stop(true) }
            // The queue tracks bare records. Count each OTLP envelope and metric descriptor
            // once per batch, plus one separator per additional record in the same signal.
            var signals = Set<Signal>(), metrics = Set<String>()
            var taken = 0, bytes = 0, framing = 0
            while taken < queue.count, taken == 0 || bytes + queue[taken].size <= batchLimit {
                let item = queue[taken], signal = signal(of: item.payload)
                framing += signals.insert(signal).inserted ? envelopeBytes[signal]! : 1
                if case .metric(let inst, _) = item.payload, metrics.insert(inst.name).inserted {
                    framing += inst.framingBytes
                }
                guard bytes + item.size + framing <= TelemetryLimits.batchBytes else { break }
                bytes += item.size; taken += 1
            }
            let batch = queue.popFirst(taken); queuedBytes -= bytes
            for item in batch { item.entry?.state = .inflight }
            return .send(batch, epoch, background ? lastToken : nil)
        }
        guard case .send(let batch, let ticket, let cached) = plan else { if case .stop(let v) = plan { return v }; return false }
        var token = cached
        if token == nil { token = await access.telemetryToken(refresh: false) }
        let acquired: String? = lock.withLock {
            guard ticket == epoch else { return nil }
            if let token { lastToken = token; return token }
            requeueLocked(batch); backoffLocked(exponentialDelay(), token: true)
            return nil
        }
        guard var token = acquired else { return false }
        var traces: [Item] = [], logs: [Item] = [], metrics: [Item] = []
        for item in batch {
            switch item.payload {
            case .span: traces.append(item)
            case .log: logs.append(item)
            case .metric: metrics.append(item)
            }
        }
        var groups: [(Signal, [Item])] = []
        if !traces.isEmpty { groups.append((.traces, traces)) }
        if !logs.isEmpty { groups.append((.logs, logs)) }
        if !metrics.isEmpty { groups.append((.metrics, metrics)) }
        for (index, (signal, items)) in groups.enumerated() {
            func remainingItems() -> [Item] {
                var out: [Item] = []
                for g in groups[(index + 1)...] { out.append(contentsOf: g.1) }
                return out
            }
            let encodedBody = try? encode(signal, items)
            var reply = await post(signal, encodedBody, token, ticket)
            var refreshFailed = false
            if reply?.status == 401 {
                guard lock.withLock({ ticket == epoch }) else { return false }
                if let fresh = await access.telemetryToken(refresh: true) {
                    guard lock.withLock({
                        guard ticket == epoch else { return false }
                        lastToken = fresh
                        return true
                    }) else { return false }
                    token = fresh
                    reply = await post(signal, encodedBody, token, ticket)
                } else { refreshFailed = true }
            }
            let outcome: Bool? = lock.withLock {
                guard ticket == epoch else { return false }
                let status = reply?.status ?? 0
                switch status {
                case 200..<300:
                    sent += items.count; failures = 0; blockedForToken = false; lastSuccessAt = now(); for item in items { item.entry?.state = .sent }
                    return nil
                case 401 where refreshFailed:
                    // No fresh token (paused, offline or revoked): keep the data for the next pass.
                    requeueLocked(items + remainingItems()); backoffLocked(exponentialDelay(), token: !background); return false
                case 401:
                    reject(items); requeueLocked(remainingItems()); backoffLocked(exponentialDelay()); return false
                case 403:
                    forbidden = true; dropped += items.count + remainingItems().count; clearAllLocked(); return false
                case 413:
                    if items.count > 1 {
                        splitting = true; batchLimit = max(1, items.reduce(0) { $0 + $1.size } / 2)
                        requeueLocked(items + remainingItems()); armLocked(now())
                    } else { reject(items); requeueLocked(remainingItems()); armLocked(now()) }
                    return false
                case 429:
                    let header = Telemetry.parseRetryAfter(reply?.headers["retry-after"], now: now(), min: TelemetryLimits.minRetryAfter)
                    requeueLocked(items + remainingItems())
                    backoffLocked(header ?? TelemetryLimits.flushInterval); return false
                case 0, 408, 500...:
                    requeueLocked(items + remainingItems())
                    let header = Telemetry.parseRetryAfter(reply?.headers["retry-after"], now: now())
                    backoffLocked(min(TelemetryLimits.maxRetryAfter, max(exponentialDelay(), header ?? 0))); return false
                default:
                    reject(items); return nil // 400 and other 4xx: never retry
                }
            }
            if let outcome { return outcome }
        }
        lock.withLock {
            guard ticket == epoch else { return }
            if (urgent || splitting) && !queue.isEmpty { armLocked(now()); return }
            urgent = false; splitting = false; batchLimit = TelemetryLimits.batchBytes
            if queue.count >= TelemetryLimits.flushItems || queuedBytes >= TelemetryLimits.flushBytes { armLocked(now()) }
            else if !queue.isEmpty || seriesTotal > 0 { armLocked(max(blockedUntil, windowStart.addingTimeInterval(TelemetryLimits.flushInterval))) }
        }
        return true
    }
    private func signal(of payload: Payload) -> Signal {
        switch payload { case .span: .traces; case .log: .logs; case .metric: .metrics }
    }

    /// Seconds to wait from an RFC 9110 `Retry-After` value, clamped to `min...max`. Nil when the header
    /// is absent or is neither delta-seconds nor a GMT HTTP-date (IMF-fixdate, RFC 850 or asctime), so
    /// each caller picks its own fallback. A date in the past is `min`. Shared with `Client`.
    /// Parsed byte by byte with plain arithmetic: no formatter, calendar or regular expression.
    static func parseRetryAfter(_ raw: String?, now: Date, min lower: TimeInterval = 0,
                                max upper: TimeInterval = TelemetryLimits.maxRetryAfter) -> TimeInterval? {
        guard let raw else { return nil }
        func blank(_ byte: UInt8) -> Bool { byte == 32 || (9...13).contains(byte) }
        var text = raw.utf8[...]
        while let byte = text.first, blank(byte) { text.removeFirst() }
        while let byte = text.last, blank(byte) { text.removeLast() }
        guard let lead = text.first else { return nil }
        if (48...57).contains(lead) {
            // delta-seconds. A fraction is tolerated; a sign, an exponent or a unit is not.
            var fraction = false, digit = false
            for byte in text {
                if (48...57).contains(byte) { digit = true }
                else if byte == 46, digit, !fraction { fraction = true; digit = false }
                else { return nil }
            }
            guard digit else { return nil }
            // Too many digits for a Double is still a request to wait: the longest wait allowed.
            guard let seconds = Double(Substring(text)), seconds.isFinite, seconds < upper else { return upper }
            return Swift.max(lower, seconds)
        }
        // The longest HTTP-date is the RFC 850 form with "Wednesday": 33 bytes.
        guard text.count <= 33, let date = HTTPDateScanner.date(Array(text), now: now) else { return nil }
        let wait = date.timeIntervalSince(now)
        guard !wait.isNaN else { return nil }
        return Swift.min(upper, Swift.max(lower, wait))
    }

    private func reject(_ items: [Item]) { dropped += items.count; for item in items { item.entry?.state = .rejected } }
    private func requeueLocked(_ items: [Item]) {
        queue.prepend(items); queuedBytes += items.reduce(0) { $0 + $1.size }
        for item in items { item.entry?.state = .queued }
        evictLocked()
    }
    private func post(_ signal: Signal, _ body: Data?, _ token: String, _ ticket: Int) async -> HTTPResponse? {
        guard let body else { return HTTPResponse(status: 400, body: Data()) }
        var request = URLRequest(url: base.appendingPathComponent(signal.rawValue), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = "POST"; request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard lock.withLock({ guard ticket == epoch else { return false }; requests += 1; return true }) else { return nil }
        return try? await transport.send(request)
    }

    private struct ScopeBlock<T: Encodable>: Encodable {
        let scope: [String: String]
        let items: [T]
        let key: String
        struct Key: CodingKey { var stringValue: String; init(_ s: String) { stringValue = s }; init?(stringValue s: String) { stringValue = s }; var intValue: Int? { nil }; init?(intValue: Int) { nil } }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: Key.self)
            try c.encode(scope, forKey: Key("scope")); try c.encode(items, forKey: Key(key))
        }
    }
    private struct ResourceBlock<T: Encodable>: Encodable {
        let resource: [KeyValue]
        let scopeKey: String
        let block: T
        typealias Key = ScopeBlock<Int>.Key
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: Key.self)
            try c.encode(["attributes": resource], forKey: Key("resource")); try c.encode([block], forKey: Key(scopeKey))
        }
    }
    private struct MetricOut: Encodable {
        struct Data<P: Encodable>: Encodable { let aggregationTemporality: Int?; let isMonotonic: Bool?; let dataPoints: [P] }
        let name: String, unit: String?, description: String?
        let sum: Data<NumberPoint>?, gauge: Data<NumberPoint>?, exponentialHistogram: Data<ExponentialPoint>?
        init(_ inst: Instrument, numbers: [NumberPoint] = [], histograms: [ExponentialPoint] = []) {
            name = inst.name; unit = inst.unit; description = inst.summary
            sum = inst.kind == .counter ? .init(aggregationTemporality: 1, isMonotonic: true, dataPoints: numbers) : nil
            gauge = inst.kind == .gauge ? .init(aggregationTemporality: nil, isMonotonic: nil, dataPoints: numbers) : nil
            exponentialHistogram = inst.kind == .histogram ? .init(aggregationTemporality: 1, isMonotonic: nil, dataPoints: histograms) : nil
        }
    }
    private func encode(_ signal: Signal, _ items: [Item]) throws -> Data {
        let encoder = JSONEncoder()
        func wrap<T: Encodable>(_ resourceKey: String, _ scopeKey: String, _ itemKey: String, _ list: [T]) throws -> Data {
            try encoder.encode([resourceKey: [ResourceBlock(resource: resource, scopeKey: scopeKey, block: ScopeBlock(scope: scope, items: list, key: itemKey))]])
        }
        switch signal {
        case .traces:
            return try wrap("resourceSpans", "scopeSpans", "spans", items.compactMap { if case .span(let s) = $0.payload { s } else { nil } })
        case .logs:
            return try wrap("resourceLogs", "scopeLogs", "logRecords", items.compactMap { if case .log(let l) = $0.payload { l } else { nil } })
        case .metrics:
            var indexByName: [String: Int] = [:]
            var buckets: [(inst: Instrument, numbers: [NumberPoint], hists: [ExponentialPoint])] = []
            for item in items {
                guard case .metric(let inst, let point) = item.payload else { continue }
                let idx: Int
                if let existing = indexByName[inst.name] {
                    idx = existing
                } else {
                    idx = buckets.count
                    indexByName[inst.name] = idx
                    buckets.append((inst, [], []))
                }
                switch point {
                case .number(let p): buckets[idx].numbers.append(p)
                case .exponential(let p): buckets[idx].hists.append(p)
                }
            }
            let metrics = buckets.map { MetricOut($0.inst, numbers: $0.numbers, histograms: $0.hists) }
            return try wrap("resourceMetrics", "scopeMetrics", "metrics", metrics)
        }
    }

    // MARK: lifecycle

    public func stats() -> Stats {
        lock.withLock {
            let reason = blockedReasonLocked()
            return Stats(sent: sent, dropped: dropped, requests: requests, buffered: queue.count, bufferedBytes: queuedBytes, series: seriesTotal,
                         forbidden: forbidden, blockedUntil: blockedUntil, nextFlushAt: timerAt, ringLogs: logRing.count, ringSpans: spanRing.count,
                         blockedReason: reason, lastSuccessAt: lastSuccessAt)
        }
    }
    private func blockedReasonLocked() -> BlockedReason {
        if forbidden { return .forbidden }
        if !enabledLocked() { return .disabled }
        if blockedForToken { return .noToken }
        return now() < blockedUntil ? .backoff : .none
    }
    /// Stops recording and forgets everything buffered. Irreversible for this instance.
    public func dispose() {
        let first: Bool = lock.withLock { clearAllLocked(); disposed = true; defer { counted = false }; return counted }
        if first { Telemetry.liveInstances.withLock { $0 -= 1 } }
        if let observer { access.enrollmentSignal.removeObserver(observer) }
        for token in lifecycle { NotificationCenter.default.removeObserver(token) }
        lifecycle = []
    }

    private func installLifecycleObservers() {
        #if canImport(UIKit) && !os(watchOS)
        let center = NotificationCenter.default
        let background: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.beginBackgroundFlush() }
        }
        lifecycle = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main, using: background),
            center.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main, using: background),
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.lock.withLock { if !self.queue.isEmpty || self.seriesTotal > 0 { self.armLocked(max(self.blockedUntil, self.now())) } }
            }
        ]
        #endif
    }
    #if canImport(UIKit) && !os(watchOS)
    private final class BackgroundTask: @unchecked Sendable { var id = UIBackgroundTaskIdentifier.invalid }
    @MainActor private func beginBackgroundFlush() {
        let task = BackgroundTask()
        let end: @MainActor @Sendable () -> Void = {
            if task.id != .invalid { UIApplication.shared.endBackgroundTask(task.id); task.id = .invalid }
        }
        task.id = UIApplication.shared.beginBackgroundTask(withName: "framebriar.telemetry") { MainActor.assumeIsolated { end() } }
        Task { await self.flushForBackground(); await MainActor.run { end() } }
    }
    #endif
}

/// Process-wide count behind `Telemetry.liveInstanceCount`.
private final class LiveInstanceCount: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func withLock<T>(_ body: (inout Int) -> T) -> T { lock.withLock { body(&value) } }
}

/// A live span. All methods are thread-safe no-ops after `end()` or when telemetry is off.
public final class TelemetrySpan: @unchecked Sendable {
    private weak var telemetry: Telemetry?
    private let lock = NSLock()
    private var record: SpanRecord?
    private let epoch: Int
    private let start: Date
    public let context: TelemetrySpanContext
    public var isRecording: Bool { lock.withLock { record != nil } }

    init(noop: Void) { telemetry = nil; record = nil; epoch = 0; start = .distantPast; context = TelemetrySpanContext(unchecked: "", "") }
    fileprivate init(telemetry: Telemetry, record: SpanRecord, context: TelemetrySpanContext, epoch: Int, start: Date) {
        self.telemetry = telemetry; self.record = record; self.context = context; self.epoch = epoch; self.start = start
    }
    @discardableResult public func setAttribute(_ key: String, _ value: TelemetryValue) -> Self {
        lock.withLock { if record != nil { setAttribute_(&record!.attributes, key, value) } }; return self
    }
    @discardableResult public func addEvent(_ name: String, _ attributes: TelemetryAttributes = [:], at time: Date? = nil) -> Self {
        let at = time ?? telemetry?.clock ?? Date()
        lock.withLock {
            guard record != nil, (record!.events?.count ?? 0) < TelemetryLimits.events else { return }
            record!.events?.append(SpanEventRecord(timeUnixNano: nanos(at), name: telemetryName(name, fallback: "event"),
                                                   attributes: telemetryAttributes(attributes, max: TelemetryLimits.eventAttributes)))
        }
        return self
    }
    /// Records an `exception` event with only the Swift error type (messages may hold user content).
    @discardableResult public func recordError(_ error: any Error, _ attributes: TelemetryAttributes = [:]) -> Self {
        addEvent("exception", attributes.merging(["exception.type": .string(String(describing: type(of: error)))]) { $1 })
    }
    @discardableResult public func setStatus(_ status: TelemetrySpanStatus) -> Self {
        lock.withLock { record?.status = SpanStatusRecord(code: status.code) }; return self
    }
    public func end(at time: Date? = nil) {
        let finished: SpanRecord? = lock.withLock {
            guard var r = record else { return nil }
            record = nil
            r.endTimeUnixNano = nanos(max(time ?? telemetry?.clock ?? Date(), start))
            if r.events?.isEmpty == true { r.events = nil }
            return r
        }
        if let finished { telemetry?.finish(finished, epoch: epoch) }
    }
}
private func setAttribute_(_ list: inout [KeyValue], _ key: String, _ value: TelemetryValue) { setAttribute(&list, key, value) }

/// Counter (`add`, monotonic delta sum), gauge or exponential histogram (`record`). No-op when telemetry is off.
public struct TelemetryInstrument: Sendable {
    let telemetry: Telemetry?
    fileprivate let instrument: Telemetry.Instrument?
    let name: String
    public func add(_ value: Double, _ attributes: TelemetryAttributes = [:]) {
        if let instrument { telemetry?.measure(instrument, value, attributes) }
    }
    public func record(_ value: Double, _ attributes: TelemetryAttributes = [:]) {
        if let instrument { telemetry?.measure(instrument, value, attributes) }
    }
}

/// Exact Foundation `JSONEncoder` UTF-8 byte-length helpers (no `.withoutEscapingSlashes`).
@inline(__always)
func jsonEncodedStringBytes(_ s: String) -> Int {
    var total = 2 // opening and closing '"'
    for b in s.utf8 {
        if b >= 32 {
            if b == 34 || b == 47 || b == 92 { total += 2 } else { total += 1 }
        } else if b == 8 || b == 9 || b == 10 || b == 12 || b == 13 {
            total += 2
        } else {
            total += 6 // \u00XX
        }
    }
    return total
}

private func fastKeyValuesJSONBytes(_ list: [KeyValue]) -> Int? {
    guard !list.isEmpty else { return 2 }
    var total = list.count + 1 // '[' + ']' + (count - 1) commas
    for kv in list {
        // {"key":<K>,"value":<V>} -> 17 bytes fixed
        total += 17 + jsonEncodedStringBytes(kv.key)
        switch kv.value.value {
        case .string(let s):
            // {"stringValue":<S>} -> 16 bytes fixed
            total += 16 + jsonEncodedStringBytes(s)
        case .int(let i):
            // {"intValue":"<i>"} -> 15 bytes fixed
            total += 15 + int64DecimalDigits(Int64(i))
        case .bool(let b):
            // {"boolValue":true} = 18, {"boolValue":false} = 19
            total += b ? 18 : 19
        case .double:
            return nil
        }
    }
    return total
}

func fastLogJSONBytes(_ l: LogRecordData) -> Int? {
    guard let attrsBytes = fastKeyValuesJSONBytes(l.attributes) else { return nil }
    var total = 113
        + jsonEncodedStringBytes(l.timeUnixNano)
        + jsonEncodedStringBytes(l.observedTimeUnixNano)
        + int64DecimalDigits(Int64(l.severityNumber))
        + jsonEncodedStringBytes(l.severityText)
        + jsonEncodedStringBytes(l.body.stringValue)
        + attrsBytes
    if let traceId = l.traceId { total += 11 + jsonEncodedStringBytes(traceId) }
    if let spanId = l.spanId { total += 10 + jsonEncodedStringBytes(spanId) }
    return total
}

func fastSpanJSONBytes(_ s: SpanRecord) -> Int? {
    guard let attrsBytes = fastKeyValuesJSONBytes(s.attributes) else { return nil }
    var total = 102
        + jsonEncodedStringBytes(s.traceId)
        + jsonEncodedStringBytes(s.spanId)
        + jsonEncodedStringBytes(s.name)
        + int64DecimalDigits(Int64(s.kind))
        + jsonEncodedStringBytes(s.startTimeUnixNano)
        + jsonEncodedStringBytes(s.endTimeUnixNano)
        + attrsBytes
        + 9 + int64DecimalDigits(Int64(s.status.code))
    if let msg = s.status.message { total += 11 + jsonEncodedStringBytes(msg) }
    if let parent = s.parentSpanId { total += 16 + jsonEncodedStringBytes(parent) }
    if let events = s.events {
        total += 10 // ,"events":
        if events.isEmpty {
            total += 2
        } else {
            total += events.count + 1
            for ev in events {
                guard let evAttrs = fastKeyValuesJSONBytes(ev.attributes) else { return nil }
                total += 39 + jsonEncodedStringBytes(ev.timeUnixNano) + jsonEncodedStringBytes(ev.name) + evAttrs
            }
        }
    }
    return total
}

extension TelemetrySpanStatus { var code: Int { switch self { case .unset: 0; case .ok: 1; case .error: 2 } } }

/// RFC 9110 §5.6.7 HTTP-date in its three forms, GMT only and case-sensitive. The weekday has to be a
/// weekday name but isn't checked against the date; the date itself has to exist.
private struct HTTPDateScanner {
    private static let shortDays: [StaticString] = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
    private static let longDays: [StaticString] = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]
    private static let months: [StaticString] = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

    private let bytes: [UInt8]
    private var index = 0
    private var atEnd: Bool { index == bytes.count }

    private mutating func skip(_ literal: StaticString) -> Bool {
        let matched = literal.withUTF8Buffer { expected in
            bytes.count - index >= expected.count && bytes[index..<index + expected.count].elementsEqual(expected)
        }
        if matched { index += literal.utf8CodeUnitCount }
        return matched
    }
    /// Index of the first name found here, consuming it.
    private mutating func oneOf(_ names: [StaticString]) -> Int? {
        for (position, name) in names.enumerated() where skip(name) { return position }
        return nil
    }
    /// Exactly `digits` ASCII digits.
    private mutating func number(_ digits: Int) -> Int? {
        guard bytes.count - index >= digits else { return nil }
        var value = 0
        for byte in bytes[index..<index + digits] {
            guard (48...57).contains(byte) else { return nil }
            value = value * 10 + Int(byte - 48)
        }
        index += digits
        return value
    }
    /// `HH:MM:SS` as seconds into the day. No leap second, as before.
    private mutating func time() -> Int? {
        guard let hour = number(2), skip(":"), let minute = number(2), skip(":"), let second = number(2),
              hour <= 23, minute <= 59, second <= 59 else { return nil }
        return hour * 3600 + minute * 60 + second
    }

    static func date(_ bytes: [UInt8], now: Date) -> Date? {
        var s = HTTPDateScanner(bytes: bytes)
        let year: Int, month: Int, day: Int, seconds: Int
        if s.oneOf(longDays) != nil {
            // RFC 850: Sunday, 06-Nov-94 08:49:37 GMT
            guard s.skip(", "), let d = s.number(2), s.skip("-"), let m = s.oneOf(months), s.skip("-"), let yy = s.number(2),
                  s.skip(" "), let t = s.time(), s.skip(" GMT"), s.atEnd, let today = civilDate(now) else { return nil }
            // RFC 850's 50-year cutoff is an instant, including month, day and time.
            var y = (today.year / 100) * 100 + yy
            if today.year - y > 50 { y += 100 }
            if y - today.year > 50 || (y - today.year == 50 && (m + 1, d, t) > (today.month, today.day, today.seconds)) {
                y -= 100
            }
            year = y; month = m + 1; day = d; seconds = t
        } else if s.oneOf(shortDays) != nil {
            if s.skip(", ") {
                // IMF-fixdate: Sun, 06 Nov 1994 08:49:37 GMT
                guard let d = s.number(2), s.skip(" "), let m = s.oneOf(months), s.skip(" "), let y = s.number(4),
                      s.skip(" "), let t = s.time(), s.skip(" GMT"), s.atEnd else { return nil }
                year = y; month = m + 1; day = d; seconds = t
            } else {
                // asctime: Sun Nov  6 08:49:37 1994 (a one-digit day is padded with a space)
                guard s.skip(" "), let m = s.oneOf(months), s.skip(" "), let d = s.skip(" ") ? s.number(1) : s.number(2),
                      s.skip(" "), let t = s.time(), s.skip(" "), let y = s.number(4), s.atEnd else { return nil }
                year = y; month = m + 1; day = d; seconds = t
            }
        } else { return nil }
        guard day >= 1, day <= daysInGregorianMonth(year: year, month: month) else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(daysFromCivil(year: year, month: month, day: day) * 86_400 + Int64(seconds)))
    }

    /// UTC components, or nil for a clock too far out to mean anything.
    private static func civilDate(_ date: Date) -> (year: Int, month: Int, day: Int, seconds: Int)? {
        let seconds = date.timeIntervalSince1970
        guard seconds.isFinite, abs(seconds) < 1e12 else { return nil }
        let days = Int64((seconds / 86_400).rounded(.down))
        let (year, month, day) = civilFromDays(days)
        let time = Int(Int64(seconds.rounded(.down)) - days * 86_400)
        return (year, month, day, time)
    }
}
