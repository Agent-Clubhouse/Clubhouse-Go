import Foundation

/// Client limits from docs/telemetry.md "SDK rules", matching the browser/Node emitters.
public enum TelemetryLimits {
    public static let flushInterval: TimeInterval = 60
    public static let flushItems = 200
    public static let flushBytes = 64 * 1024
    public static let bufferBytes = 1024 * 1024
    public static let batchBytes = 248 * 1024
    public static let itemBytes = 32 * 1024
    public static let attributes = 32
    public static let keyChars = 128
    public static let valueChars = 1024
    public static let bodyChars = 4096
    public static let nameChars = 128
    public static let events = 32
    public static let eventAttributes = 16
    public static let series = 100
    public static let totalSeries = 1000
    public static let instruments = 200
    public static let histogramScale = 8
    public static let histogramBuckets = 160
    public static let maxBackoff: TimeInterval = 600
    public static let minRetryAfter: TimeInterval = 1
    public static let maxRetryAfter: TimeInterval = 3600
    public static let ringWindow: TimeInterval = 300
    public static let ringLogs = 200
    public static let ringSpans = 200
}

/// Typed attribute value. Strings should come from closed sets (enum raw values, fixed names);
/// they are still scrubbed for URLs, emails, credentials and home-directory paths.
public enum TelemetryValue: Sendable, Equatable, ExpressibleByStringLiteral, ExpressibleByIntegerLiteral,
                            ExpressibleByFloatLiteral, ExpressibleByBooleanLiteral {
    case string(String), int(Int), double(Double), bool(Bool)
    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int) { self = .int(value) }
    public init(floatLiteral value: Double) { self = .double(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    /// Preferred for strings: a value from a closed enumeration.
    public static func enumeration<E: RawRepresentable>(_ value: E) -> TelemetryValue where E.RawValue == String { .string(value.rawValue) }
}

public typealias TelemetryAttributes = [String: TelemetryValue]

struct OTLPValue: Encodable, Sendable, Equatable {
    let value: TelemetryValue
    enum Keys: String, CodingKey { case stringValue, intValue, doubleValue, boolValue }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch value {
        case .string(let s): try c.encode(s, forKey: .stringValue)
        case .int(let i): try c.encode(String(i), forKey: .intValue)
        case .double(let d): try c.encode(d, forKey: .doubleValue)
        case .bool(let b): try c.encode(b, forKey: .boolValue)
        }
    }
}
struct KeyValue: Encodable, Sendable, Equatable {
    let key: String
    let value: OTLPValue
    init(_ key: String, _ value: TelemetryValue) { self.key = key; self.value = OTLPValue(value: value) }
}

private let secretKeyRegex = try! NSRegularExpression(
    pattern: #"(?i)pass(word|phrase)?|secret|token|auth|cookie|session[_-]?key|api[_-]?key|credential|invitation|e-?mail"#
)
// LLM token timings and counts are numbers, not credentials (e.g. `firstTokenMs`, `tokens.count`).
// Uses \A/\z to match String.range(of:options:.regularExpression) end-of-string anchor semantics (rejecting trailing \n).
private let tokenMetricRegex = try! NSRegularExpression(
    pattern: #"(?i)\A(?!.*(?:pass|secret|auth|cookie|credential|invitation|mail|access|refresh|bearer|api)).*(?:first[_.-]?token|tokens?[_.-]?(?:count|ms|duration|per|in|out)|tokens\z)"#
)
let scrubFileRegex = try! NSRegularExpression(pattern: #"(?i)\bfile://\S+"#)
private let scrubURLRegex = try! NSRegularExpression(pattern: #"(?i)\b(?:https?|wss?)://\S+"#)
private let scrubTokenPrefixRegex = try! NSRegularExpression(pattern: #"\b(?:gh[pousr]_[A-Za-z0-9_]+|sk-[A-Za-z0-9_-]+|eyJ[A-Za-z0-9_.-]{20,})"#)
private let scrubBase64URL43Regex = try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9_-])[A-Za-z0-9_-]{43}(?![A-Za-z0-9_-])"#)
private let scrubPathRegex = try! NSRegularExpression(pattern: #"(?:\b[A-Za-z]:\\|/(?:Users|home)/|(?i:/(?:private|var/mobile|var/folders)/))(?:[^\s:)]|:(?!\d+(?:[\s:)]|$)))+"#)

let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

// Lookup table for fast single-pass byte classification (zero closure overhead in debug & release).
// Bit 0 (1): base64url [A-Za-z0-9_-]
// Bit 1 (2): ASCII whitespace [\t\n\v\f\r ]
// Bit 2 (4): redact / scrubTelemetryText trigger byte (: = @ . / _ - J B b)
let asciiCharFlags: [UInt8] = {
    var t = Array(repeating: UInt8(0), count: 256)
    for b in 48...57 { t[b] |= 1 } // 0-9
    for b in 65...90 { t[b] |= 1 } // A-Z
    for b in 97...122 { t[b] |= 1 } // a-z
    t[95] |= 1 | 4 // '_'
    t[45] |= 1 | 4 // '-'
    for b in [9, 10, 11, 12, 13, 32] { t[b] |= 2 }
    for b in [58, 61, 64, 46, 47, 74, 66, 98] { t[b] |= 4 } // : = @ . / J B b
    return t
}()

let asciiLowerTable: [UInt8] = {
    var t = (0..<256).map { UInt8($0) }
    for b in 65...90 { t[b] = UInt8(b | 32) }
    return t
}()

@inline(__always)
func isBase64URLByte(_ b: UInt8) -> Bool {
    (asciiCharFlags[Int(b)] & 1) != 0
}

@inline(__always)
private func eqLower(_ p: UnsafePointer<UInt8>, _ offset: Int, _ a: UInt8, _ b: UInt8, _ c: UInt8) -> Bool {
    asciiLowerTable[Int(p[offset])] == a
        && asciiLowerTable[Int(p[offset + 1])] == b
        && asciiLowerTable[Int(p[offset + 2])] == c
}

func hasAuthColonKeyword(_ p: UnsafePointer<UInt8>, count n: Int) -> Bool {
    guard n >= 3 else { return false }
    var i = 0
    while i < n {
        switch asciiLowerTable[Int(p[i])] {
        case 116: // token
            if i + 4 < n && asciiLowerTable[Int(p[i + 1])] == 111 && asciiLowerTable[Int(p[i + 2])] == 107
                && asciiLowerTable[Int(p[i + 3])] == 101 && asciiLowerTable[Int(p[i + 4])] == 110 { return true }
        case 112: // password or passwd
            if i + 5 < n && eqLower(p, i + 1, 97, 115, 115) && asciiLowerTable[Int(p[i + 4])] == 119
                && (asciiLowerTable[Int(p[i + 5])] == 100 || (i + 7 < n && eqLower(p, i + 5, 111, 114, 100))) { return true }
        case 105: // invitation
            if i + 9 < n && eqLower(p, i + 1, 110, 118, 105) && eqLower(p, i + 4, 116, 97, 116)
                && eqLower(p, i + 7, 105, 111, 110) { return true }
        case 115: // secret | session key, but not a bare session (sessionId is common)
            if i + 9 < n && eqLower(p, i + 1, 101, 115, 115) && eqLower(p, i + 4, 105, 111, 110) {
                let key = p[i + 7] == 95 || p[i + 7] == 45 ? i + 8 : i + 7
                if key + 2 < n && eqLower(p, key, 107, 101, 121) { return true }
            }
            if i + 5 < n && asciiLowerTable[Int(p[i + 1])] == 101 && asciiLowerTable[Int(p[i + 2])] == 99
                && asciiLowerTable[Int(p[i + 3])] == 114 && asciiLowerTable[Int(p[i + 4])] == 101
                && asciiLowerTable[Int(p[i + 5])] == 116 { return true }
        case 97: // api | authorization
            if i + 2 < n && asciiLowerTable[Int(p[i + 1])] == 112 && asciiLowerTable[Int(p[i + 2])] == 105 { return true }
            if i + 12 < n && asciiLowerTable[Int(p[i + 1])] == 117 && asciiLowerTable[Int(p[i + 2])] == 116
                && asciiLowerTable[Int(p[i + 3])] == 104 && asciiLowerTable[Int(p[i + 4])] == 111
                && asciiLowerTable[Int(p[i + 5])] == 114 && asciiLowerTable[Int(p[i + 6])] == 105
                && asciiLowerTable[Int(p[i + 7])] == 122 && asciiLowerTable[Int(p[i + 8])] == 97
                && asciiLowerTable[Int(p[i + 9])] == 116 && asciiLowerTable[Int(p[i + 10])] == 105
                && asciiLowerTable[Int(p[i + 11])] == 111 && asciiLowerTable[Int(p[i + 12])] == 110 { return true }
        case 99: // cookie
            if i + 5 < n && asciiLowerTable[Int(p[i + 1])] == 111 && asciiLowerTable[Int(p[i + 2])] == 111
                && asciiLowerTable[Int(p[i + 3])] == 107 && asciiLowerTable[Int(p[i + 4])] == 105
                && asciiLowerTable[Int(p[i + 5])] == 101 { return true }
        default:
            break
        }
        i += 1
    }
    return false
}

struct SensitiveTriggers {
    var hasFileScheme = false
    var hasURL = false
    var hasEmail = false
    var checkAuth = false
    var hasTokenPrefix = false
    var hasExact43 = false
    var hasRunGe43 = false
    var hasPath = false
}

/// Unified single-pass UTF-8 trigger scanner shared by `redact` and `scrubTelemetryText`.
@inline(__always)
func scanSensitiveTriggers(_ text: String, telemetry: Bool) -> SensitiveTriggers {
    var out = SensitiveTriggers()
    var hasAt = false
    var hasColonOrEquals = false
    var hasASCIIWhitespace = false
    var hasNonASCII = false
    var hasBearer = false
    var hasAuthKeyword = false

    func scan(_ buf: UnsafeBufferPointer<UInt8>) {
        guard let p = buf.baseAddress else { return }
        let n = buf.count
        var runLen = 0
        var i = 0
        while i < n {
            let b = p[i]
            let flags = asciiCharFlags[Int(b)]
            if telemetry {
                if (flags & 1) != 0 {
                    runLen += 1
                } else {
                    if runLen == 43 { out.hasExact43 = true; out.hasRunGe43 = true }
                    else if runLen > 43 { out.hasRunGe43 = true }
                    runLen = 0
                }
            }
            if b >= 128 {
                hasNonASCII = true
            } else if (flags & 6) != 0 {
                if (flags & 2) != 0 {
                    hasASCIIWhitespace = true
                } else {
                    switch b {
                    case 58: // ':'
                        hasColonOrEquals = true
                        if i + 2 < n && p[i + 1] == 47 && p[i + 2] == 47 && i > 0 {
                            let prev = p[i - 1]
                            let lo = asciiLowerTable[Int(prev)]
                            if lo == 101 { out.hasFileScheme = true }
                            else if lo == 112 || lo == 115 { out.hasURL = true }
                            else if prev >= 128 {
                                out.hasFileScheme = true
                                out.hasURL = true
                            }
                        } else if !out.hasPath && i + 1 < n && p[i + 1] == 92 && i > 0 {
                            let prev = p[i - 1]
                            if (prev >= 65 && prev <= 90) || (telemetry && prev >= 97 && prev <= 122) {
                                out.hasPath = true
                            }
                        }
                    case 61: // '='
                        hasColonOrEquals = true
                    case 64: // '@'
                        hasAt = true
                    case 46: // '.'
                        if hasAt { out.hasEmail = true }
                        if !telemetry && !out.hasURL && i >= 3
                            && asciiLowerTable[Int(p[i - 1])] == 119
                            && asciiLowerTable[Int(p[i - 2])] == 119
                            && asciiLowerTable[Int(p[i - 3])] == 119 {
                            out.hasURL = true // www.
                        }
                    case 47: // '/'
                        if !out.hasPath && i + 5 < n {
                            let next = p[i + 1]
                            if next == 85 && i + 6 < n && p[i + 2] == 115 && p[i + 3] == 101 && p[i + 4] == 114 && p[i + 5] == 115 && p[i + 6] == 47 {
                                out.hasPath = true // /Users/
                            } else if next == 104 && p[i + 2] == 111 && p[i + 3] == 109 && p[i + 4] == 101 && p[i + 5] == 47 {
                                out.hasPath = true // /home/
                            } else if next == 112 || next == 80 || next == 118 || next == 86 {
                                // /private/, /var/folders/ or /var/mobile/, in either redactor.
                                out.hasPath = true
                            }
                        }
                    case 95: // '_' -> gh[pousr]_
                        if !out.hasTokenPrefix && i >= 3 && p[i - 3] == 103 && p[i - 2] == 104 {
                            let c = p[i - 1]
                            if c == 112 || c == 111 || c == 117 || c == 115 || c == 114 {
                                out.hasTokenPrefix = true
                            }
                        }
                    case 45: // '-' -> sk-
                        if !out.hasTokenPrefix && i >= 2 && p[i - 2] == 115 && p[i - 1] == 107 {
                            out.hasTokenPrefix = true
                        }
                    case 74: // 'J' -> eyJ
                        if !out.hasTokenPrefix && i >= 2 && p[i - 2] == 101 && p[i - 1] == 121 {
                            out.hasTokenPrefix = true
                        }
                    case 66, 98: // 'B', 'b' -> bearer
                        if !hasBearer && i + 5 < n && asciiLowerTable[Int(p[i + 1])] == 101 && asciiLowerTable[Int(p[i + 2])] == 97
                            && asciiLowerTable[Int(p[i + 3])] == 114 && asciiLowerTable[Int(p[i + 4])] == 101 && asciiLowerTable[Int(p[i + 5])] == 114 {
                            hasBearer = true
                        }
                    default:
                        break
                    }
                }
            }
            i += 1
        }
        if telemetry {
            if runLen == 43 { out.hasExact43 = true; out.hasRunGe43 = true }
            else if runLen > 43 { out.hasRunGe43 = true }
        }
        if hasColonOrEquals && !hasNonASCII {
            hasAuthKeyword = hasAuthColonKeyword(p, count: n)
        }
    }

    if text.utf8.withContiguousStorageIfAvailable({ scan($0); return true }) == nil {
        var copy = text
        copy.withUTF8 { scan($0) }
    }
    out.checkAuth = (hasBearer && (hasASCIIWhitespace || hasNonASCII))
        || (hasColonOrEquals && (hasAuthKeyword || hasNonASCII))
    return out
}

private func scrubCore(_ value: String, max: Int, utf16Limit: Bool) -> String {
    guard max > 0, !value.isEmpty else { return "" }
    let triggers = scanSensitiveTriggers(value, telemetry: true)

    let clean: String
    if triggers.hasFileScheme || triggers.hasURL || triggers.hasEmail || triggers.checkAuth || triggers.hasTokenPrefix || triggers.hasExact43 || triggers.hasPath {
        let mutable = NSMutableString(string: value)
        var changed = false
        @inline(__always) func apply(_ regex: NSRegularExpression, _ replacement: String) {
            if applyRedaction(regex, replacement, to: mutable) { changed = true }
        }
        if triggers.hasFileScheme { apply(scrubFileRegex, "[path]") }
        if triggers.hasURL { apply(scrubURLRegex, "[url]") }
        if triggers.hasEmail { apply(sharedEmailRegex, "[email]") }
        if triggers.checkAuth { apply(scrubAuthRegex, "[redacted]") }
        if triggers.hasTokenPrefix { apply(scrubTokenPrefixRegex, "[credential]") }
        if triggers.hasPath { apply(scrubPathRegex, "[path]") }
        if triggers.checkAuth { apply(secretFieldRegex, "[redacted]") }
        // Last, because a 43-character key would otherwise lose its name and expose its value.
        if (triggers.hasExact43 || (changed && triggers.hasRunGe43)) && mutable.length >= 43 {
            apply(scrubBase64URL43Regex, "[credential]")
        }
        clean = changed ? (mutable as String) : value
    } else {
        clean = value
    }

    if clean.utf8.count <= max { return clean }
    if !utf16Limit { return String(clean.prefix(max)) }
    guard clean.utf16.count > max else { return clean }
    var remaining = max
    return String(clean.prefix { character in
        remaining -= character.utf16.count
        return remaining >= 0
    })
}

/// Light client-side pass (the gateway redacts again, but the SDK must not rely on it).
public func scrubTelemetryText(_ value: String, max: Int = TelemetryLimits.valueChars) -> String {
    scrubCore(value, max: max, utf16Limit: false)
}

// The gateway counts UTF-16 units. Keep the public scrubber's Character-based
// contract, then fit the wire value without cutting a grapheme in two.
func telemetryText(_ value: String, max: Int = TelemetryLimits.valueChars) -> String {
    scrubCore(value, max: max, utf16Limit: true)
}

private func wireKey(_ key: String) -> Bool {
    let utf8Count = key.utf8.count
    guard utf8Count > 0 else { return false }
    if utf8Count <= TelemetryLimits.keyChars {
        return validKeyWithCounts(key, utf8Count: utf8Count, knownUtf16Count: nil)
    }
    let utf16Count = key.utf16.count
    guard utf16Count <= TelemetryLimits.keyChars else { return false }
    return validKeyWithCounts(key, utf8Count: utf8Count, knownUtf16Count: utf16Count)
}

func sanitize(_ value: TelemetryValue) -> TelemetryValue? {
    switch value {
    case .string(let s): return .string(telemetryText(s))
    case .double(let d): return d.isFinite ? value : nil
    default: return value
    }
}

private func isASCIIValidKey(_ p: UnsafePointer<UInt8>, count n: Int) -> Bool? {
    // Pass 1: verify single-line pure ASCII and check secretKeyRegex in one pass.
    var secretHit = false
    var i = 0
    while i < n {
        let raw = p[i]
        if raw >= 128 || (raw >= 10 && raw <= 13) { return nil }
        if !secretHit {
            switch asciiLowerTable[Int(raw)] {
            case 112: // pass
                if i + 3 < n && eqLower(p, i + 1, 97, 115, 115) { secretHit = true }
            case 115: // secret | session[_-]?key
                if i + 5 < n && eqLower(p, i + 1, 101, 99, 114) && asciiLowerTable[Int(p[i + 4])] == 101 && asciiLowerTable[Int(p[i + 5])] == 116 {
                    secretHit = true
                } else if i + 9 < n && eqLower(p, i + 1, 101, 115, 115) && eqLower(p, i + 4, 105, 111, 110) {
                    var q = i + 7
                    if q < n && (p[q] == 95 || p[q] == 45) { q += 1 }
                    if q + 2 < n && eqLower(p, q, 107, 101, 121) { secretHit = true }
                }
            case 116: // token
                if i + 4 < n && eqLower(p, i + 1, 111, 107, 101) && asciiLowerTable[Int(p[i + 4])] == 110 { secretHit = true }
            case 97: // auth | api[_-]?key
                if i + 3 < n && eqLower(p, i + 1, 117, 116, 104) {
                    secretHit = true
                } else if i + 5 < n && asciiLowerTable[Int(p[i + 1])] == 112 && asciiLowerTable[Int(p[i + 2])] == 105 {
                    var q = i + 3
                    if q < n && (p[q] == 95 || p[q] == 45) { q += 1 }
                    if q + 2 < n && eqLower(p, q, 107, 101, 121) { secretHit = true }
                }
            case 99: // cookie | credential
                if i + 5 < n && eqLower(p, i + 1, 111, 111, 107) && asciiLowerTable[Int(p[i + 4])] == 105 && asciiLowerTable[Int(p[i + 5])] == 101 {
                    secretHit = true
                } else if i + 9 < n && eqLower(p, i + 1, 114, 101, 100) && eqLower(p, i + 4, 101, 110, 116) && eqLower(p, i + 7, 105, 97, 108) {
                    secretHit = true
                }
            case 105: // invitation
                if i + 9 < n && eqLower(p, i + 1, 110, 118, 105) && eqLower(p, i + 4, 116, 97, 116) && eqLower(p, i + 7, 105, 111, 110) {
                    secretHit = true
                }
            case 101: // e-?mail
                var q = i + 1
                if q < n && p[q] == 45 { q += 1 }
                if q + 3 < n && eqLower(p, q, 109, 97, 105) && asciiLowerTable[Int(p[q + 3])] == 108 { secretHit = true }
            default:
                break
            }
        }
        i += 1
    }
    if !secretHit { return true }

    // Pass 2 (only on secret-looking keys): tokenMetricRegex check.
    var tokenMetric = n >= 6 && eqLower(p, n - 6, 116, 111, 107) && eqLower(p, n - 3, 101, 110, 115)
    i = 0
    while i < n {
        switch asciiLowerTable[Int(p[i])] {
        case 112: // pass
            if i + 3 < n && eqLower(p, i + 1, 97, 115, 115) { return false }
        case 115: // secret
            if i + 5 < n && eqLower(p, i + 1, 101, 99, 114) && asciiLowerTable[Int(p[i + 4])] == 101 && asciiLowerTable[Int(p[i + 5])] == 116 { return false }
        case 97: // auth | access | api
            if i + 2 < n && asciiLowerTable[Int(p[i + 1])] == 112 && asciiLowerTable[Int(p[i + 2])] == 105 { return false }
            if i + 3 < n && eqLower(p, i + 1, 117, 116, 104) { return false }
            if i + 5 < n && eqLower(p, i + 1, 99, 99, 101) && asciiLowerTable[Int(p[i + 4])] == 115 && asciiLowerTable[Int(p[i + 5])] == 115 { return false }
        case 99: // cookie | credential
            if i + 5 < n && eqLower(p, i + 1, 111, 111, 107) && asciiLowerTable[Int(p[i + 4])] == 105 && asciiLowerTable[Int(p[i + 5])] == 101 { return false }
            if i + 9 < n && eqLower(p, i + 1, 114, 101, 100) && eqLower(p, i + 4, 101, 110, 116) && eqLower(p, i + 7, 105, 97, 108) { return false }
        case 105: // invitation
            if i + 9 < n && eqLower(p, i + 1, 110, 118, 105) && eqLower(p, i + 4, 116, 97, 116) && eqLower(p, i + 7, 105, 111, 110) { return false }
        case 109: // mail
            if i + 3 < n && eqLower(p, i + 1, 97, 105, 108) { return false }
        case 114: // refresh
            if i + 6 < n && eqLower(p, i + 1, 101, 102, 114) && eqLower(p, i + 4, 101, 115, 104) { return false }
        case 98: // bearer
            if i + 5 < n && eqLower(p, i + 1, 101, 97, 114) && asciiLowerTable[Int(p[i + 4])] == 101 && asciiLowerTable[Int(p[i + 5])] == 114 { return false }
        case 102: // first[_.-]?token
            if !tokenMetric && i + 9 < n && eqLower(p, i + 1, 105, 114, 115) && asciiLowerTable[Int(p[i + 4])] == 116 {
                var q = i + 5
                if q < n && (p[q] == 95 || p[q] == 46 || p[q] == 45) { q += 1 }
                if q + 4 < n && eqLower(p, q, 116, 111, 107) && asciiLowerTable[Int(p[q + 3])] == 101 && asciiLowerTable[Int(p[q + 4])] == 110 {
                    tokenMetric = true
                }
            }
        case 116: // tokens?[_.-]?(?:count|ms|duration|per|in|out)
            if !tokenMetric && i + 6 < n && eqLower(p, i + 1, 111, 107, 101) && asciiLowerTable[Int(p[i + 4])] == 110 {
                var q = i + 5
                if q < n && asciiLowerTable[Int(p[q])] == 115 { q += 1 }
                if q < n && (p[q] == 95 || p[q] == 46 || p[q] == 45) { q += 1 }
                if q < n {
                    switch asciiLowerTable[Int(p[q])] {
                    case 99: // count
                        if q + 4 < n && eqLower(p, q + 1, 111, 117, 110) && asciiLowerTable[Int(p[q + 4])] == 116 { tokenMetric = true }
                    case 109: // ms
                        if q + 1 < n && asciiLowerTable[Int(p[q + 1])] == 115 { tokenMetric = true }
                    case 100: // duration
                        if q + 7 < n && eqLower(p, q + 1, 117, 114, 97) && eqLower(p, q + 4, 116, 105, 111) && asciiLowerTable[Int(p[q + 7])] == 110 { tokenMetric = true }
                    case 112: // per
                        if q + 2 < n && asciiLowerTable[Int(p[q + 1])] == 101 && asciiLowerTable[Int(p[q + 2])] == 114 { tokenMetric = true }
                    case 105: // in
                        if q + 1 < n && asciiLowerTable[Int(p[q + 1])] == 110 { tokenMetric = true }
                    case 111: // out
                        if q + 2 < n && asciiLowerTable[Int(p[q + 1])] == 117 && asciiLowerTable[Int(p[q + 2])] == 116 { tokenMetric = true }
                    default: break
                    }
                }
            }
        default:
            break
        }
        i += 1
    }
    return tokenMetric
}

private func validKeyWithCounts(_ key: String, utf8Count: Int, knownUtf16Count: Int?) -> Bool {
    guard !key.hasPrefix("framebriar.") else { return false }
    if utf8Count <= TelemetryLimits.keyChars {
        if let contiguous = key.utf8.withContiguousStorageIfAvailable({ buf -> Bool? in
            guard let p = buf.baseAddress else { return nil }
            return isASCIIValidKey(p, count: buf.count)
        }) {
            if let fastResult = contiguous { return fastResult }
        } else {
            var copy = key
            if let fastResult = copy.withUTF8({ buf -> Bool? in
                guard let p = buf.baseAddress else { return nil }
                return isASCIIValidKey(p, count: buf.count)
            }) {
                return fastResult
            }
        }
    }
    let range = NSRange(location: 0, length: knownUtf16Count ?? key.utf16.count)
    return secretKeyRegex.rangeOfFirstMatch(in: key, options: [], range: range).location == NSNotFound
        || tokenMetricRegex.rangeOfFirstMatch(in: key, options: [], range: range).location != NSNotFound
}

func validKey(_ key: String) -> Bool {
    let utf8Count = key.utf8.count
    guard utf8Count > 0, utf8Count <= TelemetryLimits.keyChars || key.count <= TelemetryLimits.keyChars else { return false }
    return validKeyWithCounts(key, utf8Count: utf8Count, knownUtf16Count: nil)
}
/// ≤32 attributes (sorted for determinism), keys ≤128 chars, strings ≤1 KiB, secret-looking keys dropped.
func telemetryAttributes(_ attributes: TelemetryAttributes, max: Int = TelemetryLimits.attributes) -> [KeyValue] {
    guard !attributes.isEmpty, max > 0 else { return [] }
    if attributes.count == 1, let (key, raw) = attributes.first {
        guard wireKey(key), let value = sanitize(raw) else { return [] }
        return [KeyValue(key, value)]
    }
    if max <= TelemetryLimits.attributes, attributes.count > max * 2 {
        let cap = max * 2
        var candidates: [(String, TelemetryValue)] = []
        candidates.reserveCapacity(cap)
        var cutoff: String? = nil
        var allASCII = true
        for (key, raw) in attributes {
            // Bounded partial sorting requires a strict total order on keys; fall back to full sort for non-ASCII.
            if !key.utf8.allSatisfy({ $0 < 0x80 }) {
                allASCII = false
                break
            }
            if let bound = cutoff, !(key < bound) { continue }
            if case .double(let d) = raw, !d.isFinite { continue }
            guard wireKey(key) else { continue }
            candidates.append((key, raw))
            if candidates.count == cap {
                candidates.sort { $0.0 < $1.0 }
                candidates.removeLast(max)
                cutoff = candidates[max - 1].0
            }
        }
        if allASCII {
            guard !candidates.isEmpty else { return [] }
            if candidates.count > 1 { candidates.sort { $0.0 < $1.0 } }
            let keep = min(candidates.count, max)
            var out: [KeyValue] = []
            out.reserveCapacity(keep)
            for i in 0..<keep {
                if let value = sanitize(candidates[i].1) { out.append(KeyValue(candidates[i].0, value)) }
            }
            return out
        }
    }
    var pairs: [(String, TelemetryValue)] = []
    pairs.reserveCapacity(attributes.count)
    for (key, raw) in attributes where wireKey(key) {
        pairs.append((key, raw))
    }
    guard !pairs.isEmpty else { return [] }
    if pairs.count > 1 { pairs.sort { $0.0 < $1.0 } }
    var out: [KeyValue] = []
    out.reserveCapacity(min(pairs.count, max))
    for (key, raw) in pairs {
        if out.count >= max { break }
        if let value = sanitize(raw) { out.append(KeyValue(key, value)) }
    }
    return out
}
func setAttribute(_ list: inout [KeyValue], _ key: String, _ raw: TelemetryValue) {
    guard wireKey(key), let value = sanitize(raw) else { return }
    if let i = list.firstIndex(where: { $0.key == key }) { list[i] = KeyValue(key, value) }
    else if list.count < TelemetryLimits.attributes { list.append(KeyValue(key, value)) }
}
func telemetryName(_ value: String, fallback: String) -> String {
    let clean = telemetryText(value, max: TelemetryLimits.nameChars)
    return clean.isEmpty ? fallback : clean
}
func nanos(_ date: Date) -> String {
    let seconds = date.timeIntervalSince1970
    guard seconds.isFinite, seconds > 0 else { return "0" }
    let maxMicros: UInt64 = UInt64.max / 1000
    let micros = (seconds * 1_000_000).rounded()
    guard micros.isFinite, micros < Double(maxMicros) else { return String(maxMicros * 1000) }
    return String(min(UInt64(micros), maxMicros) * 1000)
}
func randomHex(bytes: Int) -> String {
    guard bytes > 0 else { return "" }
    let hexCount = bytes * 2
    return String(unsafeUninitializedCapacity: hexCount) { buf in
        var rng = SystemRandomNumberGenerator()
        var nonZero: UInt8 = 0
        repeat {
            nonZero = 0
            var out = 0
            while out < hexCount {
                var w = rng.next()
                let chunk = min(8, (hexCount - out) >> 1)
                for _ in 0..<chunk {
                    let b = UInt8(truncatingIfNeeded: w)
                    w >>= 8
                    nonZero |= b
                    buf[out] = hexDigits[Int(b >> 4)]
                    buf[out + 1] = hexDigits[Int(b & 0x0F)]
                    out += 2
                }
            }
        } while nonZero == 0
        return hexCount
    }
}

/// Delta exponential histogram (OTel definition: bucket i covers (base^i, base^(i+1)],
/// base = 2^(2^-scale)). Starts at scale 8 and downscales to keep at most 160 buckets per side.
struct ExponentialHistogram: Sendable {
    private struct BucketList: Sendable {
        var offset: Int = 0
        var counts: [Int] = []
        var isEmpty: Bool { counts.isEmpty }
        var minIndex: Int { offset }
        var maxIndex: Int { offset + counts.count - 1 }

        mutating func increment(_ index: Int) {
            if counts.isEmpty {
                offset = index
                counts = [1]
                return
            }
            if index < offset {
                let prepend = offset - index
                let oldCount = counts.count
                counts.append(contentsOf: repeatElement(0, count: prepend))
                for i in stride(from: oldCount - 1, through: 0, by: -1) {
                    counts[i + prepend] = counts[i]
                }
                for i in 0..<prepend { counts[i] = 0 }
                counts[0] = 1
                offset = index
            } else {
                let pos = index - offset
                if pos >= counts.count {
                    counts.append(contentsOf: repeatElement(0, count: pos - counts.count + 1))
                }
                counts[pos] += 1
            }
        }

        mutating func downscale(by shift: Int) {
            guard !counts.isEmpty else { return }
            let newOffset = offset >> shift
            let newMax = (offset + counts.count - 1) >> shift
            var merged = Array(repeating: 0, count: newMax - newOffset + 1)
            for i in 0..<counts.count {
                let c = counts[i]
                if c != 0 {
                    merged[((offset + i) >> shift) - newOffset] += c
                }
            }
            offset = newOffset
            counts = merged
        }

        func toBuckets() -> ExponentialPoint.Buckets? {
            guard !counts.isEmpty else { return nil }
            return .init(offset: offset, bucketCounts: counts.map(String.init))
        }
    }

    private(set) var scale: Int
    private(set) var count = 0
    private(set) var sum = 0.0
    private var zero = 0
    private var minimum = Double.infinity, maximum = -Double.infinity
    private var positive = BucketList(), negative = BucketList()
    private let maxSize: Int
    init(maxScale: Int = TelemetryLimits.histogramScale, maxSize: Int = TelemetryLimits.histogramBuckets) {
        scale = maxScale; self.maxSize = maxSize
    }
    static func index(_ value: Double, scale: Int) -> Int {
        let exponent = log2(abs(value))
        if exponent == exponent.rounded() {
            let e = Int(exponent)
            return scale >= 0 ? e * (1 << scale) - 1 : (e - 1) >> -scale
        }
        return scale >= 0 ? Int((exponent * Double(1 << scale)).rounded(.up)) - 1 : Int(exponent.rounded(.down)) >> -scale
    }
    mutating func record(_ value: Double) {
        guard value.isFinite else { return }
        count += 1; sum += value; minimum = Swift.min(minimum, value); maximum = Swift.max(maximum, value)
        if value == 0 { zero += 1; return }
        var index = Self.index(value, scale: scale)
        var lo: Int, hi: Int
        if value > 0 {
            lo = positive.isEmpty ? index : Swift.min(positive.minIndex, index)
            hi = positive.isEmpty ? index : Swift.max(positive.maxIndex, index)
        } else {
            lo = negative.isEmpty ? index : Swift.min(negative.minIndex, index)
            hi = negative.isEmpty ? index : Swift.max(negative.maxIndex, index)
        }
        var shift = 0
        while hi - lo + 1 > maxSize { shift += 1; lo >>= 1; hi >>= 1 }
        if shift > 0 {
            positive.downscale(by: shift)
            negative.downscale(by: shift)
            scale -= shift
            index = Self.index(value, scale: scale)
        }
        if value > 0 { positive.increment(index) } else { negative.increment(index) }
    }
    func point(attributes: [KeyValue], start: String, time: String) -> ExponentialPoint {
        ExponentialPoint(attributes: attributes, startTimeUnixNano: start, timeUnixNano: time, count: String(count),
                         sum: sum, scale: scale, zeroCount: String(zero),
                         positive: positive.toBuckets(), negative: negative.toBuckets(),
                         min: count > 0 ? minimum : nil, max: count > 0 ? maximum : nil)
    }
}

// MARK: OTLP/HTTP JSON records (ExportTraceServiceRequest / Logs / Metrics subsets accepted by src/telemetry.mjs)

struct SpanEventRecord: Encodable, Sendable {
    let timeUnixNano: String
    let name: String
    var attributes: [KeyValue]
}
struct SpanStatusRecord: Encodable, Sendable {
    var code: Int
    var message: String?
}
struct SpanRecord: Encodable, Sendable {
    let traceId: String
    let spanId: String
    let parentSpanId: String?
    let name: String
    let kind: Int
    let startTimeUnixNano: String
    var endTimeUnixNano: String
    var attributes: [KeyValue]
    var events: [SpanEventRecord]?
    var status: SpanStatusRecord
}
struct LogBody: Encodable, Sendable { let stringValue: String }
struct LogRecordData: Encodable, Sendable {
    let timeUnixNano: String
    let observedTimeUnixNano: String
    let severityNumber: Int
    let severityText: String
    let body: LogBody
    var attributes: [KeyValue]
    let traceId: String?
    let spanId: String?
}
struct NumberPoint: Encodable, Sendable {
    let attributes: [KeyValue]
    let startTimeUnixNano: String
    let timeUnixNano: String
    let asDouble: Double
}
struct ExponentialPoint: Encodable, Sendable {
    struct Buckets: Encodable, Sendable { let offset: Int; let bucketCounts: [String] }
    let attributes: [KeyValue]
    let startTimeUnixNano: String
    let timeUnixNano: String
    let count: String
    let sum: Double
    let scale: Int
    let zeroCount: String
    let positive: Buckets?
    let negative: Buckets?
    let min: Double?
    let max: Double?
}
