import Foundation

extension AnnexCapabilities {
    nonisolated public struct HelperRouting: Decodable, Sendable, Equatable {
        public let version: Int
        public let path: String
        public let modes: [String]
        public let scopes: [String]
        public let quota: Bool
        public let commands: [String]
        public let difficulties: [String]
        public let levels: [String]?
        public let presetProviders: [String]?
        public let autoCandidates: [String]?
        public let lastResortCandidates: [String]?
        public let copilotAuto: Bool?
        public var presetLevels: [String] { levels ?? difficulties }
        public let reasons: [String]
        public let fallbacks: [String]
        public let cellStates: [String]
        public let autoOffReasons: [String]?
        public let skipped: [String]?
        public let quotaStates: [String]?
        public let unknownReasons: [String]?
        public let quotaSources: [String]?
        public var supportsPresets: Bool { version == 1 && modes.contains("preset") }
    }
}
