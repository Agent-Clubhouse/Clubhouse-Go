import Foundation
import Testing
import CryptoKit
@testable import CompanionDomain

@Suite struct CompanionHTMLSharedFixtureTests {
    @Test func everySharedFixtureIsPinnedAndAcceptedAsDataWithinTheSourceBudget() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/HTMLPreview")
        let provenance = try JSONDecoder().decode(Provenance.self, from: Data(contentsOf: root.appendingPathComponent("SOURCE.json")))
        #expect(provenance.commit == "659eb45026d37b8f9d9d15ef557a11cc877f2ecb")
        #expect(provenance.files.count == 18)
        for entry in provenance.files {
            let data = try Data(contentsOf: root.appendingPathComponent((entry.path as NSString).lastPathComponent))
            #expect(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == entry.sha256)
            if entry.path.hasSuffix(".html") {
                let source = try #require(String(data: data, encoding: .utf8))
                #expect(source.utf8.count <= CompanionHTMLPreviewPolicy.maximumSourceBytes)
                #expect(throws: Never.self) { try CompanionHTMLPreviewPolicy.document(source) }
                // Reading/filtering is inert. Engine enforcement belongs to native hosted/UI checks.
            }
        }
    }
    private struct Provenance: Decodable {
        struct File: Decodable { let path: String; let sha256: String }
        let commit: String
        let files: [File]
    }
}
