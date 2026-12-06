import Foundation
#if canImport(ClubhouseTransport)
import ClubhouseTransport
#endif

/// Shared wire-value decoding, independent of connection and image ownership.
nonisolated enum CompanionTimestamp {
    /// Desktop timestamps are milliseconds since 1970, or ISO 8601 strings. Zero means unknown.
    static func date(from value: AnnexJSON) -> Date? {
        switch value {
        case .integer(let ms) where ms > 0: Date(timeIntervalSince1970: Double(ms) / 1000)
        case .number(let ms) where ms > 0: Date(timeIntervalSince1970: ms / 1000)
        case .string(let text): try? Date(text, strategy: .iso8601)
        default: nil
        }
    }
}

extension CompanionContentRoots {
    /// Each snapshot replaces content eligibility hints, including archived snapshots.
    nonisolated static func from(snapshot: AnnexJSON, windows: Bool) -> Self {
        .init(paths: snapshot["contentRoots"].arrayValue.prefix(16).compactMap { $0.string.flatMap { $0.isEmpty ? nil : $0 } },
              windows: windows, anyPath: snapshot["contentAnyPath"].boolValue)
    }
}
