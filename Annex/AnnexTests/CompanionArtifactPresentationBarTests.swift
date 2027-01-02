import XCTest
@testable import ClubhouseGo

/// The bar's one-tap guard (#1606 QA): it blocks a second Open or Dismiss, but must not outlive the presentation,
/// or a restarted desktop that reuses the id leaves a bar whose buttons do nothing.
@MainActor final class CompanionArtifactPresentationBarTests: XCTestCase {
    typealias Bar = CompanionArtifactPresentationBar

    func testTheGuardHoldsWhileTheHandledPresentationIsStillShown() {
        XCTAssertEqual(Bar.stillHandled(["p1"], showing: "p1"), ["p1"])
    }

    func testTheGuardIsForgottenOnceThePresentationLeavesTheBar() {
        XCTAssertEqual(Bar.stillHandled(["p1"], showing: nil), [])
    }

    func testAReusedIDAfterTheBarClearedActsAgain() {
        // Handled p1 clears the bar (nil), then a restarted desktop presents a new p1.
        let cleared = Bar.stillHandled(["p1"], showing: nil)
        XCTAssertFalse(Bar.stillHandled(cleared, showing: "p1").contains("p1"))
    }

    func testANewPresentationStartsUnguarded() {
        XCTAssertEqual(Bar.stillHandled(["p1"], showing: "p2"), [])
        XCTAssertEqual(Bar.stillHandled([], showing: "p2"), [])
    }
}
