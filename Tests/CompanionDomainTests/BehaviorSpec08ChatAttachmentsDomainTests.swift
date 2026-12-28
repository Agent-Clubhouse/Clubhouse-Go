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

    @Test func chatSendAfterStagingMapsHostRefusalReceiptsThroughLiveService() async throws {
        let fixture = try BehaviorSpecFixtures.json(Self.fixtureName)
        let capSpec = try #require(fixture["uploadCapabilityChange"])
        let capRefusal = try #require(capSpec["expected"]?["refusal"]?.string)

        let h = try await LiveServiceHarness.start { transport in
            await transport.setRead("chat", .object([
                "sessionId": .string("sess-08"),
                "events": .array([])
            ]))
        }
        defer { h.stop() }
        await h.transport.emit(h.snapshotEvent([
            "agents": .object([
                "project": .array([
                    .object([
                        "id": .string("agent"),
                        "name": .string("Agent"),
                        "status": .string("working"),
                        "sessionId": .string("sess-08")
                    ])
                ])
            ])
        ]))
        try await h.waitUntil { h.host?.agent(for: h.target) != nil }
        _ = try await h.service.history(for: h.target)

        // Capability change after staging: `chat.send` returns `images_not_supported`.
        await h.transport.enqueue(.rejected(code: capRefusal, message: "Images not supported"))
        let capabilityRequest = CompanionSendRequest(
            target: h.target,
            text: "",
            clientCommandID: "cmd-cap-08",
            isSteering: false,
            attachmentIDs: ["staged-img-1"]
        )
        await #expect(throws: CompanionAttachmentError.imagesNotSupported) {
            try await h.service.send(capabilityRequest)
        }

        // Staged upload unavailable (peer/agent ownership mismatch or host restart after staging).
        await h.transport.enqueue(.rejected(code: "attachment_unavailable", message: "Attachment unavailable"))
        let unavailableRequest = CompanionSendRequest(
            target: h.target,
            text: "",
            clientCommandID: "cmd-unavail-08",
            isSteering: false,
            attachmentIDs: ["staged-img-2"]
        )
        await #expect(throws: CompanionAttachmentError.attachmentUnavailable) {
            try await h.service.send(unavailableRequest)
        }

        // Sending staged attachments to a non-chat agent returns the dedicated `notChatMessage` refusal.
        await h.transport.enqueue(.rejected(code: "not_chat", message: "not_chat"))
        let notChatRequest = CompanionSendRequest(
            target: h.target,
            text: "",
            clientCommandID: "cmd-not-chat-08",
            isSteering: false,
            attachmentIDs: ["staged-img-3"]
        )
        do {
            _ = try await h.service.send(notChatRequest)
            Issue.record("Expected CompanionServiceError.rejected for not_chat")
        } catch CompanionServiceError.rejected(let message) {
            #expect(message == CompanionLiveService.notChatMessage)
        }

        let executed = await h.transport.executed
        #expect(executed.count == 3)
        #expect(executed.allSatisfy { $0.type == "chat.send" && $0.attachmentCount == 1 })
    }
}
