import Foundation

/// What one record may contribute to a feedback report's diagnostics excerpt. Framebriar's
/// `FeedbackDiagnostics` holds the excerpt itself: it checks every value again, then sizes and trims it.
nonisolated public enum AnnexFeedbackDiagnostics {
    public struct Fields: Sendable, Equatable {
        public var failure: String?
        public var numbers: [String: Double] = [:]
        public var identifiers: [String: String] = [:]
        /// Values left out because their name or content isn't allowed.
        public var dropped = 0
    }
    /// No aliases with ambiguous semantics (for example chunks -> count).
    private static let numbers: Set<String> = ["attempt", "backoffMs", "bytes", "requestBytes", "responseBytes", "connectMs", "tlsMs", "firstByteMs", "statusCode"]

    public static func fields(of record: AnnexDiagnosticRecord) -> Fields {
        var fields = Fields(failure: failure(record.failure))
        for (key, value) in record.measurements {
            guard numbers.contains(key), value.isFinite, value >= 0,
                  key != "statusCode" || (value.rounded() == value && (100...599).contains(value)) else { fields.dropped += 1; continue }
            fields.numbers[key] = value
        }
        for (key, value) in record.identifiers {
            let name: String? = switch AnnexDiagnosticIdentifier(rawValue: key) {
            case .connectionID: "connectionId"
            case .connectionAttemptID: "attemptId"
            default: nil
            }
            guard let name, let canonical = AnnexTelemetryHandshake.canonicalUUID(value) else { fields.dropped += 1; continue }
            fields.identifiers[name] = canonical.uuidString.lowercased()
        }
        return fields
    }

    /// The report contract's closed failure names.
    public static func failure(_ value: AnnexDiagnosticFailure) -> String? {
        switch value {
        case .none: nil
        case .timeout: "timeout"
        case .tls: "tls"
        case .dns: "dns"
        case .connection: "closed"
        case .tooLarge: "oversize"
        case .overflow: "overflow"
        case .busy: "busy"
        case .storage: "storage"
        case .trust, .identity, .authentication, .forbidden: "auth"
        case .invalidInput, .malformed, .unsupported, .conflict, .rejected: "protocol"
        case .cancelled, .abandoned: "cancelled"
        case .server: "server"
        case .offline: "offline"
        case .outcomeUnknown, .unknown: "unknown"
        }
    }
}
