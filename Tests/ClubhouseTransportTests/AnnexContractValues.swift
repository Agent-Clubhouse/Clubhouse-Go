import Foundation
import Testing
import AnnexTestSupport
@testable import ClubhouseTransport

/// The desktop's canonical Annex mobile fixtures, vendored in `Tests/Fixtures/AnnexContract/` by
/// `scripts/sync-annex-fixtures.sh`. The desktop writes them from its real annex-server code, so these tests check
/// the phone against what the desktop actually sends and accepts, not against the phone's own fakes.
enum AnnexContract {
    static let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Fixtures/AnnexContract", directoryHint: .isDirectory)

    static func data(_ name: String) throws -> Data { try Data(contentsOf: directory.appending(path: name)) }
    static func json(_ name: String) throws -> AnnexJSON {
        try AnnexContractFixtureCache.shared.json(at: directory.appending(path: name))
    }
    /// Every fixture the desktop wrote, from its index.
    static func files() throws -> [String] { try json("index.json")["files"].list.compactMap(\.string) }
    /// The `cases` of a fixture file.
    static func cases(_ name: String) throws -> [AnnexJSON] { try json(name)["cases"].list }
    static func encode(_ value: AnnexJSON) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }
    /// The HTTP response a fixture recorded, as the transport's IO returns it.
    static func response(_ value: AnnexJSON?, retryAfter: Int? = nil) throws -> AnnexHTTPResponse {
        let status = Int(value?["status"]?.integer ?? 0)
        let body = value?["body"] ?? .null
        return AnnexHTTPResponse(status: status, data: body == .null ? Data() : try encode(body), retryAfter: retryAfter)
    }
}

extension Optional where Wrapped == AnnexJSON {
    var list: [AnnexJSON] { if case .array(let values)? = self { values } else { [] } }
    var keys: Set<String> { if case .object(let values)? = self { Set(values.keys) } else { [] } }
}
