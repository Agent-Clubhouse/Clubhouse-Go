import Foundation
import os
#if canImport(UIKit)
import UIKit
#endif

/// Display-only wire metadata. Never include identity, device names or source revisions.
nonisolated public enum AnnexClientInfo {
    private static let cache = OSAllocatedUnfairLock<String?>(initialState: nil)
    static let headerName = "X-Clubhouse-Client"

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

    static func cachedHeader(using cache: OSAllocatedUnfairLock<String?>, make: @Sendable () -> String) -> String {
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
