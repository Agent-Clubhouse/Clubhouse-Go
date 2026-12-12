import XCTest
@testable import ClubhouseGo
@testable import ClubhouseTransport

/// voice-group-v1 §18: the Dispatchers hear each other. The phone shows the host's line verbatim, echoes the token
/// only from that confirmation, and says so in the status line.
@MainActor final class CompanionVoiceGroupRelayTests: XCTestCase {
    private func json(_ raw: String) throws -> AnnexJSON { try JSONDecoder().decode(AnnexJSON.self, from: Data(raw.utf8)) }

    func testAWellFormedOfferIsKeptVerbatim() throws {
        let line = "Atlas and Nova hear each other: what one says is sent, as text, to the other's provider."
        let offer = CompanionVoiceGroupWire.relayOffer(try json(#"{"token":"r.1:a-b_c","line":"\#(line)"}"#))
        XCTAssertEqual(offer, .init(token: "r.1:a-b_c", line: line))
    }

    func testOfferWhitespaceIsKeptVerbatim() {
        let line = "  Atlas and Nova  hear each other.\nWhat one says reaches the other's provider.  "
        let offer = CompanionVoiceGroupWire.relayOffer(.object(["token": .string("r1"), "line": .string(line)]))
        XCTAssertEqual(offer?.line, line, "plain text keeps the host's spacing and line breaks")
        XCTAssertNil(CompanionVoiceGroupWire.relayOffer(.object(["token": .string("r1"), "line": .string(" \n\t ")])) )
    }

    func testAMalformedOfferIsNoOffer() throws {
        let line = String(repeating: "a", count: 301)
        for raw in [#"{"token":"bad token","line":"x"}"#, #"{"line":"x"}"#, #"{"token":"t","line":"  "}"#,
                    #"{"token":"t"}"#, #"{"token":"t","line":"\#(line)"}"#] {
            XCTAssertNil(CompanionVoiceGroupWire.relayOffer(try json(raw)), raw)
        }
        XCTAssertNil(CompanionVoiceGroupWire.relayOffer(nil), "today's consent without relay")
        XCTAssertNotNil(CompanionVoiceGroupWire.relayOffer(try json(#"{"token":"t","line":"\#(String(repeating: "a", count: 300))"}"#)))
    }

    func testTheAddEchoesTheTokenOnlyWhenGiven() throws {
        func body(_ token: String?) throws -> [String: String] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: CompanionVoiceGroupWire.addBody(consentID: "c", offerSDP: "v=0", relayToken: token)) as? [String: String])
        }
        XCTAssertEqual(try body("r1"), ["consentId": "c", "offerSdp": "v=0", "relayToken": "r1"])
        XCTAssertEqual(try body(nil), ["consentId": "c", "offerSdp": "v=0"])
    }

    func testTheSnapshotSaysWhenTheyHearEachOther() throws {
        let base = #"{"callId":"c1","seq":1,"state":"active","participants":[],"transcript":[],"remainingS":86400"#
        XCTAssertEqual(CompanionVoiceGroupWire.snapshot(try json(base + #","relay":true}"#))?.relay, true)
        XCTAssertEqual(CompanionVoiceGroupWire.snapshot(try json(base + "}"))?.relay, false)
        XCTAssertEqual(CompanionVoiceGroupWire.snapshot(try json(base + #","relay":"yes"}"#))?.relay, false)
    }

    func testTheStatusLineSaysHearEachOther() {
        XCTAssertEqual(CompanionVoiceGroupCallContent.withRelay("Live", relay: true), "Live · Hear each other")
        XCTAssertEqual(CompanionVoiceGroupCallContent.withRelay("Live", relay: false), "Live")
    }

    func testTheMockTurnsTheRelayOnOnlyFromTheShownToken() async throws {
        for (echo, expected) in [(true, true), (false, false)] {
            let mock = CompanionMockGroupCallTransport()
            let consent = try await mock.prepareAdd(primaryHostID: "mock-host-a", sessionID: "s1", hostID: "mock-host-b")
            let token = try XCTUnwrap(consent.relay?.token, "two GPT-Live legs: offered")
            _ = try await mock.add(primaryHostID: "mock-host-a", consentID: consent.id, offerSDP: "v=0", relayToken: echo ? token : nil)
            let snapshot = try await mock.snapshot(primaryHostID: "mock-host-a", callID: "s1")
            XCTAssertEqual(snapshot.relay, expected)
        }
    }
}
