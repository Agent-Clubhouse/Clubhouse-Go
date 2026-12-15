import Foundation
import Testing
import AnnexTestSupport
@testable import ClubhouseTransport
@testable import CompanionDomain

/// The desktop's canonical fixtures (`Tests/Fixtures/AnnexContract/`, see scripts/sync-annex-fixtures.sh), through
/// the phone's real decoders, live service and store: what the user would see from the desktop's actual messages.
enum ContractFixtures {
    static let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Fixtures/AnnexContract", directoryHint: .isDirectory)
    static func json(_ name: String) throws -> AnnexJSON {
        try AnnexContractFixtureCache.shared.json(at: directory.appending(path: name))
    }
    static func body(_ name: String, _ key: String? = nil) throws -> AnnexJSON {
        let value = try json(name)
        let exchange = key.map { value[$0] } ?? value
        return exchange?["response"]?["body"] ?? .null
    }
    static func cases(_ name: String) throws -> [AnnexJSON] { (try json(name)["cases"]).arrayValue }
    static func files() throws -> [String] { (try json("index.json")["files"]).arrayValue.compactMap(\.string) }
    /// Event types repeat (five user_message fixtures). Pick the intended delivery by its stable message id.
    static func chatEvent(_ messageID: String) throws -> AnnexJSON {
        let events = try json("chat-events.json")["frames"].arrayValue.compactMap { $0["payload"]?["event"] }
            .filter { $0["data"]?["messageId"]?.string == messageID }
        #expect(events.count == 1, "Expected one fixture delivery for \(messageID)")
        return try #require(events.first)
    }
}
