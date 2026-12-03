import XCTest
@testable import CompanionDomain

final class CompanionContentMetadataTests: XCTestCase {
    func testPartialPreviewKeepsLoadedAndTotalSizesDistinct() {
        let content = CompanionContent(kind: "text", name: "main.swift", size: 2000, text: "é\r\n", truncated: true)
        XCTAssertEqual(content.loadedBytes, 4)
        XCTAssertTrue(content.sizeLabel.contains("4 bytes loaded"))
        XCTAssertTrue(content.sizeLabel.contains("total"))
        XCTAssertTrue(content.sizeLabel.contains("Partial preview"))
        XCTAssertEqual(content.typeLabel, "SWIFT")
    }
    func testUnknownTotalNeverClaimsOriginalSize() {
        let content = CompanionContent(kind: "image", name: "image", bytes: Data([1, 2, 3]))
        XCTAssertTrue(content.sizeLabel.contains("preview"))
        XCTAssertEqual(content.typeLabel, "Image")
        XCTAssertEqual(CompanionContent(kind: "other", name: "file").sizeLabel, "Size unavailable")
    }
    func testMetadataOnlyTooLargeHasTotalAndLimit() {
        let content = CompanionContent(kind: "pdf", name: "large.pdf", size: 9 * 1024 * 1024, tooLarge: true)
        XCTAssertNil(content.loadedBytes)
        XCTAssertTrue(content.sizeLabel.contains("8 MiB"))
        XCTAssertFalse(content.sizeLabel.contains("loaded"))
    }
    @MainActor func testResolvedFilePreservesDeclaredSizeWhenPayloadHasNone() async throws {
        let content = try await CompanionContentReference.open(link: "file.txt", hostName: "Sample Mac", resolve: { _ in
            .file(path: "/project/file.txt", name: "file.txt", kind: "text", size: 4000)
        }, load: { _ in .init(kind: "text", name: "file.txt", text: "prefix", truncated: true) })
        XCTAssertEqual(content.size, 4000)
        XCTAssertEqual(content.loadedBytes, 6)
    }
}
