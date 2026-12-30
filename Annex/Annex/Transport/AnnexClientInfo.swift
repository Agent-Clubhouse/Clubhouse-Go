import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Display-only wire metadata. Never include identity, device names or source revisions.
nonisolated public enum AnnexClientInfo {
    private static let cache = AnnexClientInfoLock(initialState: nil)
    static let headerName = "X-Clubhouse-Client"
    /// The approval reviews this app shows whole. The desktop holds back the content and answers of any other. It reads
    /// them from the WebSocket's query and from this header on a command.
    static let approvalFeaturesHeaderName = "X-Clubhouse-Approval-Features"
    static let approvalFeaturesQueryName = "approvalFeatures"
    static let approvalFeatures = "delete-review-mode,file-offer-review,grant-change-review"

    /// Five bounded ASCII values make the complete header smaller than 512 bytes.
    static func header(version: String?, build: String?, isPad: Bool, protocolVersion: Int = 1) -> String {
        let fields: [(String, String?)] = [
            ("app", "clubhouse-go"), ("version", version), ("build", build),
            ("platform", isPad ? "ipados" : "ios"),
            ("protocol", (1...1000).contains(protocolVersion) ? String(protocolVersion) : nil)
        ]
        return fields.compactMap { key, value in
            guard let value, (1...64).contains(value.utf8.count),
                  value.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
                      (48...57).contains($0) || [46, 95, 43, 45].contains($0) }) else { return nil }
            return "\(key)=\(value)"
        }.joined(separator: "; ")
    }

    /// Initialize before transports are created. Other callers use the iOS fallback.
    @MainActor public static func configure() {
        #if canImport(UIKit)
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        #else
        let isPad = false
        #endif
        _ = cachedHeader(using: cache) {
            return bundleHeader(isPad: isPad)
        }
    }

    static func cachedHeader(using cache: AnnexClientInfoLock, make: @Sendable () -> String) -> String {
        cache.withLock { value in
            if let value { return value }
            let result = make()
            value = result
            return result
        }
    }

    /// Synchronous on every request: no executor hop or suspension point.
    static func currentHeader() -> String {
        cachedHeader(using: cache) { bundleHeader(isPad: false) }
    }

    private static func bundleHeader(isPad: Bool) -> String {
        // Same bundle fields as CompanionBuildInfo; transport cannot depend on CompanionDomain.
        header(version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
               build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String, isPad: isPad)
    }
}

/// Tolerant, display-only metadata shared by headers and JSON records.
nonisolated public struct AnnexPeerClientInfo: Codable, Sendable, Equatable {
    public var app: String?
    public var version: String?
    public var build: String?
    public var platform: String?
    public var `protocol`: Int?
    private enum CodingKeys: String, CodingKey { case app, version, build, platform, `protocol` }
    private static func valid(_ value: String?) -> String? {
        guard let value, (1...64).contains(value.utf8.count), value.utf8.allSatisfy({
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [46,95,43,45].contains($0)
        }) else { return nil }
        return value
    }
    public init(from decoder: Decoder) throws {
        let c = try? decoder.container(keyedBy: CodingKeys.self)
        app = Self.valid(try? c?.decode(String.self, forKey: .app))
        version = Self.valid(try? c?.decode(String.self, forKey: .version))
        build = Self.valid(try? c?.decode(String.self, forKey: .build))
        platform = Self.valid(try? c?.decode(String.self, forKey: .platform))
        let number = try? c?.decode(Int.self, forKey: .protocol)
        self.protocol = number.flatMap { (1...1000).contains($0) ? $0 : nil }
    }
    public static func header(_ value: String?) -> Self? {
        guard let value, !value.isEmpty, value.utf8.count <= 512 else { return nil }
        var fields: [String: String] = [:]
        var seen = Set<String>()
        for part in value.components(separatedBy: "; ") {
            guard !part.contains(";"), !part.hasPrefix(" "), !part.hasPrefix("\t") else { return nil }
            let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { continue }
            let key = String(pair[0])
            if !seen.insert(key).inserted { fields[key] = nil } else { fields[key] = String(pair[1]) }
        }
        var object: [String: AnnexJSON] = fields.mapValues(AnnexJSON.string)
        if let raw = fields["protocol"], !raw.isEmpty, raw.utf8.allSatisfy({ (48...57).contains($0) }), let n = Int(raw) { object["protocol"] = .integer(Int64(n)) }
        return try? AnnexJSON.object(object).decode(Self.self)
    }
    /// The oldest desktop this app works with. It and every later release send their version and all the features the app relies on.
    static let oldestDesktop = (major: 0, minor: 43)
    /// A missing or unreadable version is an old one: desktops didn't send theirs before 0.43.0-beta.9. Betas count as their release.
    var isDesktopTooOld: Bool {
        let parts = (version ?? "").split(separator: ".").prefix(2).map { Int($0) ?? -1 }
        guard parts.count == 2, let major = parts.first, let minor = parts.last else { return true }
        return (major, minor) < Self.oldestDesktop
    }
    public var versionDisplay: String { "Version: \(version ?? "unknown") · Build: \(build ?? "unknown")" }
}
