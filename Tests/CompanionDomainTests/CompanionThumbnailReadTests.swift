import Foundation
import Testing
@testable import CompanionDomain

@MainActor @Suite struct CompanionThumbnailReadTests {
    @Test func oversizedMetadataSkipsThumbnailReadButFullPreviewStillReads() async throws {
        var reads = 0
        let resolve: (String) async throws -> CompanionLinkTarget = { _ in
            .file(path: "large.html", name: "large.html", kind: "text", size: 768 * 1024)
        }
        let load: (CompanionContentReference) async throws -> CompanionContent = { _ in
            reads += 1
            return .init(kind: "text", name: "large.html", size: 768 * 1024, text: "<p>Full preview</p>")
        }
        let thumbnail = try await CompanionContentReference.open(link: "large.html", hostName: "Desktop",
            maximumFileBytes: 512 * 1024, resolve: resolve, load: load)
        #expect(reads == 0, "Over-cap metadata must prevent the content fetch")
        #expect(thumbnail.tooLarge && thumbnail.text == nil && thumbnail.size == 768 * 1024)
        let full = try await CompanionContentReference.open(link: "large.html", hostName: "Desktop", resolve: resolve, load: load)
        #expect(reads == 1)
        #expect(full.text == "<p>Full preview</p>" && !full.tooLarge)
    }
}
