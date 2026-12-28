import Foundation
import Testing
import AnnexTestSupport
@testable import ClubhouseTransport
@testable import CompanionDomain

/// Domain-side bindings for Domain 08 (`chat-attachments-and-limits.json`).
@Suite @MainActor struct BehaviorSpec08ChatAttachmentsDomainTests {
    private static let fixtureName = "chat-attachments-and-limits.json"

    @Test func pastedImageLimitAndUnsupportedCapabilityMatchFixture() async throws {
        let fixture = try BehaviorSpecFixtures.json(Self.fixtureName)
        let pastedSize = try #require(fixture["pastedImageSize"])
        let maxBytes = Int(try #require(pastedSize["inputs"]?["maxBytes"]?.integer))
        #expect(CompanionPreviewService.attachments.maxImageBytes == maxBytes)

        // Desktop-only `deletedFile` and `selectedImage` fallback are enforced by Desktop's picker/send path;
        // Go maps the host's `images_not_supported` and `attachment_unavailable` refusal codes directly.
        let capSpec = try #require(fixture["uploadCapabilityChange"])
        let capRefusal = try #require(capSpec["expected"]?["refusal"]?.string)
        #expect(CompanionAgentCommandError.message(code: capRefusal, message: nil) == CompanionAttachmentError.imagesNotSupported.errorDescription)
        #expect(CompanionAgentCommandError.message(code: "attachment_unavailable", message: nil) == CompanionAttachmentError.attachmentUnavailable.errorDescription)

        #if canImport(UIKit)
        // Pasted image recheck when agent cannot accept images (`limits == nil`).
        let batch = await CompanionPastedImages.attachments(from: [.image(Data([0x89, 0x50, 0x4E, 0x47]))], limits: nil, remaining: 10)
        #expect(batch.images.isEmpty)
        #expect(batch.tookItem == [true])
        #expect(batch.problem == CompanionAttachmentError.imagesNotSupported.localizedDescription)
        #endif
    }
}
