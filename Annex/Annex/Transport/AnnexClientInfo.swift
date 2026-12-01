import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Display-only wire metadata. Never include identity, device names or source revisions.
nonisolated enum AnnexClientInfo {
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

    static func currentHeader() async -> String {
        #if canImport(UIKit)
        let isPad = await MainActor.run { UIDevice.current.userInterfaceIdiom == .pad }
        #else
        let isPad = false
        #endif
        // Same bundle fields as CompanionBuildInfo; transport cannot depend on CompanionDomain.
        return header(version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                      build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String, isPad: isPad)
    }
}
