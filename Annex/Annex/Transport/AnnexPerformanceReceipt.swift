import Foundation

/// Local-only numeric receipt. It is deliberately not Codable and never enters
/// wire keys, conversation persistence or an exported record. A separate local
/// ordinal type is the only join key accepted by the recorded schema.
nonisolated public final class AnnexPerformanceReceipt: Sendable, Equatable {
    public let ordinal: AnnexDiagnosticsLocalCorrelation
    public let receivedNanoseconds: UInt64, bytes: UInt64, decodeNanoseconds: UInt64
    let admissionEpoch: UInt64
    let owner: ObjectIdentifier
    nonisolated deinit {}
    public static func == (lhs: AnnexPerformanceReceipt, rhs: AnnexPerformanceReceipt) -> Bool {
        lhs === rhs
    }
    init(ordinal: AnnexDiagnosticsLocalCorrelation, receivedNanoseconds: UInt64, bytes: UInt64,
         decodeNanoseconds: UInt64, admissionEpoch: UInt64, owner: ObjectIdentifier) {
        self.ordinal = ordinal; self.receivedNanoseconds = receivedNanoseconds
        self.bytes = bytes; self.decodeNanoseconds = decodeNanoseconds
        self.admissionEpoch = admissionEpoch; self.owner = owner
    }
}

/// Minted monotonically by recorder admission, with no initializer taking a server
/// sequence/request ID. Decoding is used only by strict private-storage readers.
nonisolated public struct AnnexDiagnosticsLocalCorrelation: Codable, Hashable, Sendable {
    private let value: UInt64
    private init(value: UInt64) { self.value = value }
    public init(from decoder: Decoder) throws { value = try decoder.singleValueContainer().decode(UInt64.self) }
    public func encode(to encoder: Encoder) throws { var container = encoder.singleValueContainer(); try container.encode(value) }
    struct Mint: Sendable {
        private var counter: UInt64 = 0
        init() {}
        mutating func next() -> AnnexDiagnosticsLocalCorrelation {
            counter &+= 1
            return AnnexDiagnosticsLocalCorrelation(value: counter)
        }
    }
}
