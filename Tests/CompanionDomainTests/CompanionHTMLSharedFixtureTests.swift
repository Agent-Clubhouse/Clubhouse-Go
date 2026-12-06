import Foundation
import Testing
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
@testable import CompanionDomain

@Suite struct CompanionHTMLSharedFixtureTests {
    @Test func everySharedFixtureIsPinnedAndAcceptedAsDataWithinTheSourceBudget() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/HTMLPreview")
        let provenance = try JSONDecoder().decode(Provenance.self, from: Data(contentsOf: root.appendingPathComponent("SOURCE.json")))
        #expect(provenance.commit == "b515840c2690c2ab655f6e391ae2834b1d9582a9")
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
    @Test func releaseDemoContainsOnlyTheFourPinnedBenignPages() throws {
        let names = Set(["a-cdn-chart.html", "b-web-font-image.html", "c-inline-report.html", "d-agent-dashboard.html"])
        #expect(Set(CompanionHTMLSamplePages.sources.keys) == names)
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/HTMLPreview")
        for name in names {
            let source = try #require(CompanionHTMLSamplePages.sources[name])
            #expect(Data(source.utf8) == (try Data(contentsOf: root.appendingPathComponent(name))))
        }
    }
    private struct Provenance: Decodable {
        struct File: Decodable { let path: String; let sha256: String }
        let commit: String
        let files: [File]
    }
}
