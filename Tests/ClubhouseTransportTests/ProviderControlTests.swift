import Foundation
import Testing
@testable import ClubhouseTransport

/// Synthetic edge cases supplement the complete canonical fixtures pinned in SOURCE.json.
@Suite struct ProviderControlTests {

    @Test func canonicalStoppedAcknowledgmentRequiresTheOptInReceipt() throws {
        for item in try AnnexContract.cases("commands/agent.stop.json") {
            let receipt = try #require(item["response"]?["body"]).decode(AnnexCommandReceipt.self)
            guard receipt.status == .completed else { continue }
            let stopped = try #require(receipt.result).decode(AnnexStoppedAcknowledgment.self)
            #expect(stopped.confirmsSleep == (item["request"]?["waitForStopped"] == .bool(true)))
        }
    }

    private let outcome: [String: AnnexJSON] = [
        "agentId": .string("agent"), "savedProvider": .string("claude-code"), "activeProvider": .null,
        "provider": .string("codex-cli"), "state": .string("sleeping"), "expectedState": .string("opaque-state"),
        "available": .bool(true), "availabilityMeaning": .string("local_cli_only"), "instructions": .string("equivalent"),
        "instructionScope": .string("native_primary_only"), "targetRuntime": .string("chat"), "blocked": .null,
        "canSave": .bool(true), "historyRetained": .bool(true), "contextTransferred": .bool(false),
        "nextStart": .string("new_session"), "settingsReset": .array(["model", "effort", "contextWindow", "routing", "resumePointer"].map(AnnexJSON.string)),
    ]
    private func decode<T: Decodable>(_ type: T.Type, _ values: [String: AnnexJSON]) throws -> T {
        try JSONDecoder().decode(type, from: JSONEncoder().encode(AnnexJSON.object(values)))
    }
    private func command(_ kind: AnnexCommand.Kind) throws -> AnnexJSON {
        try JSONDecoder().decode(AnnexJSON.self, from: AnnexCommand(commandID: "cmd", epoch: "epoch", kind: kind).encoded())
    }

    @Test func ordinaryStartAndStopUseTheCurrentBaseEnvelope() throws {
        #expect(try command(.stop(agentID: "agent")) == .object([
            "version": .integer(1), "commandId": .string("cmd"), "epoch": .string("epoch"), "type": .string("agent.stop"), "agentId": .string("agent"),
        ]))
        #expect(try command(.start(agentID: "agent", resume: true)) == .object([
            "version": .integer(1), "commandId": .string("cmd"), "epoch": .string("epoch"), "type": .string("agent.start"), "agentId": .string("agent"), "resume": .bool(true),
        ]))
    }


    @Test func strictResumeNeedsBothProviderAndNativePointer() throws {
        #expect(throws: AnnexTransportError.malformedResponse) { try command(.start(agentID: "agent", resume: true, expectedProvider: "codex-cli")) }
        #expect(throws: AnnexTransportError.malformedResponse) { try command(.start(agentID: "agent", resume: true, expectedSessionID: "native")) }
        #expect(throws: AnnexTransportError.malformedResponse) { try command(.start(agentID: "agent", resume: false, expectedProvider: "codex-cli", expectedSessionID: "native")) }
        let resume = try command(.start(agentID: "agent", resume: true, expectedProvider: "codex-cli", expectedSessionID: "native"))
        #expect(resume["expectedSessionId"]?.string == "native" && resume["sessionId"] == nil)
    }


    @Test(arguments: ["agent_running", "session_capture_failed", "future_desktop_reason"])
    func anyBlockedCodePreventsSave(_ code: String) throws {
        var blocked = outcome; blocked["blocked"] = .string(code)
        let preview = try decode(AnnexProviderPreview.self, blocked)
        #expect(preview.outcome.blocked == code && !preview.outcome.permitsSave)
    }

    @Test func unknownScopeOrContradictoryReadinessDoesNotGrantSave() throws {
        for (key, value) in ["available": AnnexJSON.bool(false), "state": .string("stopping"), "activeProvider": .string("claude-code"),
                             "instructions": .string("unverified"), "availabilityMeaning": .string("future_scope"), "instructionScope": .string("future_scope"),
                             "historyRetained": .bool(false), "contextTransferred": .bool(true)] {
            var invalid = outcome; invalid[key] = value
            #expect(try !decode(AnnexProviderPreview.self, invalid).outcome.permitsSave)
        }
    }

    @Test func stopRequestedAloneDoesNotConfirmExitOrCapture() throws {
        var result: [String: AnnexJSON] = ["agentId": .string("agent"), "stopRequested": .bool(true)]
        #expect(try !decode(AnnexStoppedAcknowledgment.self, result).confirmsSleep)
        result["stopped"] = .bool(true); result["state"] = .string("stopping")
        #expect(try !decode(AnnexStoppedAcknowledgment.self, result).confirmsSleep)
        result["state"] = .string("sleeping")
        #expect(try decode(AnnexStoppedAcknowledgment.self, result).confirmsSleep)
    }

}
