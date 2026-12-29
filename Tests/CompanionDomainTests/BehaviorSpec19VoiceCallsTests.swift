import Foundation
import Testing
import AnnexTestSupport
@testable import ClubhouseTransport
@testable import CompanionDomain

/// The pairing and the computer's answers behind the real live broker, summary source and availability probe.
@MainActor private final class Spec19Computer {
    let hostID = "host-19"
    var binding: CompanionVoicePairingBinding
    var routes: [AnnexVoiceRoute] = []
    var bodies: [Data] = []
    var reply: (AnnexVoiceRoute) throws -> AnnexHTTPResponse = { _ in .init(status: 200, data: Data()) }

    init() { binding = .init(hostID: "host-19", incarnation: UUID(), epoch: UUID()) }

    func repair() { binding = .init(hostID: hostID, incarnation: UUID(), epoch: UUID()) }
    func send(_ route: AnnexVoiceRoute, _ body: Data?) throws -> AnnexHTTPResponse {
        routes.append(route)
        if let body { bodies.append(body) }
        return try reply(route)
    }
    func broker() -> CompanionLiveVoiceBroker {
        .init(binding: { _ in self.binding }, send: { _, route, body in try self.send(route, body) })
    }
    func source(_ broker: CompanionLiveVoiceBroker) -> CompanionLiveVoiceSummarySource {
        .init(pairing: { broker.afterCallPairing(hostID: $0, sessionID: $1) },
              send: { _, route in try self.send(route, nil) })
    }
}

/// The availability check the test holds in flight.
@MainActor private final class Spec19Held {
    var holds = false
    var continuation: CheckedContinuation<AnnexHTTPResponse, Never>?
}

private func response(_ json: AnnexJSON, status: Int = 200) -> AnnexHTTPResponse {
    .init(status: status, data: (try? JSONEncoder().encode(json)) ?? Data())
}

private func refusal(_ code: String, status: Int) -> AnnexHTTPResponse {
    response(.object(["error": .string(code)]), status: status)
}

/// Wave 2 binding for Domain 19 (`voice-call-availability-and-consent.feature`,
/// `voice-call-session-and-after-call.feature`) over the real availability probe, call controller, live broker,
/// summary source, after-call card and wire decoding, with the debug media fakes.
///
/// Desktop-host-only: provider selection, the host's permission and pairing checks, recording and summary writing,
/// and keeping a permission request open after a spoken "yes". Transport counterpart: `VoiceTransportTests`.
@Suite @MainActor struct BehaviorSpec19VoiceCallsTests {
    @MainActor private struct Call {
        let broker = CompanionMockVoiceBroker()
        let audio = CompanionMockVoiceAudio()
        let disclosure: CompanionMemoryVoiceDisclosure
        let controller: CompanionVoiceController

        init(accepted: Int = CompanionVoiceController.disclosureVersion, live: CompanionVoiceBroker? = nil) {
            disclosure = CompanionMemoryVoiceDisclosure(acceptedVersion: accepted)
            controller = CompanionVoiceController(
                broker: live ?? broker,
                makePeer: { CompanionMockVoicePeer() }, audio: audio, pathMonitor: CompanionMockVoicePath(),
                disclosure: disclosure, clock: AnnexManualClock().clock)
        }
        func start() async { await controller.start(hostID: "host-19", hostName: "Studio", targetName: "Dispatcher") }
    }

    private func cases(_ key: String) throws -> [(inputs: AnnexJSON, expected: AnnexJSON)] {
        let entries = try #require(BehaviorSpecFixtures.array(try BehaviorSpecFixtures.json("voice-calls.json")[key]))
        #expect(!entries.isEmpty)
        return try entries.map { (try #require($0["inputs"]), try #require($0["expected"])) }
    }

    private func catalog(enabled: Bool, reasons: [String]) -> AnnexHTTPResponse {
        response(.object(["availability": .object(["voice": .object([
            "enabled": .bool(enabled), "reasons": .array(reasons.map { .string($0) }),
            "disclosureVersion": .integer(Int64(CompanionVoiceController.disclosureVersion))])])]))
    }

    private func availability(_ computer: Spec19Computer,
                              fetch: (@MainActor (CompanionVoicePairingBinding) async throws -> AnnexHTTPResponse)? = nil)
        -> CompanionVoiceAvailability {
        .init(binding: { _ in computer.binding }, fetch: fetch ?? { _ in try computer.send(.catalog, nil) },
              clock: AnnexManualClock().clock, log: { _ in })
    }

    @Test func desktopOnlyProviderShowsADisabledCallWithItsReason() async throws {
        for (inputs, expected) in try cases("availability") {
            let capabilities = try #require(BehaviorSpecFixtures.stringArray(inputs["capabilities"]))
            let computer = Spec19Computer()
            _ = try await CompanionVoiceWire.negotiated(binding: computer.binding) { try computer.send($0, $1) }
            #expect(computer.routes == [.catalogWithProviderReason])
            let body = try JSONDecoder().decode(AnnexJSON.self, from: CompanionVoiceWire.startBody(.init(
                offerSDP: "v=0", clientSessionID: "c", disclosureVersion: 2, resumeOf: nil, voiceID: nil)))
            let advertised = BehaviorSpecFixtures.stringArray(body["capabilities"]) ?? []
            #expect(capabilities.allSatisfy(advertised.contains))

            let probe = availability(computer)
            for phase in ["Before", "After"] {
                #expect(BehaviorSpecFixtures.bool(expected["enabled\(phase)"]) != nil)
                let enabled = BehaviorSpecFixtures.bool(expected["enabled\(phase)"]) == true
                let reasons = try #require(BehaviorSpecFixtures.stringArray(expected["reasons\(phase)"]))
                computer.reply = { _ in self.catalog(enabled: enabled, reasons: reasons) }
                await probe.refresh(hostID: computer.hostID, enabledLocally: true, force: true)?.value
                #expect(probe.showsCall(hostID: computer.hostID, enabledLocally: true) == enabled)
                #expect(probe.showsCallButton(hostID: computer.hostID, enabledLocally: true))
                #expect(probe.callSubtitle(hostID: computer.hostID)
                        == (reasons.isEmpty ? nil : CompanionVoiceWire.providerUnsupportedMessage))
            }
        }
    }

    @Test func repairingForgetsTheOldAnswerAndIgnoresItsLateReply() async throws {
        for (_, expected) in try cases("pairing") {
            let computer = Spec19Computer()
            let oldRefusal = try #require(expected["oldRefusal"]?.string)
            let check = Spec19Held()
            let probe = availability(computer) { _ in
                if check.holds { return await withCheckedContinuation { check.continuation = $0 } }
                return self.catalog(enabled: true, reasons: [])
            }
            await probe.refresh(hostID: computer.hostID, enabledLocally: true)?.value
            #expect(probe.showsCall(hostID: computer.hostID, enabledLocally: true))
            check.holds = true
            let waiting = probe.refresh(hostID: computer.hostID, enabledLocally: true, force: true)
            try await waitUntil("the old check to be in flight") { check.continuation != nil }

            computer.repair()
            probe.pairingChanged(hostID: computer.hostID)
            #expect(!probe.showsCall(hostID: computer.hostID, enabledLocally: true))
            check.continuation?.resume(returning: catalog(enabled: true, reasons: []))
            await waiting?.value
            #expect(!probe.showsCall(hostID: computer.hostID, enabledLocally: true))
            // What the retired pairing is told by the computer.
            #expect(CompanionVoiceWire.availability(from: refusal(oldRefusal, status: 401),
                                                    disclosureVersion: CompanionVoiceController.disclosureVersion)
                    == .hidden([.notPaired]))

            check.holds = false
            await probe.refresh(hostID: computer.hostID, enabledLocally: true, force: true)?.value
            #expect(probe.showsCall(hostID: computer.hostID, enabledLocally: true)
                    == BehaviorSpecFixtures.bool(expected["currentEnabled"]))
        }
    }

    @Test func theCurrentDisclosureIsRequiredBeforeAnyStart() async throws {
        for (inputs, expected) in try cases("disclosure") {
            let behind = Int(try #require(inputs["versionsBehind"]?.integer))
            let call = Call(accepted: CompanionVoiceController.disclosureVersion - behind)
            await call.start()
            #expect(call.controller.phase == .disclosure)
            #expect(Int64(call.broker.starts.count) == expected["startsBeforeAcceptance"]?.integer)
            #expect(call.audio.permissionRequests == 0 && !call.audio.active)
            call.controller.dismiss()
            #expect(call.controller.phase == .idle)
            await call.start()
            await call.controller.acceptDisclosure()
            #expect(call.controller.phase == .live)
            #expect(Int64(call.broker.starts.count) == expected["startsAfterAcceptance"]?.integer)

            // A computer on a newer disclosure refuses the start: no session, and the notice shows again.
            let computer = Spec19Computer()
            let code = try #require(expected["refusal"]?.string)
            computer.reply = { _ in refusal(code, status: 409) }
            let refused = Call(live: computer.broker())
            await refused.start()
            #expect(refused.controller.phase == .disclosure && refused.controller.sessionID == nil)
            #expect(refused.disclosure.acceptedVersion == 0 && !refused.audio.active)
            #expect(computer.routes == [.start])
        }
    }

    @Test func decliningTheMicrophoneConnectsNothing() async throws {
        for (_, expected) in try cases("disclosure") {
            let call = Call()
            call.audio.microphoneAllowed = false
            await call.start()
            #expect(call.controller.phase == .failed(.microphoneDenied))
            #expect(Int64(call.broker.starts.count) == expected["startsBeforeAcceptance"]?.integer)
            #expect(!call.audio.active)
        }
    }

    @Test func losingPairedCallPermissionEndsTheCallAndRefusesTheNext() async throws {
        for (_, expected) in try cases("revocation") {
            let call = Call()
            await call.start()
            #expect(call.controller.phase == .live)
            let session = try #require(call.controller.sessionID)
            let reason = try #require(expected["endReason"]?.string)
            let event = try #require(CompanionVoiceWire.event(type: "voice.ended", payload: .object([
                "sessionId": .string(session), "reason": .string(reason)])))
            call.controller.handle(event, hostID: "host-19")
            #expect(call.controller.phase == .ended(.revoked))
            #expect(!call.audio.active)
            #expect(Int64(call.controller.phase.holdsMicrophone ? 1 : 0) == expected["remainingCalls"]?.integer)
            call.controller.dismiss()
            #expect(call.controller.phase == .idle && !call.controller.isPresented)

            let code = try #require(expected["nextStartRefusal"]?.string)
            let next = try #require(CompanionVoiceWire.failure(code: code, retryAfter: nil))
            #expect(next == .voiceOff)
            call.broker.startResults = [.fail(next)]
            await call.start()
            #expect(call.controller.phase == .failed(next) && !call.audio.active)
        }
    }

    @Test func hangingUpEndsTheComputersCallAndTheNextCallStartsClean() async throws {
        for (inputs, _) in try cases("records") {
            let spoken = try #require(BehaviorSpecFixtures.array(inputs["turns"])?.last?["text"]?.string)
            let call = Call()
            await call.start()
            let first = try #require(call.controller.sessionID)
            call.controller.handle(.transcript(speaker: .voice, text: spoken, itemID: "1", isFinal: true,
                                               sessionID: first), hostID: "host-19")
            #expect(call.controller.lines.map(\.text) == [spoken])
            call.controller.end()
            try await waitUntil("the hang-up to reach the computer") { call.broker.hangUps == [first] }
            #expect(call.controller.phase == .idle && !call.audio.active)
            await call.start()
            #expect(call.controller.sessionID != first && call.controller.lines.isEmpty)
        }
    }

    /// The computer ends the call over the live connection; the same Dispatcher then takes a typed message.
    @Test func aHostEndedCallLeavesAnOutcomeAndTheDispatcherChatTakesAMessage() async throws {
        for (_, expected) in try cases("revocation") {
            let reason = try #require(expected["endReason"]?.string)
            let message = try #require(try cases("records").first?.inputs["summary"]?.string)
            func dispatcher(voiceCallActive: Bool) -> AnnexJSON {
                .object(["enabled": .bool(true), "projectId": .string("__dispatcher__"),
                         "voiceCallActive": .bool(voiceCallActive), "agent": .object([
                            "id": .string("dispatcher"), "name": .string("Dispatcher"), "kind": .string("durable"),
                            "projectId": .string("__dispatcher__"), "status": .string("idle"), "isDispatcher": .bool(true)])])
            }
            let h = try await LiveServiceHarness.start(configure: {
                await $0.setFeature("dispatcher", .object(["version": .integer(1), "enabled": .bool(true),
                    "projectId": .string("__dispatcher__"), "snapshotField": .string("dispatcher"),
                    "event": .string("dispatcher:changed")]))
            })
            defer { h.stop() }
            await h.transport.emit(h.snapshotEvent(["dispatcher": dispatcher(voiceCallActive: true)]))
            try await h.waitUntil { h.host?.dispatcherAgent != nil && h.host?.dispatcher?.voiceCallActive == true }
            let target = try #require(h.host?.dispatcherAgent?.id)
            await h.transport.setRead("chat", LiveServiceHarness.chatSnapshot(session: "dispatcher-chat"))
            await h.store.load(target)
            #expect(h.store.isDispatcherVoiceLocked(target) && !h.store.canSend(target))

            let call = Call()
            // The app root's wiring from the live service to the call.
            h.service.onVoiceEvent = { call.controller.handle($1, hostID: $0) }
            await call.controller.start(hostID: LiveServiceHarness.hostID, hostName: "Studio", targetName: "Dispatcher")
            let session = try #require(call.controller.sessionID)
            await h.transport.emit(.message(.init(type: "voice.ended", payload: .object([
                "sessionId": .string(session), "reason": .string(reason)]))))
            try await h.waitUntil { call.controller.phase == .ended(.revoked) }
            #expect(!call.audio.active)
            call.controller.dismiss()
            #expect(!call.controller.isPresented && call.controller.lines.isEmpty)

            await h.transport.emit(.message(.init(type: "dispatcher:changed", payload: dispatcher(voiceCallActive: false))))
            try await h.waitUntil { h.store.canSend(target) }
            h.store.drafts[target] = message
            await h.store.sendDraft(to: target)
            #expect(await h.transport.executed.map(\.kind)
                    == [.send(agentID: "dispatcher", sessionID: "dispatcher-chat", text: message, attachmentIDs: [])])
        }
    }

    /// One ended call on a real pairing, returning what its records are read with.
    private func endedCall(_ computer: Spec19Computer) async throws
        -> (broker: CompanionLiveVoiceBroker, record: CompanionVoiceCallRecord) {
        computer.reply = { route in
            route == .start ? response(.object(["sessionId": .string("call-19"), "answerSdp": .string("v=0 answer")]))
                : response(.object([:]))
        }
        let broker = computer.broker()
        let session = try await broker.start(hostID: computer.hostID, .init(offerSDP: "v=0", clientSessionID: "client",
            disclosureVersion: CompanionVoiceController.disclosureVersion, resumeOf: nil, voiceID: nil))
        await broker.hangUp(hostID: computer.hostID, sessionID: session.sessionID)
        return (broker, .init(hostID: computer.hostID, sessionIDs: [session.sessionID], outcome: .ended(.hangup)))
    }

    private func turns(_ json: AnnexJSON) throws -> AnnexJSON {
        .array(try #require(BehaviorSpecFixtures.array(json)).map {
            .object(["speaker": $0["speaker"] ?? .null, "text": $0["text"] ?? .null])
        })
    }

    @Test func onlyThePairingThatMadeTheCallReadsItsRecords() async throws {
        for (inputs, expected) in try cases("records") {
            let summary = try #require(inputs["summary"]?.string)
            let status = try #require(expected["summaryStatus"]?.string)
            let gone = try #require(expected["readRefusal"]?.string)
            let raw = try #require(inputs["turns"])
            let spoken = try turns(raw)
            let computer = Spec19Computer()
            let (broker, record) = try await endedCall(computer)
            computer.reply = { route in
                if case .transcript = route { return response(.object(["turns": spoken])) }
                return response(.object(["status": .string(status), "summary": .string(summary)]))
            }
            let source = computer.source(broker)
            let afterCall = CompanionVoiceAfterCall(source: source)
            afterCall.callFinalized(record)
            try await waitUntil("the summary") { afterCall.card?.summary == .written(summary) }
            await afterCall.loadTranscript()
            guard case .loaded(let read, nil) = afterCall.transcript else { Issue.record("Expected a transcript"); return }
            #expect(read.map(\.text) == BehaviorSpecFixtures.array(spoken)?.compactMap { $0["text"]?.string })
            #expect(read.map(\.speaker) == [.person, .voice])

            // Another phone never started this call: the same refusal as an unknown id.
            let other = Spec19Computer()
            let stranger = other.source(other.broker())
            await #expect(throws: CompanionVoiceFailure.sessionGone) {
                try await stranger.summary(hostID: other.hostID, sessionID: "call-19")
            }
            await #expect(throws: CompanionVoiceFailure.sessionGone) {
                try await source.summary(hostID: computer.hostID, sessionID: "unknown")
            }
            #expect(other.routes.isEmpty)
            #expect(CompanionVoiceWire.failure(from: refusal(gone, status: 404)) == .sessionGone)

            // The same phone, paired again, asks for nothing and is told the call is gone.
            computer.repair()
            let requests = computer.routes.count
            await #expect(throws: CompanionVoiceFailure.sessionGone) {
                try await source.transcript(hostID: computer.hostID, sessionID: "call-19", cursor: nil)
            }
            #expect(computer.routes.count == requests)
        }
    }

    @Test func aReplyArrivingAfterRePairingIsDiscarded() async throws {
        let entry = try #require(try cases("records").first)
        let summary = try #require(entry.inputs["summary"]?.string)
        let status = try #require(entry.expected["summaryStatus"]?.string)
        let computer = Spec19Computer()
        let (broker, _) = try await endedCall(computer)
        computer.reply = { _ in
            computer.repair()
            return response(.object(["status": .string(status), "summary": .string(summary)]))
        }
        await #expect(throws: CompanionVoiceFailure.sessionGone) {
            try await computer.source(broker).summary(hostID: computer.hostID, sessionID: "call-19")
        }
    }

    @Test func aPendingSummaryShowsNoTextUntilTheReadyEvent() async throws {
        let entry = try #require(try cases("records").first)
        let summary = try #require(entry.inputs["summary"]?.string)
        let ready = try #require(entry.expected["summaryStatus"]?.string)
        let computer = Spec19Computer()
        let (broker, record) = try await endedCall(computer)
        var written = false
        computer.reply = { _ in
            response(.object(["status": .string(written ? ready : "pending"), "summary": .string(summary)]))
        }
        let clock = AnnexManualClock()
        let afterCall = CompanionVoiceAfterCall(source: computer.source(broker), clock: clock.clock)
        afterCall.callFinalized(record)
        await clock.waitForSleepers()
        #expect(afterCall.card?.summary == .pending)

        written = true
        let event = try #require(CompanionVoiceWire.event(type: "voice.summary_ready",
                                                          payload: .object(["sessionId": .string("call-19")])))
        guard case .summaryReady(let session, _) = event else { Issue.record("Expected summary_ready"); return }
        afterCall.summaryReady(hostID: computer.hostID, sessionID: session)
        try await waitUntil("the written summary") { afterCall.card?.summary == .written(summary) }
    }

    @Test func anExpiredTranscriptCursorRereadsFromTheStartOnce() async throws {
        let inputs = try #require(try cases("records").first).inputs
        let first = try #require(BehaviorSpecFixtures.array(inputs["turns"])?.first)
        let spoken = try turns(.array([first]))
        let text = try #require(first["text"]?.string)
        let computer = Spec19Computer()
        let (broker, record) = try await endedCall(computer)
        computer.reply = { route in
            switch route {
            case .transcript(_, "stale"): refusal("cursor_expired", status: 410)
            case .transcript: response(.object(["turns": spoken, "nextCursor": .string("stale")]))
            default: response(.object(["status": .string("unavailable")]))
            }
        }
        let afterCall = CompanionVoiceAfterCall(source: computer.source(broker))
        afterCall.callFinalized(record)
        try await waitUntil("the summary answer") { afterCall.card?.summary == .unavailable }
        await afterCall.loadTranscript()
        let before = computer.routes.count
        await afterCall.loadTranscript()
        #expect(Array(computer.routes.dropFirst(before)) == [.transcript(sessionID: "call-19", cursor: "stale"),
                                                             .transcript(sessionID: "call-19", cursor: nil)])
        guard case .loaded(let turns, _) = afterCall.transcript else { Issue.record("Expected a transcript"); return }
        #expect(turns.map(\.text) == [text])
    }
}
