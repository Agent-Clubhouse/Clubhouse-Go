import XCTest
import ClubhouseTransport
@testable import CompanionDomain

final class CompanionReceivedArtifactFixtureTests: XCTestCase {
    private func fixture() throws -> AnnexJSON {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try JSONDecoder().decode(AnnexJSON.self, from: Data(contentsOf: root.appendingPathComponent("Fixtures/AnnexContract/received-artifact-previews-v1.json")))
    }
    func testPublishedCapabilityAndInboxAndRolloutGate() throws {
        let fixture = try fixture()
        let capability = try XCTUnwrap(fixture["capabilities"]?["receivedArtifacts"]).decode(AnnexReceivedArtifactCapability.self)
        XCTAssertTrue(capability.isSupported)
        XCTAssertFalse(CompanionReceivedArtifactRollout.enabled)
        XCTAssertNil(fixture["legacyCapabilities"]?["receivedArtifacts"])
        let body = try XCTUnwrap(fixture["inbox"])
        XCTAssertThrowsError(try CompanionReceivedArtifactInbox(json: body, capabilityAvailable: false))
        let inbox = try CompanionReceivedArtifactInbox(json: body, capabilityAvailable: true)
        XCTAssertEqual(inbox.artifacts.count, 2)
        XCTAssertEqual(inbox.artifacts[1].previewStatus, "Too large to preview")
        XCTAssertFalse(inbox.artifacts[1].previewAvailable)
    }
    func testEveryPublishedContentEnvelopeDecodesUsingDetectedKind() throws {
        let fixture = try fixture()
        guard case .object(let previews)? = fixture["previews"] else { return XCTFail("Missing published previews") }
        for (name, body) in previews {
            let preview = try CompanionReceivedArtifactPreview(json: body, capabilityAvailable: true, zipCapabilityAvailable: true)
            XCTAssertEqual(preview.content.name, body["name"]?.string, name)
            XCTAssertEqual(preview.content.kind, body["kind"]?.string, name)
            XCTAssertEqual(preview.content.size, body["size"]?.integer.map(Int.init), name)
            if name == "sniffMismatch" { XCTAssertTrue(preview.typeMismatch); XCTAssertEqual(preview.content.kind, "image"); XCTAssertEqual(preview.reportedType, "zip") }
            if name == "overStagingCap" { XCTAssertEqual(preview.unavailableReason, "preview_staging_limit"); XCTAssertTrue(preview.content.tooLarge) }
            XCTAssertThrowsError(try CompanionReceivedArtifactPreview(json: body, capabilityAvailable: false, zipCapabilityAvailable: true))
        }
        XCTAssertEqual(previews.count, 9)
    }
    func testEveryPublishedZIPCaseOnBothSurfaces() throws {
        let fixture = try fixture()
        guard case .array(let cases)? = fixture["zipCases"] else { return XCTFail("Missing ZIP matrix") }
        for item in cases {
            for surface in ["response", "artifactResponse"] {
                let response = try XCTUnwrap(item[surface]); let body = try XCTUnwrap(response["json"])
                if response["status"]?.integer == 200 {
                    let listing = try CompanionZIPListing(json: body, capabilityAvailable: true)
                    XCTAssertEqual(listing.entryCount, body["entryCount"]?.integer)
                    if item["name"]?.string == "traversal-names" {
                        XCTAssertEqual(listing.entries.map(\.name), ["../outside.txt", "/absolute.txt", "C:\\not-a-destination.txt"])
                    }
                    if listing.truncated { XCTAssertEqual(listing.entries.count, 1000); XCTAssertEqual(listing.entryCount, 1001) }
                    if surface == "artifactResponse" { XCTAssertNoThrow(try CompanionReceivedArtifactPreview(json: body, capabilityAvailable: true, zipCapabilityAvailable: true)) }
                } else {
                    XCTAssertEqual(response["status"]?.integer, 422)
                    XCTAssertEqual(CompanionReceivedArtifactFailure(status: 422, json: body), .zipUnavailable)
                    XCTAssertThrowsError(try CompanionZIPListing(json: body, capabilityAvailable: true))
                }
            }
            // source.base64 is deliberately never decoded/extracted by the phone.
        }
        XCTAssertGreaterThanOrEqual(cases.count, 8)
    }
    func testEveryPublishedErrorHasHonestStateAndNeverSuccess() throws {
        let fixture = try fixture()
        guard case .object(let errors)? = fixture["errors"] else { return XCTFail("Missing published errors") }
        for (name, response) in errors {
            let failure = CompanionReceivedArtifactFailure(status: Int(try XCTUnwrap(response["status"]?.integer)), json: try XCTUnwrap(response["json"]))
            XCTAssertNotEqual(failure, .other, name)
            if name == "notReady" { XCTAssertEqual(failure.message, "Prepare this on the desktop to preview") }
        }
        XCTAssertEqual(errors.count, 9)
    }
}
