import Foundation
import Testing
import ClubhouseTransport
@testable import CompanionDomain

@Suite struct CompanionReceivedArtifactFixtureTests {
    private func fixture() throws -> AnnexJSON {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try JSONDecoder().decode(AnnexJSON.self, from: Data(contentsOf: root.appendingPathComponent("Fixtures/AnnexContract/received-artifact-previews-v1.json")))
    }
    @Test func testPublishedCapabilityAndInboxAndRolloutGate() throws {
        let fixture = try fixture()
        let capability = try #require(fixture["capabilities"]?["receivedArtifacts"]).decode(AnnexReceivedArtifactCapability.self)
        #expect(capability.isSupported)
        #expect(!(CompanionReceivedArtifactRollout.enabled))
        #expect(fixture["legacyCapabilities"]?["receivedArtifacts"] == nil)
        let body = try #require(fixture["inbox"])
        #expect(throws: (any Error).self) { try CompanionReceivedArtifactInbox(json: body, capabilityAvailable: false) }
        let inbox = try CompanionReceivedArtifactInbox(json: body, capabilityAvailable: true)
        #expect(inbox.artifacts.count == 2)
        #expect(inbox.artifacts[1].previewStatus == "Too large to preview")
        #expect(!(inbox.artifacts[1].previewAvailable))
    }
    @Test func testEveryPublishedContentEnvelopeDecodesUsingDetectedKind() throws {
        let fixture = try fixture()
        guard case .object(let previews)? = fixture["previews"] else { Issue.record("Missing published previews"); return }
        for (name, body) in previews {
            let preview = try CompanionReceivedArtifactPreview(json: body, capabilityAvailable: true, zipCapabilityAvailable: true)
            #expect(!preview.content.permitsScriptedHTML, Comment(rawValue: name))
            #expect(preview.content.name == body["name"]?.string, Comment(rawValue: name))
            #expect(preview.content.kind == body["kind"]?.string, Comment(rawValue: name))
            #expect(preview.content.size == body["size"]?.integer.map(Int.init), Comment(rawValue: name))
            if name == "sniffMismatch" { #expect(preview.typeMismatch); #expect(preview.content.kind == "image"); #expect(preview.reportedType == "binary") }
            if name == "overStagingCap" { #expect(preview.unavailableReason == "preview_staging_limit"); #expect(preview.content.tooLarge) }
            #expect(throws: (any Error).self) { try CompanionReceivedArtifactPreview(json: body, capabilityAvailable: false, zipCapabilityAvailable: true) }
        }
        #expect(previews.count == 9)
    }
    @Test func testEveryPublishedZIPCaseOnBothSurfaces() throws {
        let fixture = try fixture()
        guard case .array(let cases)? = fixture["zipCases"] else { Issue.record("Missing ZIP matrix"); return }
        for item in cases {
            for surface in ["response", "artifactResponse"] {
                let response = try #require(item[surface]); let body = try #require(response["json"])
                if response["status"]?.integer == 200 {
                    let listing = try CompanionZIPListing(json: body, capabilityAvailable: true)
                    #expect(listing.entryCount == body["entryCount"]?.integer)
                    if item["name"]?.string == "traversal-names" {
                        #expect(listing.entries.map(\.name) == ["../outside.txt", "/absolute.txt", "C:\\not-a-destination.txt"])
                    }
                    if listing.truncated { #expect(listing.entries.count == 1000); #expect(listing.entryCount == 1001) }
                    if surface == "artifactResponse" { #expect(throws: Never.self) { try CompanionReceivedArtifactPreview(json: body, capabilityAvailable: true, zipCapabilityAvailable: true) } }
                } else {
                    #expect(response["status"]?.integer == 422)
                    #expect(CompanionReceivedArtifactFailure(status: 422, json: body) == .zipUnavailable)
                    #expect(throws: (any Error).self) { try CompanionZIPListing(json: body, capabilityAvailable: true) }
                }
            }
            // source.base64 is deliberately never decoded/extracted by the phone.
        }
        #expect(cases.count >= 8)
    }
    @Test func testEveryPublishedErrorHasHonestStateAndNeverSuccess() throws {
        let fixture = try fixture()
        guard case .object(let errors)? = fixture["errors"] else { Issue.record("Missing published errors"); return }
        for (name, response) in errors {
            let failure = CompanionReceivedArtifactFailure(status: Int(try #require(response["status"]?.integer)), json: try #require(response["json"]))
            #expect(failure != .other, Comment(rawValue: name))
            if name == "notReady" { #expect(failure.message == "Prepare this on the desktop to preview") }
        }
        #expect(errors.count == 9)
    }
    @Test func hashAndInspectionMismatchesAreRefusalsNeverPreviewEnvelopes() {
        // The receiver deliberately folds these failures into artifact_unavailable;
        // they differ from the filename-hint/sniffMismatch success fixture.
        for _ in ["sender hash mismatch", "sender inspection mismatch"] {
            let refusal: AnnexJSON = .object(["error": .string("artifact_unavailable")])
            #expect(CompanionReceivedArtifactFailure(status: 404, json: refusal) == .unavailable)
            #expect(throws: (any Error).self) { try CompanionReceivedArtifactPreview(json: refusal, capabilityAvailable: true, zipCapabilityAvailable: true) }
        }
    }

}
