import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

@MainActor struct CompanionVoiceProviderReasonTests {
    private func binding() -> CompanionVoicePairingBinding {
        .init(hostID: UUID().uuidString, incarnation: UUID(), epoch: UUID())
    }
    private func reply(_ status: Int, _ body: String = "") -> AnnexHTTPResponse {
        .init(status: status, data: Data(body.utf8))
    }
    @Test func catalogFallbackIsOnceAndSharedWithSession() async throws {
        let b = binding()
        var routes: [AnnexVoiceRoute] = []
        _ = try await CompanionVoiceWire.negotiated(binding: b) { route, _ in
            routes.append(route); return reply(404)
        }
        #expect(routes == [.catalogWithProviderReason, .catalog])
        _ = try await CompanionVoiceWire.negotiated(binding: b, request: .init(offerSDP: "o", clientSessionID: "c", disclosureVersion: 2, resumeOf: nil)) { route, data in
            #expect(route == .start)
            let body = try JSONDecoder().decode(AnnexJSON.self, from: data!)
            #expect(body["capabilities"] == nil)
            return reply(400)
        }
        CompanionVoiceWire.connectionChanged(hostID: b.hostID)
        _ = try await CompanionVoiceWire.negotiated(binding: b) { route, _ in
            #expect(route == .catalogWithProviderReason); return reply(200)
        }
        let replacement = CompanionVoicePairingBinding(hostID: b.hostID, incarnation: UUID(), epoch: UUID())
        _ = try await CompanionVoiceWire.negotiated(binding: replacement) { route, _ in
            #expect(route == .catalogWithProviderReason); return reply(200)
        }
    }
    @Test func sessionFallbackAndOtherErrors() async throws {
        for status in [400, 409, 401, 500] {
            var bodies: [AnnexJSON] = []
            _ = try await CompanionVoiceWire.negotiated(binding: binding(), request: .init(offerSDP: "o", clientSessionID: "c", disclosureVersion: 2, resumeOf: nil)) { _, data in
                bodies.append(try JSONDecoder().decode(AnnexJSON.self, from: data!))
                return reply(status, #"{"code":"bad_request"}"#)
            }
            #expect(bodies.count == (status == 400 ? 2 : 1))
            #expect(bodies[0]["capabilities"] == .array([.string("provider_reason"), .string("replace_own")]))
            if bodies.count == 2 { #expect(bodies[1]["capabilities"] == nil) }
        }
        var calls = 0
        _ = try await CompanionVoiceWire.negotiated(binding: binding()) { _, _ in calls += 1; return reply(409) }
        #expect(calls == 1)
    }
    @Test func providerReasonShowsDisabledCallAndVerbatimRefusal() async {
        let b = binding()
        let availability = CompanionVoiceAvailability(binding: { _ in b }, fetch: { _ in
            reply(200, #"{"availability":{"voice":{"enabled":false,"provider":"Azure Voice Live","disclosureVersion":2,"reasons":["provider_unsupported_for_paired_calls"]}}}"#)
        }, log: { _ in })
        await availability.screenOpened(hostID: b.hostID, enabledLocally: true)?.value
        #expect(availability.showsCallButton(hostID: b.hostID, enabledLocally: true))
        #expect(!availability.showsCall(hostID: b.hostID, enabledLocally: true))
        #expect(availability.callSubtitle(hostID: b.hostID) == CompanionVoiceWire.providerUnsupportedMessage)
        for (code, message) in [("provider_unsupported_for_paired_calls", "Host's exact words."), ("future_code", "A new refusal.")] {
            let failure = CompanionVoiceWire.failure(from: reply(409, "{\"code\":\"\(code)\",\"message\":\"\(message)\"}"))
            #expect(failure.message == message)
            #expect(failure.stopsAutomaticRecovery)
            #expect(CompanionVoiceFailure.offersRetry(failure, canStart: true) == (code != "provider_unsupported_for_paired_calls"))
        }
        #expect(CompanionVoiceWire.failure(from: reply(409, #"{"code":"provider_unsupported_for_paired_calls","message":""}"#)).message == CompanionVoiceWire.providerUnsupportedMessage)
    }
    @Test func only409UsesHostTextAndOtherStatusesKeepTheirMapping() {
        for code in ["future_code", "provider_unsupported_for_paired_calls"] {
            let body = "{\"code\":\"\(code)\",\"message\":\"Host text\"}"
            #expect(CompanionVoiceWire.failure(from: reply(401, body)) == .notPaired)
            #expect(CompanionVoiceWire.failure(from: reply(404, body)) == .updateDesktop)
            #expect(CompanionVoiceWire.failure(from: reply(429, body)) == .rateLimited(retryAfterSeconds: 60))
            #expect(CompanionVoiceWire.failure(from: reply(500, body)) == .unknown(code: code))
        }
    }
    @Test func hostDisplayTextIsTrimmedFlattenedAndBounded() throws {
        func failure(_ text: String) throws -> CompanionVoiceFailure {
            let data = try JSONEncoder().encode(AnnexJSON.object([
                "code": .string("provider_unsupported_for_paired_calls"), "message": .string(text)
            ]))
            return CompanionVoiceWire.failure(from: .init(status: 409, data: data))
        }
        #expect(try failure("  Host\r\n\twords\u{0000}\u{001B} here  ").message == "Host words here")
        #expect(try failure(String(repeating: "x", count: 201)).message == String(repeating: "x", count: 199) + "…")
        #expect(try failure(" \n\t ").message == CompanionVoiceWire.providerUnsupportedMessage)
        #expect(try failure("**literal** <host>").message == "**literal** <host>")
    }
    @Test func actionableCatalogRefusalsPrecedeProviderPresentation() {
        for (reason, version, expected) in [
            ("voice_off", 2, CompanionVoiceHiddenReason.voiceOff),
            ("dispatcher_off", 2, .dispatcherOff),
            ("provider_unsupported_for_paired_calls", 1, .disclosureVersion)
        ] {
            let response = reply(200, "{\"availability\":{\"voice\":{\"enabled\":false,\"disclosureVersion\":\(version),\"reasons\":[\"provider_unsupported_for_paired_calls\",\"\(reason)\"]}}}")
            let verdict = CompanionVoiceWire.availability(from: response, disclosureVersion: 2)
            guard case .hidden(let reasons) = verdict else { Issue.record("Expected actionable refusal, got \(verdict)"); continue }
            #expect(reasons.contains(expected))
        }
    }
    @Test func uncoded400StartIsNeverRetried() async throws {
        var calls = 0
        _ = try await CompanionVoiceWire.negotiated(binding: binding(), request: .init(offerSDP: "o", clientSessionID: "c", disclosureVersion: 2, resumeOf: nil)) { _, _ in
            calls += 1
            return reply(400)
        }
        #expect(calls == 1)
    }

}
