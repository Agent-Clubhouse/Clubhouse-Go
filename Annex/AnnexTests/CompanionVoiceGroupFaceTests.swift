import XCTest
@testable import ClubhouseGo

/// Agent-Clubhouse/Clubhouse#5639: each Dispatcher in a group call has a face that scales with the call view, and
/// the other computer's Dispatcher shows its own picture, found the same way as this computer's.
@MainActor final class CompanionVoiceGroupFaceTests: XCTestCase {
    private typealias Content = CompanionVoiceGroupCallContent

    private func host(_ id: String, icon: Bool) -> CompanionHost {
        var agent = CompanionAgent(id: .init(hostID: id, projectID: CompanionDispatcher.defaultProjectID, agentID: "dispatcher"),
                                   name: "Synthetic \(id)", subtitle: "", status: .idle)
        agent.isDispatcher = true
        if icon { agent.icon = .init(host: id, kind: .agent, id: "dispatcher", version: "v1") }
        return CompanionHost(id: id, name: "Synthetic", endpoint: "", connection: .connected, projects: [],
                             dispatcher: .init(enabled: true, agent: agent))
    }

    private func participant(_ hostID: String) -> CompanionGroupParticipant {
        .init(id: "leg-\(hostID)", hostID: hostID, label: "Leg \(hostID)", providerLabel: "Mock", voiceLabel: "Mock",
              status: .listening, queued: 0, isPrimary: false, hearsMic: true)
    }

    func testTheOtherDispatcherShowsItsOwnPicture() {
        let hosts = [host("this", icon: true), host("other", icon: true)]
        let agent = Content.dispatcher(for: participant("other"), in: hosts)
        XCTAssertEqual(agent?.id.hostID, "other", "the participant's own computer supplies its Dispatcher")
        XCTAssertEqual(agent?.icon?.host, "other", "its picture, not this computer's")
    }

    func testADispatcherWithoutAPictureFallsBackToTheDefaultFace() {
        let agent = Content.dispatcher(for: participant("other"), in: [host("other", icon: false)])
        XCTAssertNotNil(agent)
        XCTAssertNil(agent?.icon, "no picture: the face shows the default initials or emoji")
        XCTAssertNil(Content.dispatcher(for: participant("gone"), in: [host("other", icon: true)]),
                     "an unknown computer gives no agent, so the default face")
    }

    func testFacesScaleWithTheCallView() {
        let small = Content.faceSide(in: CGSize(width: 320, height: 568), landscape: false)
        let large = Content.faceSide(in: CGSize(width: 440, height: 956), landscape: false)
        XCTAssertGreaterThan(large, small, "a larger call view gives larger faces")
        XCTAssertGreaterThan(small, 28, "larger than the old status icon")
        XCTAssertLessThanOrEqual(Content.faceSide(in: CGSize(width: 1032, height: 1376), landscape: false), 96)
        XCTAssertLessThanOrEqual(Content.faceSide(in: CGSize(width: 852, height: 393), landscape: true), 72)
        XCTAssertEqual(Content.faceSide(in: .zero, landscape: false), 56, "before layout")
    }

    func testTheParticipantsAreaNeverTakesMoreThanHalfTheView() {
        for size in [CGSize(width: 320, height: 568), CGSize(width: 393, height: 852), CGSize(width: 1032, height: 1376)] {
            for accessibility in [false, true] {
                let face = Content.faceSide(in: size, landscape: false)
                let height = Content.participantsHeight(in: size, faceSide: face, accessibilityText: accessibility)
                XCTAssertGreaterThanOrEqual(height, accessibility ? 320 : 280, "never less than before")
                XCTAssertLessThanOrEqual(height, max(accessibility ? 320 : 280, size.height * 0.5))
            }
        }
    }
}
