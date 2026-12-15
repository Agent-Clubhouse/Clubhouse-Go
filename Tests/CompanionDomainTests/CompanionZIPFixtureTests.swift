import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Testing
import ClubhouseTransport
@testable import CompanionDomain

@Suite struct CompanionZIPFixtureTests {
    private var directory: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/AnnexContract") }
    private func fixture() throws -> AnnexJSON {
        try JSONDecoder().decode(AnnexJSON.self, from: Data(contentsOf: directory.appendingPathComponent("received-artifact-previews-v1.json")))
    }
    @Test func publishedFixtureProvenanceAndCapabilityArePinned() throws {
        // This fixture is now published on desktop main with the canonical suite;
        // the earlier contract-only branch's per-file sidecar was retired by sync.
        let source = try JSONDecoder().decode(AnnexJSON.self, from: Data(contentsOf: directory.appendingPathComponent("SOURCE.json")))
        let data = try Data(contentsOf: directory.appendingPathComponent("received-artifact-previews-v1.json"))
        #expect(source["commit"]?.string == "3d00d9edfef89e709eadb9aa3f1a0583b05fffa6")
        #expect(source["path"]?.string == "test/fixtures/annex-mobile")
        #expect(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == "6c39ba2cf6e5622d6d546e18afc071d7cf7c273262fc5d6180841f6b3907a270")
        let fixture = try fixture()
        guard case .object(var full) = try ContractFixtures.body("capabilities.json") else { Issue.record("Missing base capabilities"); return }
        full["richContent"] = try #require(fixture["capabilities"]?["richContent"])
        let capability = try AnnexJSON.object(full).decode(AnnexCapabilities.self)
        #expect(capability.supportsZIPListing)
        #expect(capability.richContent?.zipListing?.caps == .v1)
        full["richContent"] = try #require(fixture["legacyCapabilities"]?["richContent"])
        let legacy = try AnnexJSON.object(full).decode(AnnexCapabilities.self)
        #expect(!legacy.supportsZIPListing)
    }
    @Test func everyPublishedZIPBodyOnBothSurfacesDecodesOrRefusesWithoutReadingArchiveBytes() throws {
        let fixture = try fixture()
        guard case .array(let cases)? = fixture["zipCases"] else { Issue.record("Missing ZIP matrix"); return }
        var names = Set<String>()
        for item in cases {
            let name = try #require(item["name"]?.string); names.insert(name)
            for surface in ["response", "artifactResponse"] {
                let response = try #require(item[surface]); let body = try #require(response["json"])
                #expect(throws: (any Error).self) { try CompanionZIPListing(json: body, capabilityAvailable: false) }
                if response["status"]?.integer == 200 {
                    let listing = try CompanionZIPListing(json: body, capabilityAvailable: true, advertisedCaps: .v1)
                    #expect(listing.entryCount == body["entryCount"]?.integer)
                    #expect(listing.truncated == (body["truncated"] == .bool(true)))
                    if name == "traversal-names" {
                        #expect(listing.entries.map(\.name) == ["../outside.txt", "/absolute.txt", #"C:\not-a-destination.txt"#])
                    }
                    if name == "oversized-listed-count" { #expect(listing.entries.count == 1000); #expect(listing.entryCount == 1001); #expect(listing.truncated) }
                } else {
                    #expect(response["status"]?.integer == 422)
                    #expect(body["error"]?.string == "zip_preview_unavailable")
                    #expect(["malformed", "zip64_unsupported", "bounds_exceeded", "encrypted"].contains(body["reason"]?.string ?? ""))
                    #expect(throws: (any Error).self) { try CompanionZIPListing(json: body, capabilityAvailable: true) }
                }
            }
            // source.base64 stays inert JSON. The phone never decodes, opens or extracts it.
        }
        #expect(names == ["regular", "traversal-names", "oversized-listed-count", "malformed", "zip64", "over-directory-count", "encrypted", "compression-ratio"])
    }
}
