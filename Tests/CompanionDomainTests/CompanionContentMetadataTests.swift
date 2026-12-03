import Foundation
import Testing
@testable import CompanionDomain

@Suite struct CompanionContentMetadataTests {
    @Test func partialPreviewKeepsLoadedAndTotalSizesDistinct() {
        let content = CompanionContent(kind: "text", name: "main.swift", size: 2000, text: "é\r\n", truncated: true)
        #expect(content.loadedBytes == 4)
        #expect(content.sizeLabel.contains("4 bytes loaded"))
        #expect(content.sizeLabel.contains("total"))
        #expect(content.sizeLabel.contains("Partial preview"))
        #expect(content.typeLabel == "SWIFT")
    }
    @Test func unknownTotalNeverClaimsOriginalSize() {
        let content = CompanionContent(kind: "image", name: "image", bytes: Data([1, 2, 3]))
        #expect(content.sizeLabel.contains("preview"))
        #expect(content.typeLabel == "Image")
        #expect(CompanionContent(kind: "other", name: "file").sizeLabel == "Size unavailable")
    }
    @Test func metadataOnlyTooLargeHasTotalAndLimit() {
        let content = CompanionContent(kind: "pdf", name: "large.pdf", size: 9 * 1024 * 1024, tooLarge: true)
        #expect(content.loadedBytes == nil)
        #expect(content.sizeLabel.contains("8 MiB"))
        #expect(!content.sizeLabel.contains("loaded"))
    }
    @Test @MainActor func resolvedFilePreservesDeclaredSizeWhenPayloadHasNone() async throws {
        let content = try await CompanionContentReference.open(link: "file.txt", hostName: "Sample Mac", resolve: { _ in
            .file(path: "/project/file.txt", name: "file.txt", kind: "text", size: 4000)
        }, load: { _ in .init(kind: "text", name: "file.txt", text: "prefix", truncated: true) })
        #expect(content.size == 4000)
        #expect(content.loadedBytes == 6)
    }
}
