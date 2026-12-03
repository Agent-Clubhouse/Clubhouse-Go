import Foundation

/// Published v1 rendering/central-directory budgets. The phone never parses ZIP bytes.
nonisolated public struct AnnexZIPListingCaps: Codable, Sendable, Equatable {
    public let maxEntries: Int
    public let maxDirectoryEntries: Int
    public let maxNameBytes: Int
    public let maxCentralDirectoryBytes: Int
    public let maxTotalUncompressedBytes: Int64
    public let maxCompressionRatio: Int
    public static let v1 = Self(maxEntries: 1000, maxDirectoryEntries: 10_000, maxNameBytes: 1024,
                               maxCentralDirectoryBytes: 4 * 1024 * 1024, maxTotalUncompressedBytes: 1024 * 1024 * 1024, maxCompressionRatio: 1000)
    public var isSupported: Bool {
        maxEntries > 0 && maxEntries <= Self.v1.maxEntries && maxDirectoryEntries >= maxEntries && maxDirectoryEntries <= Self.v1.maxDirectoryEntries &&
        maxNameBytes > 0 && maxNameBytes <= Self.v1.maxNameBytes && maxCentralDirectoryBytes > 0 && maxCentralDirectoryBytes <= Self.v1.maxCentralDirectoryBytes &&
        maxTotalUncompressedBytes > 0 && maxTotalUncompressedBytes <= Self.v1.maxTotalUncompressedBytes && maxCompressionRatio > 0 && maxCompressionRatio <= Self.v1.maxCompressionRatio
    }
}
