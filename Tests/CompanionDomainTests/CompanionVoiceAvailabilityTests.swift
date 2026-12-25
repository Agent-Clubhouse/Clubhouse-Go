import Foundation
import AnnexTestSupport
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

/// A fake paired computer: one pairing, scripted catalog answers and a manual clock.
@MainActor private final class Probe {
    nonisolated deinit {}
    let clock = AnnexManualClock(origin: Date(timeIntervalSince1970: 1_800_000_000))
    var bindings: [String: CompanionVoicePairingBinding] = [:]
    var answer: Result<AnnexHTTPResponse, Error> = .success(catalog())
    var sent: [CompanionVoicePairingBinding] = []
    var logs: [String] = []
    /// Requests wait here while `holds` is set, in send order.
    var holds = false
    var held: [CheckedContinuation<AnnexHTTPResponse, Error>] = []
    private(set) var availability: CompanionVoiceAvailability!

    init() {
        pair("host-a")
        availability = CompanionVoiceAvailability(
            binding: { [unowned self] in bindings[$0] },
            fetch: { [unowned self] binding in
                sent.append(binding)
                if holds { return try await withCheckedThrowingContinuation { held.append($0) } }
                return try answer.get()
            },
            clock: clock.clock,
            log: { [unowned self] in logs.append($0) })
    }

    func pair(_ host: String) { bindings[host] = .init(hostID: host, incarnation: UUID(), epoch: UUID()) }
    func open(_ host: String = "host-a", enabled: Bool = true) async {
        await availability.screenOpened(hostID: host, enabledLocally: enabled)?.value
    }
    func shows(_ host: String = "host-a", enabled: Bool = true) -> Bool {
        availability.showsCall(hostID: host, enabledLocally: enabled)
    }
    func waitForHeld(_ count: Int) async { while held.count < count { await Task.yield() } }
}

private func catalog(status: Int = 200, enabled: String = "true", version: String = "2", reasons: String = "[]") -> AnnexHTTPResponse {
    AnnexHTTPResponse(status: status, data: Data("""
    {"availability":{"voice":{"enabled":\(enabled),"disclosureVersion":\(version),"provider":"openai","reasons":\(reasons)}},"providers":[]}
    """.utf8))
}

private func error(_ status: Int, _ body: String) -> AnnexHTTPResponse { .init(status: status, data: Data(body.utf8)) }

@Suite @MainActor struct CompanionVoiceAvailabilityTests {
    @Test func nothingShowsBeforeAnAnswerAndAYesShowsCall() async {
        let p = Probe()
        #expect(!p.shows())
        await p.open()
        #expect(p.shows())
        #expect(p.sent == [p.bindings["host-a"]!])
        #expect(p.logs.isEmpty)
        // `providers[]` and `provider` play no part.
        p.answer = .success(error(200, #"{"availability":{"voice":{"enabled":true,"disclosureVersion":2}}}"#))
        await p.open()
        #expect(p.shows())
    }

    @Test(arguments: ["voice_off", "calls_from_devices_off", "key_missing", "dispatcher_off", "not_allowed"])
    func eachDesktopReasonHidesAndIsLoggedLocally(reason: String) async {
        let p = Probe()
        p.answer = .success(catalog(enabled: "false", reasons: "[\"\(reason)\"]"))
        await p.open()
        #expect(!p.shows())
        #expect(p.logs == ["Call hidden: \(reason)"])
        // A reason hides even if `enabled` contradicts it.
        p.answer = .success(catalog(reasons: "[\"\(reason)\"]"))
        await p.open()
        #expect(!p.shows())
    }

    @Test func unknownReasonsHideWithoutLoggingTheirText() async {
        let p = Probe()
        for reasons in [#"["secret-token-abc"]"#, "[7]", #""voice_off""#, "{}"] {
            p.answer = .success(catalog(reasons: reasons))
            await p.open()
            #expect(!p.shows(), "\(reasons)")
        }
        #expect(p.logs == ["Call hidden: unknown_reason", "Call hidden: unknown_reason", "Call hidden: malformed", "Call hidden: malformed"])
    }

    @Test func onlyALiteralTrueEnables() async {
        let p = Probe()
        for enabled in ["false", "1", #""true""#, "null"] {
            p.answer = .success(catalog(enabled: enabled))
            await p.open()
            #expect(!p.shows(), "\(enabled)")
        }
        #expect(p.logs.allSatisfy { $0 == "Call hidden: not_enabled" } && p.logs.count == 4)
    }

    @Test func aDisclosureVersionMismatchHides() async {
        let p = Probe()
        for version in ["1", "3", "2.4", #""2""#, "null"] {
            p.answer = .success(catalog(version: version))
            await p.open()
            #expect(!p.shows(), "\(version)")
        }
        #expect(p.logs.allSatisfy { $0 == "Call hidden: disclosure_version" } && p.logs.count == 5)
    }

    @Test func anOlderHostOrUnknownRouteHides() async {
        let p = Probe()
        for body in ["", #"{"error":"not_found"}"#, "Cannot GET /api/v1/mobile/voice/catalog"] {
            p.answer = .success(error(404, body))
            await p.open()
            #expect(!p.shows())
        }
        #expect(p.logs.allSatisfy { $0 == "Call hidden: unsupported" } && p.logs.count == 3)
    }

    @Test func aNotPairedRefusalHides() async {
        let p = Probe()
        for response in [error(403, #"{"code":"not_paired"}"#), error(401, ""), error(403, #"{"error":"peer_not_paired"}"#),
                         error(404, #"{"code":"not_paired"}"#)] {
            p.answer = .success(response)
            await p.open()
            #expect(!p.shows())
        }
        p.answer = .failure(AnnexTransportError.credentialMissing)
        await p.open()
        #expect(!p.shows())
        #expect(p.logs.allSatisfy { $0 == "Call hidden: not_paired" } && p.logs.count == 5)
    }

    @Test func otherStatusesAndUnreadableBodiesHide() async {
        let p = Probe()
        for response in [error(500, ""), error(204, ""), error(200, "<html>"), error(200, "{}")] {
            p.answer = .success(response)
            await p.open()
            #expect(!p.shows())
        }
        #expect(p.logs == ["Call hidden: http_500", "Call hidden: http_204", "Call hidden: malformed", "Call hidden: malformed"])
    }

    @Test func aNetworkErrorHidesAButtonThatWasShowing() async {
        let p = Probe()
        await p.open()
        p.answer = .failure(URLError(.notConnectedToInternet))
        await p.open()
        #expect(!p.shows())
        #expect(p.logs == ["Call hidden: unreachable"])
    }

    @Test func localVoiceOffHidesAndAsksNothing() async {
        let p = Probe()
        await p.open(enabled: false)
        #expect(p.sent.isEmpty)
        await p.open()
        #expect(p.shows())
        #expect(!p.shows(enabled: false))
        #expect(p.availability.foregrounded(enabledLocally: false).isEmpty)
        #expect(p.sent.count == 1)
    }

    @Test func anAnswerIsReusedForThirtySecondsPerComputer() async {
        let p = Probe()
        p.pair("host-b")
        await p.open()
        p.clock.advance(by: .seconds(29))
        #expect(p.availability.refresh(hostID: "host-a", enabledLocally: true) == nil)
        #expect(p.sent.count == 1)
        #expect(p.shows())
        // Another computer has its own entry.
        #expect(!p.shows("host-b"))
        await p.availability.refresh(hostID: "host-b", enabledLocally: true)?.value
        #expect(p.sent.map(\.hostID) == ["host-a", "host-b"])
        p.clock.advance(by: .seconds(1))
        await p.availability.refresh(hostID: "host-a", enabledLocally: true)?.value
        #expect(p.sent.map(\.hostID) == ["host-a", "host-b", "host-a"])
    }

    @Test func openingAScreenAsksAgainAndKeepsAFreshAnswerWhileItWaits() async {
        let p = Probe()
        await p.open()
        p.holds = true
        let second = p.availability.screenOpened(hostID: "host-a", enabledLocally: true)
        await p.waitForHeld(1)
        #expect(p.sent.count == 2)
        #expect(p.shows())
        p.held.removeFirst().resume(returning: catalog(enabled: "false", reasons: #"["voice_off"]"#))
        await second?.value
        #expect(!p.shows())
    }

    @Test func anExpiredAnswerIsNotShownWhileAskingAgain() async {
        let p = Probe()
        await p.open()
        p.clock.advance(by: .seconds(30))
        p.holds = true
        let again = p.availability.screenOpened(hostID: "host-a", enabledLocally: true)
        #expect(!p.shows())
        await p.waitForHeld(1)
        p.held.removeFirst().resume(returning: catalog())
        await again?.value
        #expect(p.shows())
    }

    @Test func foregroundAsksAgainForEveryComputerAScreenAskedAbout() async {
        let p = Probe()
        p.pair("host-b")
        #expect(p.availability.foregrounded(enabledLocally: true).isEmpty)
        await p.open()
        await p.open("host-b")
        p.answer = .success(catalog(enabled: "false", reasons: #"["calls_from_devices_off"]"#))
        for task in p.availability.foregrounded(enabledLocally: true) { await task.value }
        #expect(p.sent.map(\.hostID) == ["host-a", "host-b", "host-a", "host-b"])
        #expect(!p.shows())
        #expect(!p.shows("host-b"))
    }

    @Test func nothingIsAskedWhileSuspendedAndTheCachedYesStays() async {
        let p = Probe()
        await p.open()
        p.availability.suspended()
        p.answer = .failure(URLError(.notConnectedToInternet))
        p.clock.advance(by: .seconds(60))
        // A screen reacting to the connection dropping, even long after the answer was fresh.
        #expect(p.availability.screenOpened(hostID: "host-a", enabledLocally: true) == nil)
        #expect(p.availability.refresh(hostID: "host-a", enabledLocally: true) == nil)
        #expect(p.sent.count == 1)
        #expect(p.shows())
        p.answer = .success(catalog())
        for task in p.availability.foregrounded(enabledLocally: true) { await task.value }
        #expect(p.sent.count == 2)
        #expect(p.shows())
        #expect(p.logs.isEmpty)
    }

    @Test func aRequestInFlightAtSuspensionIsDroppedNotRecordedAsAFailure() async {
        let p = Probe()
        await p.open()
        p.holds = true
        let inFlight = p.availability.screenOpened(hostID: "host-a", enabledLocally: true)
        await p.waitForHeld(1)
        p.availability.suspended()
        p.held.removeFirst().resume(throwing: AnnexTransportError.disconnected)
        await inFlight?.value
        #expect(p.shows())
        #expect(p.logs.isEmpty)
    }

    @Test func foregroundingWithVoiceOffStillLiftsTheSuspension() async {
        let p = Probe()
        p.availability.suspended()
        #expect(p.availability.foregrounded(enabledLocally: false).isEmpty)
        await p.open()
        #expect(p.shows())
    }

    @Test func aRemovedComputerIsForgottenAndNeverAskedAgain() async {
        let p = Probe()
        p.pair("host-b")
        await p.open()
        await p.open("host-b")
        let revision = p.availability.pairingRevision(hostID: "host-a")
        p.availability.removed(hostID: "host-a")
        #expect(!p.shows())
        #expect(p.availability.pairingRevision(hostID: "host-a") == revision + 1)
        // A screen still mounted for it asks once more and finds no pairing: that must not remember it again.
        let binding = p.bindings.removeValue(forKey: "host-a")
        await p.open()
        p.bindings["host-a"] = binding
        for task in p.availability.foregrounded(enabledLocally: true) { await task.value }
        #expect(p.sent.map(\.hostID) == ["host-a", "host-b", "host-b"])
    }

    @Test func aPairingChangeForgetsTheAnswerAndSignalsScreens() async {
        let p = Probe()
        await p.open()
        let revision = p.availability.pairingRevision(hostID: "host-a")
        p.availability.pairingChanged(hostID: "host-a")
        #expect(!p.shows())
        #expect(p.availability.pairingRevision(hostID: "host-a") == revision + 1)
        // Within the 30 s: the old answer is gone, so even an unforced refresh asks.
        p.pair("host-a")
        await p.availability.refresh(hostID: "host-a", enabledLocally: true)?.value
        #expect(p.sent.count == 2)
        #expect(p.sent[1] == p.bindings["host-a"])
        #expect(p.shows())
    }

    @Test func anAnswerFromAnOldPairingNeverShows() async {
        let p = Probe()
        await p.open()
        // A replaced pairing hides at once, before anything says so.
        p.pair("host-a")
        #expect(!p.shows())
        p.holds = true
        let stale = p.availability.screenOpened(hostID: "host-a", enabledLocally: true)
        await p.waitForHeld(1)
        p.pair("host-a")
        p.held.removeFirst().resume(returning: catalog())
        await stale?.value
        #expect(!p.shows())
        p.bindings["host-a"] = nil
        let before = p.sent.count
        await p.open()
        #expect(p.sent.count == before)
        #expect(!p.shows())
    }

    @Test func onlyTheNewestRequestCounts() async {
        let p = Probe()
        p.holds = true
        let first = p.availability.screenOpened(hostID: "host-a", enabledLocally: true)
        await p.waitForHeld(1)
        // An unforced refresh joins the request in flight.
        _ = p.availability.refresh(hostID: "host-a", enabledLocally: true)
        let second = p.availability.screenOpened(hostID: "host-a", enabledLocally: true)
        await p.waitForHeld(2)
        #expect(p.sent.count == 2)
        p.held[1].resume(returning: catalog())
        await second?.value
        p.held[0].resume(throwing: URLError(.timedOut))
        await first?.value
        #expect(p.shows())
        #expect(p.logs.isEmpty)
    }

    @Test func catalogRouteIsAnAuthenticatedGet() {
        #expect(AnnexVoiceRoute.catalog.method == "GET")
        #expect(AnnexVoiceRoute.catalog.path == ["api", "v1", "mobile", "voice", "catalog"])
    }
}

/// No second confirm (#1061): the controller's tap goes straight to the call, or to the one disclosure.
@Suite @MainActor struct CompanionVoiceTapTests {
    private func controller(accepted: Int, broker: CompanionMockVoiceBroker, audio: CompanionMockVoiceAudio,
                            disclosure: CompanionMemoryVoiceDisclosure) -> CompanionVoiceController {
        disclosure.acceptedVersion = accepted
        return CompanionVoiceController(broker: broker, makePeer: { CompanionMockVoicePeer() }, audio: audio,
                                        pathMonitor: CompanionMockVoicePath(), disclosure: disclosure)
    }

    @Test func anAcceptedDisclosureStartsOnTheTapEveryTime() async {
        let broker = CompanionMockVoiceBroker(), disclosure = CompanionMemoryVoiceDisclosure()
        let voice = controller(accepted: CompanionVoiceController.disclosureVersion, broker: broker,
                               audio: CompanionMockVoiceAudio(), disclosure: disclosure)
        for call in 1...2 {
            await voice.start(hostID: "host-a", hostName: "Studio", targetName: "Navi")
            #expect(voice.phase == .live)
            #expect(broker.starts.count == call)
            voice.end()
            voice.dismiss()
        }
        voice.shutdown()
    }

    @Test func anUnacceptedDisclosureShowsOnlyItAndThenNeverAgain() async {
        let broker = CompanionMockVoiceBroker(), audio = CompanionMockVoiceAudio(), disclosure = CompanionMemoryVoiceDisclosure()
        let voice = controller(accepted: 1, broker: broker, audio: audio, disclosure: disclosure)
        await voice.start(hostID: "host-a", hostName: "Studio", targetName: "Navi")
        #expect(voice.phase == .disclosure)
        #expect(broker.starts.isEmpty)
        #expect(audio.permissionRequests == 0)
        await voice.acceptDisclosure()
        #expect(voice.phase == .live)
        #expect(broker.starts.count == 1)
        voice.end()
        voice.dismiss()
        await voice.start(hostID: "host-a", hostName: "Studio", targetName: "Navi")
        #expect(voice.phase == .live)
        voice.shutdown()
    }
}
