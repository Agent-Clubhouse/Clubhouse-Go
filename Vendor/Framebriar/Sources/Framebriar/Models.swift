import Foundation
import CryptoKit

public enum FramebriarError: Error, Equatable, Sendable {
    case invalidConfiguration, invalidInput, invalidResponse, network, storage
    case accessRequired, expired, paused, busy, capacity, conflict, rejected
    case unavailable(retryAfter: TimeInterval)
    /// The enrollment isn't the one this draft was opened under. Nothing was saved, and that draft
    /// can't send again: open a new one for a new report ID and new captures.
    case enrollmentChanged

    /// Stable error code, the same string in every Framebriar SDK where the case exists there.
    public var code: String {
        switch self {
        case .invalidConfiguration: "invalid-configuration"
        case .invalidInput: "invalid-input"
        case .invalidResponse: "invalid-ack"
        case .network: "network"
        case .storage: "storage-unavailable"
        case .accessRequired: "access-required"
        case .expired: "expired"
        case .paused: "paused"
        case .busy: "busy"
        case .capacity: "storage-full"
        case .conflict: "conflict"
        case .rejected: "permanent"
        case .unavailable: "unavailable"
        case .enrollmentChanged: "enrollment-changed"
        }
    }
}

public struct Configuration: Sendable {
    public static let serviceURL = URL(string: "https://framebriar-masra91-poc.azurewebsites.net/api")!
    public let endpoint: URL
    public let gameID: String
    public let buildSHA: String?
    public var storageScope: String { "framebriar-v2-" + digest(Data((endpoint.absoluteString + "|" + gameID).utf8)) }
    public init(gameID: String, buildSHA: String? = nil, endpoint: URL = serviceURL) throws {
        guard matches(gameID, "^[a-z0-9-]{1,60}$"), buildSHA == nil || matches(buildSHA!, "^[a-f0-9]{7,40}$"),
              endpoint.scheme == "https", endpoint.host != nil, endpoint.user == nil, endpoint.password == nil,
              endpoint.query == nil, endpoint.fragment == nil else { throw FramebriarError.invalidConfiguration }
        self.gameID = gameID; self.buildSHA = buildSHA
        self.endpoint = endpoint
    }
}

public enum AccessState: String, Codable, Sendable {
    case disconnected, connected, offline, expired, accessRequired, paused
}

public struct ClientStatus: Sendable {
    public let access: AccessState
    public let canSubmit: Bool
    public let enrollmentExpiresAt: Date?
    public let queued: Int
    public let queuedBytes: Int
    public let blocked: Int
    public let lastReceivedID: UUID?
    public var correlationWaiting: Int = 0
    /// Most recent delivery attempt in this process: `ok`, a diagnostics `failure` value, or nil if none yet.
    public var lastDeliveryResult: String? = nil
    /// Reports saved under another enrollment. Never sent or removed until `releaseHeldReports` or a
    /// clear. Counted in `queued` and `queuedBytes` and toward capacity; separate from `blocked`.
    public var heldForEnrollment: Int = 0
    public var heldBytes: Int = 0
    /// Pass to `releaseHeldReports` from the status the user saw. Nil if nothing is held or there's no
    /// active enrollment. Changes with the enrollment or the set of held reports.
    public var releaseToken: String? = nil
    /// Pass to `clearHeldReports` from the status the user saw. Nil only if nothing is held, so it's there
    /// while unenrolled too. Changes with the enrollment or the set of held reports. Neither token works
    /// in place of the other.
    public var clearToken: String? = nil
    /// `enrollment-response-rejected` when the last invitation got a successful reply that failed local
    /// validation, otherwise nil. Don't suggest retrying that invitation: ask for a new one or an app update.
    /// Stays until a redemption succeeds, another `connect` starts, or Disconnect.
    public var notice: String? = nil
    /// With that notice: `invalid-deadline`, `invalid-token`, `wrong-game` or `invalid-response`.
    public var noticeReason: String? = nil
    public static let maxItems = 10
    public static let maxBytes = 32 * 1024 * 1024
}

/// Prepared from explicit user input and optional reviewed incident references. No automatic capture.
public struct ReviewedFeedback: Codable, Sendable, Equatable {
    public let id: UUID
    public let notes: String
    public let screenshotPNG: Data?
    public let incident: FeedbackIncident?
    /// Frozen at composer open and stored with the queued report. Nil omits the field from the wire.
    public let diagnostics: FeedbackDiagnostics?
    let gameID: String
    let buildSHA: String?
    let capturedAt: Date
    public let sessionID: String

    public init(configuration: Configuration, notes: String, reviewedScreenshotPNG: Data? = nil,
                id: UUID = UUID(), capturedAt: Date = Date(), incident: FeedbackIncident? = nil,
                sessionID: String = FramebriarSession.id, diagnostics: FeedbackDiagnostics? = nil) throws {
        try Self.validateFields(id: id, notes: notes, screenshotPNG: reviewedScreenshotPNG,
                                capturedAt: capturedAt, incident: incident, sessionID: sessionID, diagnostics: diagnostics)
        let clean = redact(notes)
        guard reviewedScreenshotPNG != nil || !clean.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw FramebriarError.invalidInput }
        self.incident = incident; self.diagnostics = diagnostics
        self.id = id; self.notes = clean; screenshotPNG = reviewedScreenshotPNG
        gameID = configuration.gameID; buildSHA = configuration.buildSHA
        self.capturedAt = capturedAt; self.sessionID = sessionID
    }

    private init(_ source: ReviewedFeedback, notes: String, diagnostics: FeedbackDiagnostics?) {
        id = source.id; self.notes = notes; screenshotPNG = source.screenshotPNG; incident = source.incident
        self.diagnostics = diagnostics; gameID = source.gameID; buildSHA = source.buildSHA
        capturedAt = source.capturedAt; sessionID = source.sessionID
    }

    /// A stored report under the current redaction rules, for one saved before a rule existed. Only the
    /// notes and the diagnostics tokens (with their `bytes`) change. Replacement notes can be longer than
    /// what they replaced, so they're cut back to the limit. Notes already over it are left for `validate`
    /// to reject.
    func reredacted() -> ReviewedFeedback {
        var clean = notes
        if notes.utf16.count <= 2000 {
            // A cut can expose a new match, so settle in a few bounded rounds.
            for _ in 0..<4 {
                var next = redact(clean)
                while next.utf16.count > 2000 { next.unicodeScalars.removeLast() }
                if next == clean { break }
                clean = next
            }
        }
        let repaired = diagnostics?.reredacted()
        return clean == notes && repaired == diagnostics ? self : ReviewedFeedback(self, notes: clean, diagnostics: repaired)
    }

    private static let zeroDigestPlaceholder = String(repeating: "0", count: 64)

    private static func validateFields(id: UUID, notes: String, screenshotPNG: Data?,
                                       capturedAt: Date, incident: FeedbackIncident?,
                                       sessionID: String, diagnostics: FeedbackDiagnostics?) throws {
        try incident?.validate()
        try diagnostics?.validate()
        guard capturedAt.timeIntervalSince1970.isFinite, incident?.id != id.uuidString.lowercased() else { throw FramebriarError.invalidInput }
        guard matches(id.uuidString, "^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-4[0-9A-Fa-f]{3}-[89aAbB][0-9A-Fa-f]{3}-[0-9A-Fa-f]{12}$"),
              notes.utf16.count <= 2000, matches(sessionID, "^[a-zA-Z0-9_-]{1,64}$") else { throw FramebriarError.invalidInput }
        if let png = screenshotPNG {
            guard png.count <= 8 * 1024 * 1024, png.starts(with: [137,80,78,71,13,10,26,10]) else { throw FramebriarError.invalidInput }
        }
    }

    func wire() throws -> Data {
        try encodeWire(prevalidated: false, includeDiagnostics: true, computeMediaDigest: true)
    }

    private func encodeWire(prevalidated: Bool, includeDiagnostics: Bool, computeMediaDigest: Bool) throws -> Data {
        var value: [String: Any] = ["v": 1, "id": id.uuidString.lowercased(), "gameId": gameID,
            "buildSha": buildSHA as Any? ?? NSNull(), "scene": "user-feedback", "sessionId": sessionID,
            "seed": NSNull(), "platform": "ios", "input": "touch", "capturedAt": iso(capturedAt),
            "notes": notes, "breadcrumbs": [], "media": NSNull()]
        if let png = screenshotPNG {
            value["media"] = ["type": "image/png", "bytes": png.count,
                              "sha256": computeMediaDigest ? digest(png) : Self.zeroDigestPlaceholder]
        }
        if let incident {
            if !prevalidated { try incident.validate() }
            value["incident"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(incident))
            if let primary = incident.traces.first { value["traceId"] = primary.traceId; value["spanId"] = primary.spanId }
        }
        // Diagnostics have their own 64 KiB limit, enforced by `validate()`; the rest keeps the 16 KiB one.
        if includeDiagnostics, let diagnostics {
            guard try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]).count <= 16384 else { throw FramebriarError.invalidInput }
            if !prevalidated { try diagnostics.validate() }
            value["diagnostics"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(diagnostics))
            return try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        }
        let baseData = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        guard baseData.count <= 16384 else { throw FramebriarError.invalidInput }
        return baseData
    }
    func validate(for configuration: Configuration) throws {
        guard gameID == configuration.gameID else { throw FramebriarError.invalidInput }
        guard buildSHA == nil || matches(buildSHA!, "^[a-f0-9]{7,40}$") else { throw FramebriarError.invalidConfiguration }
        try Self.validateFields(id: id, notes: notes, screenshotPNG: screenshotPNG,
                                capturedAt: capturedAt, incident: incident, sessionID: sessionID, diagnostics: diagnostics)
        guard notes == redact(notes), screenshotPNG != nil || !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw FramebriarError.invalidInput
        }
        _ = try encodeWire(prevalidated: true, includeDiagnostics: false, computeMediaDigest: false)
    }
}

/// What happened after an explicit Send. Only `sent` means the service confirmed the report.
public enum FeedbackDeliveryOutcome: Sendable, Equatable {
    public enum SavedReason: Sendable, Equatable { case offline, paused, serviceBusy, waitingForService }
    public enum AttentionReason: Sendable, Equatable {
        /// Saved on this device, but the report can't go until the user acts or a new invitation arrives.
        case accessRequired, rejected, removed, deliveryUnconfirmed
        /// Saved on this device under another enrollment. It won't send unless the user releases it.
        case heldForEnrollment
        /// Not saved: the draft is still in the composer.
        case storageFull, invalidReport, notEnrolled, busy
        /// The save reported an error, so it may not have happened. The draft is still in the composer.
        case storageUnavailable
        /// Not saved: the enrollment changed after this draft opened. Open a new one, keeping the
        /// notes and image, and wait for a new Send.
        case enrollmentChanged
    }
    case sent
    case saved(SavedReason)
    case needsAttention(AttentionReason)
}

public struct EnrollmentRecord: Codable, Sendable {
    public var refreshToken: String?
    public var expiresAt: Date?
    public var enrolled: Bool
    public var notice: AccessState
    /// Random local identity, minted on each redemption. Refresh, expiry and revocation keep it, because
    /// capture stays allowed. Disconnect clears it. Never on the wire.
    public var enrollmentRef: String?
    /// Why the last redemption's reply failed local validation: a closed reason, never response text.
    /// Optional, so records from older SDKs decode and older SDKs ignore it.
    public var responseRejection: String?
    public init(refreshToken: String? = nil, expiresAt: Date? = nil, enrolled: Bool = false, notice: AccessState = .disconnected, enrollmentRef: String? = nil, responseRejection: String? = nil) {
        self.responseRejection = responseRejection
        self.refreshToken = refreshToken; self.expiresAt = expiresAt; self.enrolled = enrolled; self.notice = notice; self.enrollmentRef = enrollmentRef
    }
}

/// `code` is `stale-release`, `not-enrolled` or nil. `released` doesn't mean delivered.
public struct HeldReleaseResult: Sendable, Equatable {
    public let released: Int
    public let remaining: Int
    public let failed: Int
    public let code: String?
    public init(released: Int, remaining: Int, failed: Int, code: String? = nil) {
        self.released = released; self.remaining = remaining; self.failed = failed; self.code = code
    }
}
public struct HeldClearResult: Sendable, Equatable {
    public let cleared: Int
    public let remaining: Int
    public let failed: Int
    /// `stale-release` when the token wasn't the current one, so nothing was removed. Otherwise nil.
    public let code: String?
    public init(cleared: Int, remaining: Int, failed: Int, code: String? = nil) {
        self.cleared = cleared; self.remaining = remaining; self.failed = failed; self.code = code
    }
}

public struct QueuedFeedback: Codable, Sendable {
    public let feedback: ReviewedFeedback
    public var attempts: Int
    public var nextAttemptAt: Date
    public var blocked: Bool
    /// The enrollment this was saved under, beside the report and never inside it. A ref, or `unbound`
    /// for a report from an older SDK first seen with no enrollment. Nil means not settled yet.
    public var enrollmentRef: String?
    /// Fenced: `blocked` is set so an older SDK skips it, and this tells it apart from a real rejection.
    public var heldForEnrollment: Bool
    public init(feedback: ReviewedFeedback, attempts: Int = 0, nextAttemptAt: Date = .distantPast, blocked: Bool = false,
                enrollmentRef: String? = nil, heldForEnrollment: Bool = false) {
        self.feedback = feedback; self.attempts = attempts; self.nextAttemptAt = nextAttemptAt; self.blocked = blocked
        self.enrollmentRef = enrollmentRef; self.heldForEnrollment = heldForEnrollment
    }
    private enum CodingKeys: String, CodingKey { case feedback, attempts, nextAttemptAt, blocked, enrollmentRef, heldForEnrollment }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        feedback = try c.decode(ReviewedFeedback.self, forKey: .feedback)
        attempts = try c.decode(Int.self, forKey: .attempts)
        nextAttemptAt = try c.decode(Date.self, forKey: .nextAttemptAt)
        blocked = try c.decode(Bool.self, forKey: .blocked)
        enrollmentRef = try c.decodeIfPresent(String.self, forKey: .enrollmentRef)
        heldForEnrollment = try c.decodeIfPresent(Bool.self, forKey: .heldForEnrollment) ?? false
    }
}

private final class RegexCache: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: NSRegularExpression] = [:]

    func regex(for pattern: String) -> NSRegularExpression? {
        lock.lock()
        if let cached = entries[pattern] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        guard let compiled = try? NSRegularExpression(pattern: pattern) else { return nil }
        lock.lock()
        if let existing = entries[pattern] {
            lock.unlock()
            return existing
        }
        entries[pattern] = compiled
        lock.unlock()
        return compiled
    }
}
private let regexCache = RegexCache()

// ISO8601DateFormatter is documented as thread-safe once configured.
nonisolated(unsafe) private let isoDateFormatter = ISO8601DateFormatter()
nonisolated(unsafe) let isoFractionalDateFormatter: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
}()

private let redactURLRegex = try! NSRegularExpression(pattern: #"(?i)\b(?:https?://|www\.)\S+"#)
// Consume whole local runs, including those without a domain. Retrying at every dot is quadratic.
let sharedEmailRegex = try! NSRegularExpression(pattern: #"(?i)\b[A-Z0-9._%+-]++(@[A-Z0-9.-]+\.[A-Z]{2,}\b)?"#)
// Run the original unquoted headers first. An outer assignment such as
// passwd=password: Basic value could otherwise swallow the inner label.
// Stop at a nested secret, masking the prefix without swallowing the next header or path.
private enum AuthPatterns {
    static let header = #"\b(?:token|password|secret|api[_-]?key|authorization|cookie)\s*+[:=]"#
    // Keys match anywhere in a word, as in refresh_token or clientSecret. Only the final rule takes the bounded
    // prefix too: trying it inside a lookahead exceeds the match limit of some regex engines on long text.
    // The lookahead changes no match. It skips identifiers that no colon or equals sign follows.
    static let prefix = #"(?:\b(?=[A-Za-z0-9_-]{5,45}+["']?\s*+[:=])[A-Za-z0-9_-]{0,32})?"#
    static let keys = "token|password|secret|api[_-]?key|authorization|cookie|passwd|invitation"
    static let assignment = #"(?:\#(keys)|session[_-]?key)["']?\s*+[:=]"#
    static let local = #"(?:\bfile://|[A-Z]:\\|/(?:Users|home|private|var/folders|var/mobile)/)"#
    static let nextSecret = #"(?:\bBearer\s|\#(assignment)|\#(local))"#
    static let scheme = #"["']?(?:Bearer|Basic)\s++"#
    // An empty scheme must leave the following header alone. A prefixed key ends the credential instead.
    static let credential = #"(?![^\s,;]*?(?:\bBearer\s|\b(?:\#(keys))["']?\s*+[:=]|\#(local)))(?!\#(assignment))[^\s,;]+?(?=\#(assignment)|[\s,;]|$)"#
    static let quotedBearer = #"(["'])Bearer\s++[^\s,;"']+\1(?=,\s*\1[^"',\r\n]*\1\s*+:)"#
    static let chain = #"(?:\bBearer\s++|\#(assignment)\s++(?:["']?Basic\s++)?)\#(credential)"#
    static let plain = #"(?:[^\s,;]*?\#(chain)|[^\s,;]+)"#
    static let bareBearer = #"\bBearer\s++(?:\S*?\#(chain)|\S+)"#
    static let fieldValue = #"\#(prefix)\#(assignment)\s*+(?:\#(scheme)\#(credential)|\#(plain))"#

    static func headers(telemetry: Bool) -> NSRegularExpression {
        let guardPattern = telemetry
            ? #"(?![^\s,;]*?(?:\bBearer\s|\#(header))|\S*?(?:[A-Z]:\\|/(?:Users|home|private|var/folders|var/mobile)/))"#
            : #"(?![^\s,;]*?(?:\bBearer\s|\#(header)|[A-Z]:\\|/(?:Users|home)/))"#
        let headerValue = #"\#(header)\s*+(?:\#(scheme)\#(guardPattern)(?!\#(nextSecret))[^\s,;]+?(?=\#(nextSecret)|[\s,;]|$)|\#(plain))"#
        return try! NSRegularExpression(pattern: #"(?i)\#(quotedBearer)|\#(bareBearer)|\#(headerValue)"#)
    }
}
let scrubAuthRegex = AuthPatterns.headers(telemetry: true)
private let redactAuthRegex = AuthPatterns.headers(telemetry: false)
let secretFieldRegex = try! NSRegularExpression(pattern: "(?i)" + AuthPatterns.fieldValue)
private let redactCredentialRegex = try! NSRegularExpression(pattern: #"\b(?:gh[pousr]_[A-Za-z0-9_]+|sk-[A-Za-z0-9_-]+|eyJ[A-Za-z0-9_.-]{20,})\b"#)
private let redactPathRegex = try! NSRegularExpression(pattern: #"(?:[A-Z]:\\|/(?:Users|home)/|(?i:/(?:private|var/folders|var/mobile)/))\S+"#)

@inline(__always)
func isLowerHexByte(_ b: UInt8) -> Bool {
    (b >= 48 && b <= 57) || (b >= 97 && b <= 102)
}

@inline(__always)
private func isAnyHexByte(_ b: UInt8) -> Bool {
    (b >= 48 && b <= 57) || (b >= 65 && b <= 70) || (b >= 97 && b <= 102)
}

@inline(__always)
private func isUUIDv4(_ utf8: String.UTF8View, lowercaseOnly: Bool) -> Bool {
    guard utf8.count == 36 else { return false }
    var i = 0
    for b in utf8 {
        switch i {
        case 8, 13, 18, 23:
            if b != 45 { return false }
        case 14:
            if b != 52 { return false } // '4'
        case 19:
            let valid = b == 56 || b == 57 || b == 97 || b == 98 || (!lowercaseOnly && (b == 65 || b == 66))
            if !valid { return false }
        default:
            if lowercaseOnly ? !isLowerHexByte(b) : !isAnyHexByte(b) { return false }
        }
        i += 1
    }
    return true
}

@inline(__always)
private func isIncidentTimestampFormat(_ utf8: String.UTF8View) -> Bool {
    let n = utf8.count
    guard n == 20 || (n >= 22 && n <= 24) else { return false }
    var i = 0
    for b in utf8 {
        if i == 4 || i == 7 {
            if b != 45 { return false } // '-'
        } else if i == 10 {
            if b != 84 { return false } // 'T'
        } else if i == 13 || i == 16 {
            if b != 58 { return false } // ':'
        } else if i == n - 1 {
            if b != 90 { return false } // 'Z'
        } else if i == 19 {
            if b != 46 { return false } // '.'
        } else {
            if b < 48 || b > 57 { return false }
        }
        i += 1
    }
    return true
}

func matches(_ value: String, _ pattern: String) -> Bool {
    let utf8 = value.utf8
    switch pattern {
    case "^[a-z0-9-]{1,60}$":
        let n = utf8.count
        guard n >= 1 && n <= 60 else { return false }
        return utf8.allSatisfy { ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 45 }
    case "^[a-z0-9-]{1,32}$":
        let n = utf8.count
        guard n >= 1 && n <= 32 else { return false }
        return utf8.allSatisfy { ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 45 }
    case "^[a-f0-9]{7,40}$":
        let n = utf8.count
        guard n >= 7 && n <= 40 else { return false }
        return utf8.allSatisfy(isLowerHexByte)
    case "^[0-9a-f]{32}$":
        return utf8.count == 32 && utf8.allSatisfy(isLowerHexByte)
    case "^[0-9a-f]{16}$":
        return utf8.count == 16 && utf8.allSatisfy(isLowerHexByte)
    case "^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-4[0-9A-Fa-f]{3}-[89aAbB][0-9A-Fa-f]{3}-[0-9A-Fa-f]{12}$":
        return isUUIDv4(utf8, lowercaseOnly: false)
    case "^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$":
        return isUUIDv4(utf8, lowercaseOnly: true)
    case "^[a-zA-Z0-9_-]{1,64}$", "^[A-Za-z0-9_-]{1,64}$":
        let n = utf8.count
        guard n >= 1 && n <= 64 else { return false }
        return utf8.allSatisfy(isBase64URLByte)
    case "^[A-Za-z0-9_-]{43}$":
        return utf8.count == 43 && utf8.allSatisfy(isBase64URLByte)
    case "^[A-Za-z0-9._-]{1,32}$":
        let n = utf8.count
        guard n >= 1 && n <= 32 else { return false }
        return utf8.allSatisfy { isBase64URLByte($0) || $0 == 46 }
    case "^[A-Za-z0-9._+-]{1,40}$":
        let n = utf8.count
        guard n >= 1 && n <= 40 else { return false }
        return utf8.allSatisfy { isBase64URLByte($0) || $0 == 46 || $0 == 43 }
    case "^[A-Za-z][A-Za-z0-9_./-]{0,127}$":
        let n = utf8.count
        guard n >= 1 && n <= 128, let first = utf8.first,
              (first >= 65 && first <= 90) || (first >= 97 && first <= 122) else { return false }
        return utf8.allSatisfy { isBase64URLByte($0) || $0 == 46 || $0 == 47 }
    case "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\\.[0-9]{1,3})?Z$":
        return isIncidentTimestampFormat(utf8)
    default:
        break
    }
    guard let regex = regexCache.regex(for: pattern) else { return false }
    let fullLength = value.utf16.count
    let range = regex.rangeOfFirstMatch(in: value, options: [], range: NSRange(location: 0, length: fullLength))
    return range.location == 0 && range.length == fullLength
}

func digest(_ data: Data) -> String {
    let hash = SHA256.hash(data: data)
    return String(unsafeUninitializedCapacity: 64) { buf in
        var out = 0
        for byte in hash {
            buf[out] = hexDigits[Int(byte >> 4)]
            buf[out + 1] = hexDigits[Int(byte & 0x0F)]
            out += 2
        }
        return 64
    }
}

@inline(__always)
func int64DecimalDigits(_ value: Int64) -> Int {
    var n = value
    var count = 1
    if n < 0 {
        count += 1
        if n == Int64.min { return 20 }
        n = -n
    }
    while n >= 10 {
        n /= 10
        count += 1
    }
    return count
}

@inline(__always)
func daysInGregorianMonth(year: Int, month: Int) -> Int {
    switch month {
    case 2:
        return (year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)) ? 29 : 28
    case 4, 6, 9, 11:
        return 30
    default:
        return 31
    }
}

/// Days since 1970-01-01 in the proleptic Gregorian calendar (Howard Hinnant's `days_from_civil`).
@inline(__always)
func daysFromCivil(year: Int, month: Int, day: Int) -> Int64 {
    let y = Int64(month <= 2 ? year - 1 : year)
    let era = (y >= 0 ? y : y - 399) / 400
    let yoe = y - era * 400
    let m = Int64(month)
    let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + Int64(day) - 1
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
    return era * 146_097 + doe - 719_468
}

/// Proleptic Gregorian `(year, month, day)` from days since 1970-01-01 (`civil_from_days`).
@inline(__always)
func civilFromDays(_ days: Int64) -> (year: Int, month: Int, day: Int) {
    let z = days + 719_468
    let era = (z >= 0 ? z : z - 146_096) / 146_097
    let doe = z - era * 146_097
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365
    let y = yoe + era * 400
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
    let mp = (5 * doy + 2) / 153
    let day = Int(doy - (153 * mp + 2) / 5 + 1)
    let month = Int(mp < 10 ? mp + 3 : mp - 9)
    let year = Int(y + (month <= 2 ? 1 : 0))
    return (year, month, day)
}

/// Formats a `Date` as UTC ISO-8601 (`YYYY-MM-DDTHH:MM:SSZ` or `YYYY-MM-DDTHH:MM:SS.mmmZ`) using
/// pure proleptic Gregorian arithmetic for `1582-10-15T00:00:01Z..9999-12-31T23:59:58Z`, matching
/// `ISO8601DateFormatter` rounding and falling back at historical/tie boundaries.
func formatUTCISO8601(_ date: Date, fractionalMillis: Bool) -> String? {
    let t = date.timeIntervalSince1970
    guard t.isFinite, t >= -12_219_292_799.0, t <= 253_402_300_798.0 else { return nil }
    let scaled = t * 1000.0
    let nearest = scaled.rounded(.toNearestOrEven)
    // Fall back near half-millisecond ties so ICU reference-date rounding matches 100%.
    if abs(scaled - nearest) >= 0.499 { return nil }
    let totalMs = Int64(nearest)
    let totalSec = totalMs >= 0 ? (totalMs / 1000) : ((totalMs - 999) / 1000)
    let ms = Int(totalMs - totalSec * 1000)
    let days = totalSec >= 0 ? (totalSec / 86_400) : ((totalSec - 86_399) / 86_400)
    let secOfDay = Int(totalSec - days * 86_400)

    let (year, month, day) = civilFromDays(days)
    let hour = secOfDay / 3600
    let rem = secOfDay - hour * 3600
    let minute = rem / 60
    let second = rem - minute * 60

    let len = fractionalMillis ? 24 : 20
    return String(unsafeUninitializedCapacity: len) { buf in
        buf[0] = UInt8(48 + year / 1000)
        buf[1] = UInt8(48 + (year / 100) % 10)
        buf[2] = UInt8(48 + (year / 10) % 10)
        buf[3] = UInt8(48 + year % 10)
        buf[4] = 45 // '-'
        buf[5] = UInt8(48 + month / 10)
        buf[6] = UInt8(48 + month % 10)
        buf[7] = 45 // '-'
        buf[8] = UInt8(48 + day / 10)
        buf[9] = UInt8(48 + day % 10)
        buf[10] = 84 // 'T'
        buf[11] = UInt8(48 + hour / 10)
        buf[12] = UInt8(48 + hour % 10)
        buf[13] = 58 // ':'
        buf[14] = UInt8(48 + minute / 10)
        buf[15] = UInt8(48 + minute % 10)
        buf[16] = 58 // ':'
        buf[17] = UInt8(48 + second / 10)
        buf[18] = UInt8(48 + second % 10)
        if fractionalMillis {
            buf[19] = 46 // '.'
            buf[20] = UInt8(48 + ms / 100)
            buf[21] = UInt8(48 + (ms / 10) % 10)
            buf[22] = UInt8(48 + ms % 10)
            buf[23] = 90 // 'Z'
        } else {
            buf[19] = 90 // 'Z'
        }
        return len
    }
}

func iso(_ date: Date) -> String {
    formatUTCISO8601(date, fractionalMillis: false) ?? isoDateFormatter.string(from: date)
}

@inline(__always)
func asciiDigit(_ b: UInt8) -> Int? {
    b >= 48 && b <= 57 ? Int(b - 48) : nil
}

/// Parses the 19-byte ASCII prefix `YYYY-MM-DDTHH:MM:SS` with basic month/day/time bounds.
@inline(__always)
func parseISO8601DateTimePrefix(_ buf: UnsafeBufferPointer<UInt8>) -> (year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int)? {
    guard buf.count >= 19,
          let y0 = asciiDigit(buf[0]), let y1 = asciiDigit(buf[1]), let y2 = asciiDigit(buf[2]), let y3 = asciiDigit(buf[3]),
          buf[4] == 45,
          let m0 = asciiDigit(buf[5]), let m1 = asciiDigit(buf[6]),
          buf[7] == 45,
          let d0 = asciiDigit(buf[8]), let d1 = asciiDigit(buf[9]),
          buf[10] == 84,
          let h0 = asciiDigit(buf[11]), let h1 = asciiDigit(buf[12]),
          buf[13] == 58,
          let min0 = asciiDigit(buf[14]), let min1 = asciiDigit(buf[15]),
          buf[16] == 58,
          let s0 = asciiDigit(buf[17]), let s1 = asciiDigit(buf[18])
    else { return nil }
    let month = m0 * 10 + m1, day = d0 * 10 + d1
    let hour = h0 * 10 + h1, minute = min0 * 10 + min1, second = s0 * 10 + s1
    guard month >= 1 && month <= 12, day >= 1, hour <= 23, minute <= 59, second <= 59 else { return nil }
    return (y0 * 1000 + y1 * 100 + y2 * 10 + y3, month, day, hour, minute, second)
}

/// Pure-ASCII fast path for strict internet ISO-8601 dates (`YYYY-MM-DDTHH:MM:SS(.f+)?(Z|[+-]HH:MM)`)
/// in `1583..9999` (exact Gregorian calendar). Returns `nil` to delegate historical, lenient-overflow,
/// or exotic formats to `ISO8601DateFormatter`.
private func parseStrictGregorianISO8601(_ buf: UnsafeBufferPointer<UInt8>) -> Date? {
    let n = buf.count
    guard n >= 20, let p = parseISO8601DateTimePrefix(buf),
          p.year >= 1583, p.day <= daysInGregorianMonth(year: p.year, month: p.month) else { return nil }
    let year = p.year, month = p.month, day = p.day, hour = p.hour, minute = p.minute, second = p.second

    var pos = 19
    var millis = 0
    if pos < n && buf[pos] == 46 { // '.'
        pos += 1
        var fracDigits = 0
        while pos < n, let d = asciiDigit(buf[pos]) {
            if fracDigits == 0 { millis += d * 100 }
            else if fracDigits == 1 { millis += d * 10 }
            else if fracDigits == 2 { millis += d }
            fracDigits += 1
            pos += 1
        }
        guard fracDigits >= 1 && fracDigits <= 9 else { return nil }
    }

    let tzOffsetSeconds: Int64
    guard pos < n else { return nil }
    let tzByte = buf[pos]
    if tzByte == 90 { // 'Z'
        guard pos + 1 == n else { return nil }
        tzOffsetSeconds = 0
    } else if tzByte == 43 || tzByte == 45 { // '+' or '-'
        guard pos + 6 == n,
              let tzh0 = asciiDigit(buf[pos + 1]), let tzh1 = asciiDigit(buf[pos + 2]),
              buf[pos + 3] == 58,
              let tzm0 = asciiDigit(buf[pos + 4]), let tzm1 = asciiDigit(buf[pos + 5])
        else { return nil }
        let tzh = tzh0 * 10 + tzh1
        let tzm = tzm0 * 10 + tzm1
        guard tzh <= 23 && tzm <= 59 else { return nil }
        let mag = Int64(tzh * 3600 + tzm * 60)
        tzOffsetSeconds = tzByte == 43 ? mag : -mag
    } else {
        return nil
    }

    let seconds = daysFromCivil(year: year, month: month, day: day) * 86_400 + Int64(hour * 3600 + minute * 60 + second) - tzOffsetSeconds
    return Date(timeIntervalSince1970: Double(seconds) + Double(millis) / 1000.0)
}

// Enrollment deadlines must consume the whole string and name an actual calendar instant.
func parseDeadline(_ value: String) -> Date? {
    var copy = value
    return copy.withUTF8 { parseStrictGregorianISO8601($0) }
}

func parseDate(_ value: String) -> Date? {
    if let date = parseDeadline(value) { return date }
    if value.utf8.contains(46), let fractional = isoFractionalDateFormatter.date(from: value) {
        return fractional
    }
    return isoDateFormatter.date(from: value)
}

// Repeated edits in the middle of a large NSMutableString move its suffix for every match.
// Build long results in one forward pass. Only email runs with a domain need replacement.
@discardableResult
func applyRedaction(_ regex: NSRegularExpression, _ replacement: String, to text: NSMutableString) -> Bool {
    let range = NSRange(location: 0, length: text.length)
    if text.length <= 4096 && regex !== sharedEmailRegex {
        return regex.replaceMatches(in: text, range: range, withTemplate: replacement) > 0
    }
    var start = 0
    let result = NSMutableString()
    regex.enumerateMatches(in: text as String, range: range) { match, _, _ in
        guard let match, regex !== sharedEmailRegex || match.range(at: 1).location != NSNotFound else { return }
        if start < match.range.location {
            result.append(text.substring(with: NSRange(location: start, length: match.range.location - start)))
        }
        result.append(replacement)
        start = NSMaxRange(match.range)
    }
    guard start > 0 else { return false }
    if start < text.length { result.append(text.substring(from: start)) }
    text.setString(result as String)
    return true
}

func redact(_ text: String) -> String {
    guard !text.isEmpty else { return text }
    let triggers = scanSensitiveTriggers(text, telemetry: false)
    guard triggers.hasFileScheme || triggers.hasURL || triggers.hasEmail || triggers.checkAuth || triggers.hasTokenPrefix || triggers.hasPath else { return text }

    let mutable = NSMutableString(string: text)
    var changed = false
    @inline(__always) func apply(_ regex: NSRegularExpression, _ replacement: String) {
        if applyRedaction(regex, replacement, to: mutable) { changed = true }
    }
    if triggers.hasURL { apply(redactURLRegex, "[url]") }
    if triggers.hasEmail { apply(sharedEmailRegex, "[email]") }
    if triggers.checkAuth { apply(redactAuthRegex, "[redacted]") }
    if triggers.hasTokenPrefix { apply(redactCredentialRegex, "[credential]") }
    if triggers.hasFileScheme { apply(scrubFileRegex, "[path]") }
    if triggers.hasPath { apply(redactPathRegex, "[path]") }
    if triggers.checkAuth { apply(secretFieldRegex, "[redacted]") }
    return changed ? (mutable as String) : text
}
