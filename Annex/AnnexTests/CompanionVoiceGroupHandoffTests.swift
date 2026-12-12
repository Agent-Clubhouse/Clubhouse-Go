import XCTest
@testable import ClubhouseGo
@testable import ClubhouseTransport

/// voice-group-v1 §19: who answers next, and hand-off notices.
@MainActor final class CompanionVoiceGroupHandoffTests: XCTestCase {
    private func json(_ raw: String) throws -> AnnexJSON { try JSONDecoder().decode(AnnexJSON.self, from: Data(raw.utf8)) }
    private let base = #"{"callId":"c1","seq":1,"state":"active","transcript":[],"remainingS":86400,"participants":[{"id":"a","hostId":"h1","label":"Atlas","status":"speaking","hearsMic":true},{"id":"n","hostId":"h2","label":"Nova","status":"listening","hearsMic":true}]"#

    func testNextIdIsOptional() throws {
        XCTAssertEqual(CompanionVoiceGroupWire.snapshot(try json(base + #","nextId":"n"}"#))?.nextID, "n")
        XCTAssertNil(CompanionVoiceGroupWire.snapshot(try json(base + "}"))?.nextID)
    }

    func testAHandoffNoticeReadsFromTheLabels() throws {
        let raw = base + #","notices":[{"id":"x1","kind":"handoff","from":"a","to":"n","participantId":"n","label":"Nova","at":1}]}"#
        let snapshot = try XCTUnwrap(CompanionVoiceGroupWire.snapshot(try json(raw)))
        let notice = try XCTUnwrap(snapshot.notices.first)
        XCTAssertEqual(notice.kind, .handoff)
        XCTAssertEqual(notice.text(in: snapshot.participants), "Atlas hands over to Nova")
        XCTAssertEqual(notice.text(in: []), "Nova takes over", "whose turn ended can't be found: only who has the floor")
    }

    func testMalformedAndUnknownNoticesAreSkipped() throws {
        let raw = base + #","notices":[{"id":"x1","kind":"handoff","to":"n","participantId":"n","label":"Nova","at":1},{"id":"x2","kind":"handoff","from":"a","to":"a","participantId":"n","label":"Nova","at":1},{"id":"x3","kind":"wave","participantId":"n","label":"Nova","at":1},{"id":"x4","kind":"joined","participantId":"n","label":"Nova","at":1}]}"#
        let snapshot = try XCTUnwrap(CompanionVoiceGroupWire.snapshot(try json(raw)), "a bad notice never drops the snapshot")
        XCTAssertEqual(snapshot.notices.map(\.id), ["x4"])
        XCTAssertEqual(snapshot.notices.first?.text(in: snapshot.participants), "Nova joined")
    }

    func testAHandoffRequiresAValidMatchingToWithoutDroppingTheSnapshot() throws {
        for to in ["", #","to":null"#, #","to":12"#, #","to":"bad id""#, #","to":"a""#] {
            let raw = base + #","notices":[{"id":"bad","kind":"handoff","from":"a","participantId":"n","label":"Nova""# + to + #"},{"id":"ok","kind":"joined","participantId":"n","label":"Nova"}]}"#
            let snapshot = try XCTUnwrap(CompanionVoiceGroupWire.snapshot(try json(raw)), "a bad to never drops the snapshot")
            XCTAssertEqual(snapshot.notices.map(\.id), ["ok"], "to must be a valid identifier matching participantId: \(to)")
        }
    }

    func testTheMockPlansAndCompletesAHandoffOnce() async throws {
        let mock = CompanionMockGroupCallTransport()
        let consent = try await mock.prepareAdd(primaryHostID: "mock-host-a", sessionID: "s1", hostID: "mock-host-b")
        let started = try await mock.add(primaryHostID: "mock-host-a", consentID: consent.id, offerSDP: "v=0", relayToken: nil)
        let primary = try XCTUnwrap(started.legs.first { $0.adopted }?.id), atlas = try XCTUnwrap(started.legs.last?.id)
        mock.join(atlas)
        mock.speak(atlas, "Atlas here.")
        try await mock.control(primaryHostID: "mock-host-a", callID: "s1", .address(legID: primary, scope: .turn))
        var snapshot = try await mock.snapshot(primaryHostID: "mock-host-a", callID: "s1")
        XCTAssertEqual(snapshot.nextID, primary, "picked while Atlas speaks: answers next")
        XCTAssertEqual(snapshot.audibleID, atlas, "the current turn finishes")
        mock.floorFreed()
        snapshot = try await mock.snapshot(primaryHostID: "mock-host-a", callID: "s1")
        XCTAssertNil(snapshot.nextID)
        XCTAssertEqual(snapshot.notices.filter { $0.kind == .handoff }.map(\.fromID), [atlas])
        mock.floorFreed()
        snapshot = try await mock.snapshot(primaryHostID: "mock-host-a", callID: "s1")
        XCTAssertEqual(snapshot.notices.filter { $0.kind == .handoff }.count, 1, "added once")
    }
}
