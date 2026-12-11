import XCTest
@testable import ClubhouseGo
@testable import ClubhouseTransport

/// The group call's limit is gone (contract §14): with no limit the host still sends `capS` and `remainingS`, as
/// `GROUP_CALL_NO_CAP_S` (86400). The phone shows a real limit and hides the marker.
final class CompanionVoiceGroupCapTests: XCTestCase {
    private let noCap = CompanionGroupCall.noCapSeconds

    func testTheNoLimitMarkerIsTheContractValue() {
        XCTAssertEqual(noCap, 86_400)
    }

    func testNoLimitHidesTheCountdownAndTheConsentLine() {
        XCTAssertFalse(CompanionGroupCall.isLimited(noCap), "86400 is the no-limit marker: no \"Call ends after\"")
        XCTAssertEqual(CompanionGroupCall.statusText(remainingSeconds: noCap), "Live", "no \"min left\"")
        XCTAssertEqual(CompanionGroupCall.statusText(remainingSeconds: noCap + 60), "Live")
    }

    func testARealLimitIsStillShown() {
        XCTAssertTrue(CompanionGroupCall.isLimited(1_800), "a phone-started call's broker lifetime is a real limit")
        XCTAssertEqual(CompanionGroupCall.statusText(remainingSeconds: 1_800), "30 min left")
        XCTAssertEqual(CompanionGroupCall.capText(1_800), "30 min")
    }

    func testTheBoundary() {
        XCTAssertTrue(CompanionGroupCall.isLimited(noCap - 1))
        XCTAssertEqual(CompanionGroupCall.statusText(remainingSeconds: noCap - 1), "1440 min left")
        XCTAssertFalse(CompanionGroupCall.isLimited(noCap))
    }

    func testBeforeTheFirstSnapshotTheStatusIsConnecting() {
        XCTAssertEqual(CompanionGroupCall.statusText(remainingSeconds: nil), "Connecting…")
    }

    func testTheMarkerDecodesUnchanged() throws {
        let raw = #"{"callId":"c1","seq":1,"state":"active","participants":[],"transcript":[],"remainingS":86400,"endReason":"cap"}"#
        let json = try JSONDecoder().decode(AnnexJSON.self, from: Data(raw.utf8))
        let snapshot = try XCTUnwrap(CompanionVoiceGroupWire.snapshot(json))
        XCTAssertEqual(snapshot.remainingSeconds, noCap, "still required and decoded as today")
        XCTAssertEqual(snapshot.endReason, .cap, "the 'cap' end reason is still handled")
    }

    func testTheLifetimeEndNoLongerSpeaksOfATimeLimit() {
        XCTAssertEqual(CompanionVoiceEndReason.lifetimeCap.message, "The call ended after a quiet stretch, or the voice provider ended the session.")
    }
}
