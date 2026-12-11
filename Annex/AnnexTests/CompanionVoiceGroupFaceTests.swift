import XCTest
@testable import ClubhouseGo
@testable import ClubhouseTransport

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

    private func participant(_ hostID: String, primary: Bool = false, agentID: String? = nil) -> CompanionGroupParticipant {
        .init(id: "leg-\(hostID)", hostID: hostID, label: "Leg \(hostID)", providerLabel: "Mock", voiceLabel: "Mock",
              status: .listening, queued: 0, isPrimary: primary, hearsMic: true, agentID: agentID)
    }

    func testThisComputerShowsItsOwnDispatcher() {
        let hosts = [host("this", icon: true), host("other", icon: true)]
        let agent = Content.dispatcher(for: participant("this", primary: true), in: hosts)
        XCTAssertEqual(agent?.icon?.host, "this", "the primary is this computer: its own icon, with or without agentId")
    }

    func testThePeerShowsThePictureForItsAgentId() {
        let hosts = [host("this", icon: true), host("other", icon: true)]
        let agent = Content.dispatcher(for: participant("other", agentID: "dispatcher"), in: hosts)
        XCTAssertEqual(agent?.id.hostID, "other", "the peer's own computer, through this phone's pairing")
        XCTAssertEqual(agent?.icon?.host, "other", "its picture, not this computer's")
    }

    func testThePeerFallsBackToInitials() {
        let hosts = [host("this", icon: true), host("other", icon: true)]
        XCTAssertNil(Content.dispatcher(for: participant("other"), in: hosts), "no agentId: initials")
        XCTAssertNil(Content.dispatcher(for: participant("other", agentID: "someone-else"), in: hosts), "unknown agentId: initials")
        XCTAssertNil(Content.dispatcher(for: participant("gone", agentID: "dispatcher"), in: hosts), "unpaired computer: initials")
        let plain = Content.dispatcher(for: participant("other", agentID: "dispatcher"), in: [host("other", icon: false)])
        XCTAssertNotNil(plain)
        XCTAssertNil(plain?.icon, "no picture: the default face")
    }

    func testAgentIdDecodesAsOptional() throws {
        func decode(_ extra: String) throws -> CompanionGroupParticipant? {
            let raw = #"{"callId":"c1","seq":1,"state":"active","transcript":[],"remainingS":86400,"participants":[{"id":"l1","hostId":"h1","label":"Atlas","status":"listening","hearsMic":true"# + extra + "}]}"
            return CompanionVoiceGroupWire.snapshot(try JSONDecoder().decode(AnnexJSON.self, from: Data(raw.utf8)))?.participants.first
        }
        XCTAssertEqual(try decode(#","agentId":"dispatcher""#)?.agentID, "dispatcher")
        let without = try XCTUnwrap(try decode(""), "a snapshot without agentId is still valid")
        XCTAssertNil(without.agentID)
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

    func testRowsAndTheEndWarningMatchTheDesktop() {
        let leg = participant("other")
        XCTAssertEqual(CompanionVoiceGroupLegChip.serviceLine(leg), "Mock, voice Mock")
        XCTAssertEqual(Content.endTitle("Navi", endsCall: true), "Removing Navi ends the call for everyone.")
        XCTAssertEqual(Content.endTitle("Atlas", endsCall: false), "Atlas leaves the call. The call continues.")
    }
}
