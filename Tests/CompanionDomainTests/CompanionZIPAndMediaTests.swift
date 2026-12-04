import Foundation
import Testing
@testable import CompanionDomain
import ClubhouseTransport

@Suite struct CompanionZIPAndMediaTests {
    private func entry(_ name: String, size: Int64 = 10, directory: Bool = false) -> AnnexJSON {
        .object(["name": .string(name), "compressedSize": .integer(5), "uncompressedSize": .integer(size), "isDirectory": .bool(directory)])
    }
    private func listing(_ entries: [AnnexJSON], count: Int64? = nil, truncated: Bool = false) -> AnnexJSON {
        .object(["kind": .string("zip"), "entries": .array(entries), "entryCount": .integer(count ?? Int64(entries.count)), "truncated": .bool(truncated), "caps": Self.caps])
    }
    private static let caps: AnnexJSON = .object(["maxEntries": .integer(1000), "maxDirectoryEntries": .integer(10000), "maxNameBytes": .integer(1024), "maxCentralDirectoryBytes": .integer(4194304), "maxTotalUncompressedBytes": .integer(1073741824), "maxCompressionRatio": .integer(1000)])
    @Test func testZIPRequiresCapabilityAndKeepsNamesInertAndUnnormalized() throws {
        let names = ["folder/", "folder/report.txt", "../escape.txt", "/absolute", "https://example.invalid", "folder/../other", "<script>alert(1)</script>"]
        let json = listing(names.map { entry($0) })
        #expect(throws: (any Error).self) { try CompanionZIPListing(json: json, capabilityAvailable: false) }
        let result = try CompanionZIPListing(json: json, capabilityAvailable: true)
        #expect(result.entries.map(\.name) == names)
        #expect(result.entries.map(\.id) == Array(names.indices))
        #expect(!(result.truncated))
        #expect(result.entries[1].depth == 1)
    }
    @Test func testZIPMalformedSizesCountsNamesAndBoundsRefuse() {
        let invalid: [AnnexJSON] = [
            .null, listing([entry("", size: 1)]), listing([entry("a", size: -1)]), listing([entry("bomb", size: 5001)]), listing([entry("zip64", size: Int64.max)]),
            listing([entry("a\0b")]), listing([entry(String(repeating: "a", count: 1025))]),
            listing([entry("a")], count: 0), listing([entry("a")], count: 2),
            listing(Array(repeating: entry("a"), count: CompanionZIPListing.maximumEntries + 1))
        ]
        for json in invalid { #expect(throws: (any Error).self) { try CompanionZIPListing(json: json, capabilityAvailable: true) } }
    }
    @Test func testZIPPartialListingAndDuplicatesAreExplicit() throws {
        let result = try CompanionZIPListing(json: listing([entry("a"), entry("a")], count: 3000, truncated: true), capabilityAvailable: true)
        #expect(result.entryCount == 3000); #expect(result.truncated)
        #expect(result.entries[0].id != result.entries[1].id)
    }
    @Test func testMediaRequiresKnownKindMIMEAndCompleteBoundedBytes() throws {
        let data = Data([0, 1, 2])
        let valid = CompanionContent(kind: "audio", name: "../../ignored", mimeType: "audio/wav", size: 3, bytes: data)
        #expect(try CompanionMediaPreview.payload(valid).fileExtension == "wav")
        var bad = valid
        bad.truncated = true; #expect(throws: (any Error).self) { try CompanionMediaPreview.payload(bad) }
        bad = valid; bad.tooLarge = true; #expect(throws: (any Error).self) { try CompanionMediaPreview.payload(bad) }
        bad = valid; bad.size = 4; #expect(throws: (any Error).self) { try CompanionMediaPreview.payload(bad) }
        bad = valid; bad.kind = "text"; #expect(throws: (any Error).self) { try CompanionMediaPreview.payload(bad) }
        bad = valid; bad.kind = "video"; #expect(throws: (any Error).self) { try CompanionMediaPreview.payload(bad) }
        bad = valid; bad.mimeType = "application/vnd.apple.mpegurl"; #expect(throws: (any Error).self) { try CompanionMediaPreview.payload(bad) }
        bad = valid; bad.bytes = Data(); #expect(throws: (any Error).self) { try CompanionMediaPreview.payload(bad) }
        bad = valid; bad.bytes = Data(count: CompanionContent.maximumPreviewBytes + 1); #expect(throws: (any Error).self) { try CompanionMediaPreview.payload(bad) }
        bad = valid; bad.size = nil; bad.bytes = Data(count: CompanionContent.maximumPreviewBytes)
        #expect(throws: Never.self) { try CompanionMediaPreview.payload(bad) }
    }
    @Test func testPartialPDFNeverGoesToPDFKit() {
        #expect(CompanionContent(kind: "pdf", name: "partial.pdf", bytes: Data([1]), truncated: true).pdfBytes == nil)
    }
}
