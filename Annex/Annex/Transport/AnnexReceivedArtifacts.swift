import Foundation

nonisolated public struct AnnexReceivedArtifactCapability: Decodable, Sendable {
    public let version: Int
    public let enabled: Bool
    public let listPath: String
    public let contentPath: String
    public let previewStagingMaxBytes: Int64
    public var isSupported: Bool {
        version == 1 && enabled && listPath == "/api/v1/mobile/artifacts" &&
        contentPath == "/api/v1/mobile/artifacts/{id}/content" && previewStagingMaxBytes > 0 && previewStagingMaxBytes <= 64 * 1024 * 1024
    }
}
