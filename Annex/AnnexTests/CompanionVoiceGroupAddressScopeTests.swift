import XCTest
@testable import ClubhouseGo
@testable import ClubhouseTransport

/// voice-group-v1 §17: address scopes, `auto`, and the snapshot's `pinnedId`.
final class CompanionVoiceGroupAddressScopeTests: XCTestCase {
    private func body(_ control: CompanionGroupCallControl) throws -> [String: String] {
        let json = try JSONSerialization.jsonObject(with: CompanionVoiceGroupWire.controlBody(control)) as? [String: String]
        return try XCTUnwrap(json)
    }

    func testAddressAlwaysSendsItsScope() throws {
        XCTAssertEqual(try body(.address(legID: "l1", scope: .turn)), ["action": "address", "legId": "l1", "scope": "turn"])
        XCTAssertEqual(try body(.address(legID: "l1", scope: .sticky)), ["action": "address", "legId": "l1", "scope": "sticky"])
    }

    func testAutoHasNoLegAndNoScope() throws {
        XCTAssertEqual(try body(.auto), ["action": "auto"])
    }

    func testNoOtherActionCarriesAScope() throws {
        for control: CompanionGroupCallControl in [.mute(legID: "l1"), .unmute(legID: "l1"), .drained(legID: "l1"),
                                                   .mediaLost(legID: "l1"), .endLeg(legID: "l1"), .endAll] {
            XCTAssertNil(try body(control)["scope"], "\(control): a scope on any other action is refused")
        }
    }

    private func snapshot(_ extra: String) throws -> CompanionGroupCallSnapshot? {
        let raw = #"{"callId":"c1","seq":1,"state":"active","participants":[],"transcript":[],"remainingS":86400"# + extra + "}"
        return CompanionVoiceGroupWire.snapshot(try JSONDecoder().decode(AnnexJSON.self, from: Data(raw.utf8)))
    }

    func testPinnedIdIsOptional() throws {
        XCTAssertEqual(try snapshot(#","pinnedId":"l2""#)?.pinnedID, "l2")
        let auto = try XCTUnwrap(try snapshot(""), "absent in auto: still a valid snapshot")
        XCTAssertNil(auto.pinnedID)
    }
}
