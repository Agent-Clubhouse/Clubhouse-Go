import Foundation

/// `report.diagnostics` v1: a bounded excerpt of recent app events, captured once when the composer
/// opens and stored with the queued report, so retries and relaunches send the same bytes.
/// Holds only closed-vocabulary tokens and numbers. There is no free-text field by design.
public struct FeedbackDiagnostics: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable { case attached, none, left_out, unavailable }
    public enum Level: String, Codable, Sendable { case debug, info, warn, error }

    public enum Limits {
        public static let totalBytes = 64 * 1024
        public static let entries = 500
        public static let stringBytes = 4 * 1024
        public static let attrsPerEntry = 32
        /// Room kept for everything outside `entries` when trimming to `totalBytes`.
        static let envelopeBytes = 512
    }
    public enum Reason {
        public static let empty = "empty", noProvider = "no-provider"
        public static let providerFailed = "provider-failed", invalid = "invalid"
    }

    public enum Value: Codable, Sendable, Equatable, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral, ExpressibleByStringLiteral {
        case number(Double), string(String)
        public init(integerLiteral value: Int) { self = .number(Double(value)) }
        public init(floatLiteral value: Double) { self = .number(value) }
        public init(stringLiteral value: String) { self = .string(value) }
        public init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let number = try? c.decode(Double.self) { self = .number(number) } else { self = .string(try c.decode(String.self)) }
        }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            switch self {
            case .string(let s): try c.encode(s)
            // Whole numbers are written without a fraction, so `bytes` matches the server's JSON.stringify.
            case .number(let n): if n == n.rounded(), abs(n) <= maxSafeInteger { try c.encode(Int64(n)) } else { try c.encode(n) }
            }
        }
    }

    public struct Entry: Codable, Sendable, Equatable {
        public let at: String
        public let level: Level
        public let ns: String
        public let event: String
        public let attrs: [String: Value]?
        public init(at: Date, level: Level, ns: String, event: String, attrs: [String: Value] = [:]) {
            self.at = isoMillis(at); self.level = level; self.ns = ns; self.event = event
            self.attrs = attrs.isEmpty ? nil : attrs
        }
        init(at: String, level: Level, ns: String, event: String, attrs: [String: Value]?) {
            self.at = at; self.level = level; self.ns = ns; self.event = event; self.attrs = attrs
        }
    }

    /// Feedback-client state when the composer opened. `lastResult` is `ok`, `none` (no attempt in this
    /// process) or a `failure` value. Absent when the user left diagnostics out.
    public struct Delivery: Codable, Sendable, Equatable {
        public let queued: Int
        public let lastResult: String
        public init(queued: Int, lastResult: String) { self.queued = queued; self.lastResult = lastResult }
    }

    public let v: Int
    public let state: State
    public let reason: String?
    public let windowStart: String
    public let windowEnd: String
    public let lines: Int
    public let bytes: Int
    public let dropped: Int
    public let droppedAttrs: Int
    public let entries: [Entry]
    public private(set) var delivery: Delivery?
    /// SDK-stamped client state. Ignored for `left_out`, which carries none.
    public mutating func setDelivery(_ value: Delivery?) { delivery = state == .left_out ? nil : value }

    /// For a `diagnosticsProvider`: entries go through the allowlist and are trimmed oldest-first to the
    /// limits. Empty entries give `none`/`empty`; entries that are all unusable give `unavailable`/`invalid`.
    public init(windowStart: Date, windowEnd: Date, entries: [Entry], dropped: Int = 0, droppedAttrs: Int = 0) {
        self = FeedbackDiagnostics(state: entries.isEmpty ? .none : .attached, reason: entries.isEmpty ? Reason.empty : nil,
                                   windowStart: isoMillis(windowStart), windowEnd: isoMillis(windowEnd),
                                   dropped: dropped, droppedAttrs: droppedAttrs, entries: entries, bytes: 0).normalized(at: windowEnd)
    }
    public static func none(reason: String = Reason.empty, at: Date = Date()) -> FeedbackDiagnostics {
        FeedbackDiagnostics(state: .none, reason: closed(reason, [Reason.empty, Reason.noProvider], else: Reason.empty), at: at)
    }
    public static func unavailable(reason: String = Reason.providerFailed, at: Date = Date()) -> FeedbackDiagnostics {
        FeedbackDiagnostics(state: .unavailable, reason: closed(reason, [Reason.providerFailed, Reason.invalid], else: Reason.providerFailed), at: at)
    }
    /// The user turned the switch off. No entries, counts or delivery state.
    public static func leftOut(at: Date = Date()) -> FeedbackDiagnostics { FeedbackDiagnostics(state: .left_out, reason: nil, at: at) }

    private init(state: State, reason: String?, at: Date) {
        // A malformed provider clock must not invalidate the fallback record.
        let raw = isoMillis(at)
        let instant = timestamp(raw) == nil ? "1970-01-01T00:00:00.000Z" : raw
        self.init(state: state, reason: reason, windowStart: instant, windowEnd: instant, dropped: 0, droppedAttrs: 0, entries: [], bytes: 0)
    }
    init(state: State, reason: String?, windowStart: String, windowEnd: String, dropped: Int, droppedAttrs: Int, entries: [Entry]) {
        self.init(state: state, reason: reason, windowStart: windowStart, windowEnd: windowEnd,
                  dropped: dropped, droppedAttrs: droppedAttrs, entries: entries, bytes: Self.entriesBytes(entries))
    }
    private init(state: State, reason: String?, windowStart: String, windowEnd: String, dropped: Int, droppedAttrs: Int, entries: [Entry], bytes: Int) {
        v = 1; self.state = state; self.reason = reason
        self.windowStart = windowStart; self.windowEnd = windowEnd
        self.dropped = dropped; self.droppedAttrs = droppedAttrs; self.entries = entries
        lines = entries.count; self.bytes = bytes; delivery = nil
    }

    // The service accepts only non-negative JSON safe integers. Cap provider counts
    // before accounting for ignored entries or attributes, then saturate the result.
    private static let counts = 0...Int(maxSafeInteger)

    /// Whatever a provider returned, in contract form. Never throws: unusable input becomes `unavailable`.
    public func normalized(at now: Date) -> FeedbackDiagnostics {
        guard v == 1, let start = timestamp(windowStart), let end = timestamp(windowEnd), start <= end else { return .unavailable(reason: Reason.invalid, at: now) }
        let limit = Self.counts.upperBound
        let priorDropped = min(limit, max(0, dropped)), priorDroppedAttrs = min(limit, max(0, droppedAttrs))
        var result: FeedbackDiagnostics
        switch state {
        case .left_out:
            return FeedbackDiagnostics(state: .left_out, reason: nil, windowStart: windowStart, windowEnd: windowEnd, dropped: 0, droppedAttrs: 0, entries: [], bytes: 0)
        case .none:
            result = FeedbackDiagnostics(state: .none, reason: Self.closed(reason ?? "", [Reason.empty, Reason.noProvider], else: Reason.empty),
                                         windowStart: windowStart, windowEnd: windowEnd, dropped: priorDropped, droppedAttrs: priorDroppedAttrs, entries: [], bytes: 0)
        case .unavailable:
            result = FeedbackDiagnostics(state: .unavailable, reason: Self.closed(reason ?? "", [Reason.providerFailed, Reason.invalid], else: Reason.providerFailed),
                                         windowStart: windowStart, windowEnd: windowEnd, dropped: priorDropped, droppedAttrs: priorDroppedAttrs, entries: [], bytes: 0)
        case .attached:
            var droppedAttrs = priorDroppedAttrs
            var scrubber = TokenScrubber()
            var kept = entries.compactMap { Self.sanitized($0, droppedAttrs: &droppedAttrs, scrubber: &scrubber) }
            droppedAttrs = min(limit, droppedAttrs)
            var dropped = min(limit, priorDropped + (entries.count - kept.count))
            if kept.isEmpty {
                result = FeedbackDiagnostics(state: .unavailable, reason: Reason.invalid, windowStart: windowStart, windowEnd: windowEnd,
                                             dropped: dropped, droppedAttrs: droppedAttrs, entries: [], bytes: 0)
                break
            }
            // Sort by canonical 24-byte ASCII timestamp; skip sort when already in order.
            var sorted = true
            if kept.count > 1 {
                for i in 1..<kept.count {
                    if kept[i].at.utf8.lexicographicallyPrecedes(kept[i - 1].at.utf8) {
                        sorted = false
                        break
                    }
                }
                if !sorted {
                    kept.sort { $0.at.utf8.lexicographicallyPrecedes($1.at.utf8) }
                }
            }
            // Measure retained suffix backwards from newest so we stop at 64 KiB / Limits.entries
            // in one pass without a 500-Int scratch array or encoding entries that will be evicted.
            var cut = kept.count
            var total = 1
            var fallbackEncoder: JSONEncoder? = nil
            while cut > 0, kept.count - cut < Limits.entries {
                let entry = kept[cut - 1]
                let entrySize = Self.fastEntryBytes(entry, alreadySanitized: true, encoder: &fallbackEncoder)
                    ?? Self.encodedSize(entry, encoder: &fallbackEncoder) ?? 0
                if total + entrySize + 1 + Limits.envelopeBytes > Limits.totalBytes { break }
                total += entrySize + 1
                cut -= 1
            }
            if cut > 0 {
                kept.removeFirst(cut)
                dropped = min(limit, dropped + cut)
            }
            let keptBytes = kept.isEmpty ? 0 : total
            result = FeedbackDiagnostics(state: kept.isEmpty ? .unavailable : .attached, reason: kept.isEmpty ? Reason.invalid : nil,
                                         windowStart: windowStart, windowEnd: windowEnd, dropped: dropped, droppedAttrs: droppedAttrs, entries: kept, bytes: keptBytes)
        }
        if let delivery, Self.counts.contains(delivery.queued) {
            result.setDelivery(Delivery(queued: delivery.queued, lastResult: FeedbackDiagnosticsAttrs.deliveryResults.contains(delivery.lastResult) ? delivery.lastResult : "unknown"))
        }
        return result
    }

    /// Checks a stored or caller-built value against the contract, including the 64 KiB limit.
    public func validate() throws {
        guard v == 1, let start = timestamp(windowStart), let end = timestamp(windowEnd), start <= end,
              lines == entries.count, entries.count <= Limits.entries, bytes == Self.entriesBytes(entries),
              Self.counts.contains(dropped), Self.counts.contains(droppedAttrs),
              (state == .attached) == !entries.isEmpty,
              validReason,
              delivery.map({ Self.counts.contains($0.queued) && FeedbackDiagnosticsAttrs.deliveryResults.contains($0.lastResult) && state != .left_out }) ?? true,
              state != .left_out || (dropped == 0 && droppedAttrs == 0) else { throw FramebriarError.invalidInput }
        var scrubber = TokenScrubber()
        for entry in entries {
            guard Self.isValidEntry(entry, scrubber: &scrubber) else { throw FramebriarError.invalidInput }
        }
        // Worst-case JSON envelope outside `entries` is <= 356 bytes (< envelopeBytes = 512).
        // Only encode the whole struct when near the 64 KiB boundary.
        if bytes + Limits.envelopeBytes > Limits.totalBytes {
            guard try JSONEncoder().encode(self).count <= Limits.totalBytes else { throw FramebriarError.invalidInput }
        }
    }

    /// For loading a stored queue only, never a fresh write: `ns`, `event` and scrubbed attributes saved
    /// before a redaction rule existed become `redacted`, and `bytes` is counted again. A malformed token
    /// is left alone, and a value with another version, wrong counts or over a limit is returned as it is,
    /// so `validate` still rejects them. Every other field is unchanged.
    func reredacted() -> FeedbackDiagnostics {
        var scrubber = TokenScrubber()
        let clean = entries.map { entry in
            var attrs = entry.attrs
            for (key, value) in entry.attrs ?? [:] where FeedbackDiagnosticsAttrs.scrubbed.contains(key) {
                if let next = FeedbackDiagnosticsAttrs.normalize(key, value, scrubber: &scrubber) { attrs?[key] = next }
            }
            return Entry(at: entry.at, level: entry.level, ns: scrubber.scrub(entry.ns) ?? entry.ns,
                         event: scrubber.scrub(entry.event) ?? entry.event, attrs: attrs)
        }
        // Checked on the stored value: recounting would hide a wrong `bytes`, and shorter tokens an oversize.
        guard clean != entries, v == 1, lines == entries.count, entries.count <= Limits.entries, bytes == Self.entriesBytes(entries),
              let size = try? JSONEncoder().encode(self).count, size <= Limits.totalBytes else { return self }
        var result = FeedbackDiagnostics(state: state, reason: reason, windowStart: windowStart, windowEnd: windowEnd,
                                         dropped: dropped, droppedAttrs: droppedAttrs, entries: clean)
        // Not `setDelivery`: `validate` has to see a stored value that shouldn't have one.
        result.delivery = delivery
        return result
    }

    private var validReason: Bool {
        switch state {
        case .attached, .left_out: reason == nil
        case .none: reason == Reason.empty || reason == Reason.noProvider
        case .unavailable: reason == Reason.providerFailed || reason == Reason.invalid
        }
    }

    private static func closed(_ value: String, _ allowed: Set<String>, else fallback: String) -> String { allowed.contains(value) ? value : fallback }

    @inline(__always)
    private static func isPlainJSONASCII(_ s: String) -> Bool {
        for b in s.utf8 {
            if b < 32 || b == 34 || b == 47 || b == 92 { return false }
        }
        return true
    }

    private static func encodedSize<T: Encodable>(_ value: T, encoder: inout JSONEncoder?) -> Int? {
        if encoder == nil { encoder = JSONEncoder() }
        return try? encoder?.encode(value).count
    }

    /// Exact UTF-8 length when strings need no JSON escaping. Ask Foundation for the spelling
    /// of fractional values without re-encoding the whole entry or all its neighbors.
    private static func fastEntryBytes(_ entry: Entry, alreadySanitized: Bool = false, encoder: inout JSONEncoder?) -> Int? {
        if !alreadySanitized {
            guard isPlainJSONASCII(entry.at), isPlainJSONASCII(entry.ns), isPlainJSONASCII(entry.event) else { return nil }
        }
        // {"at":"","level":"","ns":"","event":""} = 39 bytes fixed
        var total = 39 + entry.at.utf8.count + entry.level.rawValue.utf8.count + entry.ns.utf8.count + entry.event.utf8.count
        if let attrs = entry.attrs {
            // ,"attrs":{} = 11 bytes fixed
            total += 11
            if !attrs.isEmpty {
                total += attrs.count - 1 // commas between pairs
                for (key, value) in attrs {
                    if !alreadySanitized { guard isPlainJSONASCII(key) else { return nil } }
                    total += 3 + key.utf8.count // "<key>":
                    switch value {
                    case .string(let s):
                        if !alreadySanitized { guard isPlainJSONASCII(s) else { return nil } }
                        total += 2 + s.utf8.count // "<s>"
                    case .number(let n):
                        guard n.isFinite, abs(n) <= maxSafeInteger else { return nil }
                        if n == n.rounded() { total += int64DecimalDigits(Int64(n)) }
                        else if let size = encodedSize(n, encoder: &encoder) { total += size }
                        else { return nil }
                    }
                }
            }
        }
        return total
    }

    /// UTF-8 length of `JSON.stringify(entries)`, the way the server recomputes it.
    private static func entriesBytes(_ entries: [Entry]) -> Int {
        guard !entries.isEmpty else { return 0 }
        var total = entries.count + 1 // '[' + ']' + (count - 1) commas
        var encoder: JSONEncoder?
        for entry in entries {
            guard let size = fastEntryBytes(entry, encoder: &encoder) else {
                return encodedSize(entries, encoder: &encoder) ?? 0
            }
            total += size
        }
        return total
    }

    private static func isValidEntry(_ entry: Entry, scrubber: inout TokenScrubber) -> Bool {
        guard timestamp(entry.at) != nil,
              scrubber.scrub(entry.ns) == entry.ns,
              scrubber.scrub(entry.event) == entry.event else { return false }
        guard let rawAttrs = entry.attrs else { return true }
        guard !rawAttrs.isEmpty else { return false }
        for (key, value) in rawAttrs {
            guard FeedbackDiagnosticsAttrs.normalize(key, value, scrubber: &scrubber) == value else { return false }
        }
        return true
    }

    private static func sanitized(_ entry: Entry, droppedAttrs: inout Int, scrubber: inout TokenScrubber) -> Entry? {
        guard timestamp(entry.at) != nil, let ns = scrubber.scrub(entry.ns), let event = scrubber.scrub(entry.event) else { return nil }
        guard let rawAttrs = entry.attrs, !rawAttrs.isEmpty else {
            return Entry(at: entry.at, level: entry.level, ns: ns, event: event, attrs: nil)
        }
        var attrs: [String: Value] = [:]
        attrs.reserveCapacity(rawAttrs.count)
        for (key, value) in rawAttrs {
            if let clean = FeedbackDiagnosticsAttrs.normalize(key, value, scrubber: &scrubber) { attrs[key] = clean } else { droppedAttrs += 1 }
        }
        return Entry(at: entry.at, level: entry.level, ns: ns, event: event, attrs: attrs.isEmpty ? nil : attrs)
    }
}

/// A valid token unchanged, one `redact` would rewrite as `redacted` (as the server does), a malformed
/// one nil. Names repeat heavily across entries, so each distinct token runs the patterns only once.
struct TokenScrubber {
    private var seen: [String: String] = [:]
    mutating func scrub(_ value: String) -> String? {
        guard isToken(value) else { return nil }
        if let known = seen[value] { return known }
        let clean = redact(value) == value ? value : "redacted"
        seen[value] = clean
        return clean
    }
}

/// The frozen v1 attribute allowlist. Unknown keys and out-of-contract values are dropped and counted;
/// an unknown `failure` becomes `unknown`.
enum FeedbackDiagnosticsAttrs {
    static let numbers: Set<String> = ["attempt", "backoffMs", "snapshotBytes", "webSocketMessageLimitBytes", "transportFrameLimitBytes",
                                              "durationMs", "count", "bytes", "responseBytes", "requestBytes", "connectMs", "tlsMs", "firstByteMs"]
    static let links: Set<String> = ["mtls", "bearer", "unknown"]
    /// The attributes whose text goes through `TokenScrubber`. The rest are numbers, IDs or closed vocabularies.
    static let scrubbed: Set<String> = ["fromState", "toState", "reason", "provider", "driver", "operation"]
    static let failures: Set<String> = ["timeout", "tls", "dns", "refused", "closed", "oversize", "overflow", "busy", "storage",
                                               "auth", "protocol", "cancelled", "server", "offline", "unknown"]

    static func normalize(_ key: String, _ value: FeedbackDiagnostics.Value, scrubber: inout TokenScrubber) -> FeedbackDiagnostics.Value? {
        switch key {
        case "attempt", "backoffMs", "snapshotBytes", "webSocketMessageLimitBytes", "transportFrameLimitBytes",
             "durationMs", "count", "bytes", "responseBytes", "requestBytes", "connectMs", "tlsMs", "firstByteMs":
            guard case .number(let n) = value, n.isFinite, n >= 0, n <= maxSafeInteger else { return nil }
            return value
        case "statusCode": return integer(value, in: 100...599)
        case "exitCode": return integer(value, in: 0...255)
        case "closeCode": return integer(value, in: 1000...4999)
        case "failure":
            if case .string(let s) = value, failures.contains(s) { return value }
            return .string("unknown")
        case "link":
            if case .string(let s) = value, links.contains(s) { return value }
            return .string("unknown")
        case "fromState", "toState", "reason", "provider", "driver":
            guard case .string(let s) = value, isShortToken(s), let clean = scrubber.scrub(s) else { return nil }
            return .string(clean)
        case "peerRef", "agentRef":
            // Exact: unlike the IDs below, these aren't lowercased for the caller.
            guard case .string(let s) = value, isHex(s.utf8, 16) else { return nil }
            return value
        case "operation":
            guard case .string(let s) = value, let clean = scrubber.scrub(s) else { return nil }
            return .string(clean)
        case "connectionId", "attemptId": return normalizeUUID(value)
        case "traceId": return normalizeHex32OrUUID(value)
        case "spanId": return normalizeHex16(value)
        default: return nil
        }
    }
    static let deliveryResults: Set<String> = failures.union(["ok", "none"])
    private static func integer(_ value: FeedbackDiagnostics.Value, in range: ClosedRange<Double>) -> FeedbackDiagnostics.Value? {
        guard case .number(let n) = value, n == n.rounded(), range.contains(n) else { return nil }
        return value
    }
    private static func normalizeHex(_ value: FeedbackDiagnostics.Value, count: Int, uuidHyphens: Bool = false) -> FeedbackDiagnostics.Value? {
        guard case .string(let s) = value else { return nil }
        let utf8 = s.utf8
        guard utf8.count == count else { return nil }
        var hasUpper = false
        var i = 0
        for b in utf8 {
            if uuidHyphens && (i == 8 || i == 13 || i == 18 || i == 23) {
                if b != 45 { return nil }
            } else if (b >= 48 && b <= 57) || (b >= 97 && b <= 102) {
                // valid lower hex
            } else if b >= 65 && b <= 70 {
                hasUpper = true
            } else {
                return nil
            }
            i += 1
        }
        if !hasUpper { return value }
        return .string(String(unsafeUninitializedCapacity: count) { buf in
            var idx = 0
            for b in utf8 {
                buf[idx] = (b >= 65 && b <= 70) ? (b | 32) : b
                idx += 1
            }
            return count
        })
    }
    private static func normalizeHex16(_ value: FeedbackDiagnostics.Value) -> FeedbackDiagnostics.Value? {
        normalizeHex(value, count: 16)
    }
    private static func normalizeUUID(_ value: FeedbackDiagnostics.Value) -> FeedbackDiagnostics.Value? {
        normalizeHex(value, count: 36, uuidHyphens: true)
    }
    private static func normalizeHex32OrUUID(_ value: FeedbackDiagnostics.Value) -> FeedbackDiagnostics.Value? {
        guard case .string(let s) = value else { return nil }
        let n = s.utf8.count
        if n == 32 { return normalizeHex(value, count: 32) }
        if n == 36 { return normalizeHex(value, count: 36, uuidHyphens: true) }
        return nil
    }
}

// Hand-written checks: a provider may hand over hundreds of entries on the main actor as a composer opens.
/// `^[A-Za-z0-9_.:+-]{1,64}$`
private func isToken(_ value: String) -> Bool {
    let bytes = value.utf8
    guard (1...64).contains(bytes.count) else { return false }
    return bytes.allSatisfy { b in
        (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122)
            || b == 95 || b == 46 || b == 58 || b == 43 || b == 45
    }
}
/// `^[a-z0-9][a-z0-9_.-]{0,31}$`
private func isShortToken(_ value: String) -> Bool {
    let bytes = value.utf8
    guard (1...32).contains(bytes.count), let first = bytes.first,
          (first >= 48 && first <= 57) || (first >= 97 && first <= 122) else { return false }
    return bytes.allSatisfy { b in
        (b >= 48 && b <= 57) || (b >= 97 && b <= 122) || b == 95 || b == 46 || b == 45
    }
}
private func isHex(_ bytes: String.UTF8View, _ count: Int) -> Bool { bytes.count == count && bytes.allSatisfy(isLowerHexByte) }

private let maxSafeInteger = 9_007_199_254_740_991.0

func isoMillis(_ date: Date) -> String {
    guard date.timeIntervalSince1970.isFinite else { return "" }
    return formatUTCISO8601(date, fractionalMillis: true) ?? isoFractionalDateFormatter.string(from: date)
}
/// Parses canonical UTC `YYYY-MM-DDTHH:MM:SS.mmmZ` into a `Date`, rejecting invalid calendar dates.
/// Uses pure-ASCII Gregorian civil-date math from `1582-10-15` through `9999-12-31` (matching
/// `isoFractionalDateFormatter.date(from:)` exactly) and falls back to `isoFractionalDateFormatter` for `0001..1582-10-14`
/// to preserve exact parity with Foundation's historical Julian/Gregorian cutover.
func timestamp(_ value: String) -> Date? {
    guard value.utf8.count == 24 else { return nil }
    var copy = value
    let parsed: (year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int, millis: Int)? = copy.withUTF8 { buf in
        guard let p = parseISO8601DateTimePrefix(buf),
              buf[19] == 46,
              let ms0 = asciiDigit(buf[20]), let ms1 = asciiDigit(buf[21]), let ms2 = asciiDigit(buf[22]),
              buf[23] == 90 else { return nil }
        return (p.year, p.month, p.day, p.hour, p.minute, p.second, ms0 * 100 + ms1 * 10 + ms2)
    }
    guard let p = parsed, p.year >= 1 else { return nil }
    if p.year < 1582 || (p.year == 1582 && (p.month < 10 || (p.month == 10 && p.day < 15))) {
        guard let date = isoFractionalDateFormatter.date(from: value), isoFractionalDateFormatter.string(from: date) == value else { return nil }
        return date
    }
    guard p.day <= daysInGregorianMonth(year: p.year, month: p.month) else { return nil }
    let seconds = daysFromCivil(year: p.year, month: p.month, day: p.day) * 86_400 + Int64(p.hour * 3600 + p.minute * 60 + p.second)
    return Date(timeIntervalSince1970: Double(seconds) + Double(p.millis) / 1000.0)
}
