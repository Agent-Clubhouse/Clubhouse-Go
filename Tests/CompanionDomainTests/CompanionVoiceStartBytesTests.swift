import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

/// The start body as the controller actually encodes it, checked against the desktop's strict start parser
/// (588ce820 annex-voice-broker.ts parseStart: any other key → 400). Synthetic values only.
@MainActor private struct StartBytesHarness {
    let broker = CompanionMockVoiceBroker()
    let settings: CompanionVoiceSettingsModel
    let controller: CompanionVoiceController

    /// `makeID: nil` keeps the production attempt id.
    init(makeID: (@MainActor () -> String)? = nil) {
        settings = CompanionVoiceSettingsModel(source: CompanionMockVoiceCatalogSource(), defaults: UserDefaults(suiteName: "start-bytes-\(UUID().uuidString)")!)
        let disclosure = CompanionMemoryVoiceDisclosure(acceptedVersion: CompanionVoiceController.disclosureVersion)
        let clock = AnnexManualClock(origin: Date(timeIntervalSince1970: 1_800_000_000))
        if let makeID {
            controller = CompanionVoiceController(broker: broker, makePeer: { CompanionMockVoicePeer() }, audio: CompanionMockVoiceAudio(),
                pathMonitor: CompanionMockVoicePath(), disclosure: disclosure, clock: clock.clock, makeID: makeID, settings: settings)
        } else {
            controller = CompanionVoiceController(broker: broker, makePeer: { CompanionMockVoicePeer() }, audio: CompanionMockVoiceAudio(),
                pathMonitor: CompanionMockVoicePath(), disclosure: disclosure, clock: clock.clock, settings: settings)
        }
    }
    func start() async { await controller.start(hostID: "host-a", hostName: "Studio Mac", targetName: "Navi") }
}

enum StartBytesVoicePreference: String, CaseIterable, CustomTestStringConvertible {
    case none, catalogDefault, chosen
    var testDescription: String { rawValue }
}

@Suite @MainActor struct CompanionVoiceStartBytesTests {
    private func keys(_ data: Data) throws -> Set<String> {
        guard case .object(let fields) = try JSONDecoder().decode(AnnexJSON.self, from: data) else {
            Issue.record("not an object"); return []
        }
        return Set(fields.keys)
    }

    /// Fresh and resume POSTs from a real call, encoded to bytes: exactly the desktop's keys whatever voice the
    /// person saved (none, the computer's default, another one). A saved voice never reaches the wire.
    @Test(arguments: StartBytesVoicePreference.allCases)
    func theEncodedBytesHaveExactlyTheDesktopKeys(preference: StartBytesVoicePreference) async throws {
        let h = StartBytesHarness()
        if preference != .none { await h.settings.load(hostID: "host-a") }
        if preference == .chosen { h.settings.selectVoice("mock-cedar") }
        await h.start()
        #expect(h.controller.phase == .live)
        h.broker.reofferResults = [.fail(.renegotiateUnsupported)]
        await h.controller.reconnect()
        #expect(h.controller.phase == .live)

        let expectedVoice: String? = switch preference { case .none: nil; case .catalogDefault: "mock-marin"; case .chosen: "mock-cedar" }
        #expect(h.broker.starts.map(\.voiceID) == [expectedVoice, expectedVoice], "The preference is set on the request…")
        // 9f7a57ee review P3: the resume carries version 2 too, not only the first start.
        #expect(h.broker.starts.map(\.disclosureVersion) == [2, 2])
        #expect(h.broker.starts.map(\.resumeOf) == [nil, "mock-session-1"])
        let bodies = h.broker.starts.map(CompanionVoiceWire.startBody)
        #expect(bodies.count == 2)
        #expect(try keys(bodies[0]) == ["offerSdp", "clientSessionId", "disclosureVersion"])
        #expect(try keys(bodies[1]) == ["offerSdp", "clientSessionId", "disclosureVersion", "resumeOf"])
        for body in bodies {
            let text = String(decoding: body, as: UTF8.self)
            #expect(!text.lowercased().contains("voiceid"), "…and never encoded")
            #expect(!text.contains("mock-marin") && !text.contains("mock-cedar"))
            #expect(!text.contains("null"), "resumeOf is omitted on a fresh start, never null")
            #expect(body.count <= 131_072)
            let json = try JSONDecoder().decode(AnnexJSON.self, from: body)
            #expect(json["disclosureVersion"] == .integer(2))
        }
    }

    /// `clientSessionId` is the attempt id: one per POST, never reused across a refused start, a retry, a fresh
    /// tap after disclosure_required or a resume. The production id matches the desktop's pattern.
    @Test func everyAttemptGetsANewIDInTheDesktopsPattern() async throws {
        let h = StartBytesHarness()
        h.broker.startResults = [.fail(.network), .fail(.disclosureRequired)]
        await h.start()
        #expect(h.controller.phase == .failed(.network))
        await h.controller.retry()
        #expect(h.controller.phase == .disclosure)
        await h.controller.acceptDisclosure()
        #expect(h.controller.phase == .live)
        h.broker.reofferResults = [.fail(.renegotiateUnsupported)]
        await h.controller.reconnect()
        #expect(h.controller.phase == .live)

        let ids = h.broker.starts.map(\.clientSessionID)
        #expect(ids.count == 4)
        #expect(Set(ids).count == ids.count, "No attempt id is reused, even after a failed start: \(ids)")
        let pattern = try Regex("^[A-Za-z0-9_-]{16,64}$")
        #expect(ids.allSatisfy { $0.wholeMatch(of: pattern) != nil }, "\(ids)")
        // The session identity is the computer's sessionId, carried only as resumeOf.
        #expect(h.broker.starts.map(\.resumeOf) == [nil, nil, nil, "mock-session-1"])
        // The ids actually encoded are the same ones.
        let encoded = try h.broker.starts.map { try JSONDecoder().decode(AnnexJSON.self, from: CompanionVoiceWire.startBody($0))["clientSessionId"] }
        #expect(encoded == ids.map { .string($0) })
    }
}
