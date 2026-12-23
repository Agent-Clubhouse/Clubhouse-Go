nonisolated extension Sequence where Element == UInt8 {
    /// Two lowercase hexadecimal digits for each byte. Digests, span IDs and cache keys use it, some of them once per
    /// row or event, so it avoids `String(format:)`, which costs about a microsecond for every byte.
    /// Inlinable, because callers in other modules would otherwise run it unspecialized, about ten times slower.
    @inlinable public var lowercaseHex: String {
        func digit(_ value: UInt8) -> UInt8 { value < 10 ? 48 + value : 87 + value }
        var digits: [UInt8] = []
        digits.reserveCapacity(underestimatedCount * 2)
        for byte in self {
            digits.append(digit(byte >> 4))
            digits.append(digit(byte & 15))
        }
        return String(decoding: digits, as: UTF8.self)
    }
}
