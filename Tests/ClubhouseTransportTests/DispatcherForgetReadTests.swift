import Foundation
import Testing
@testable import ClubhouseTransport

@Suite struct DispatcherForgetReadTests {
    private func fixture(_ file: String) throws -> AnnexJSON {
        let path = AnnexContract.directory.deletingLastPathComponent().appending(path: "DispatcherForget/" + file)
        return try JSONDecoder().decode(AnnexJSON.self, from: Data(contentsOf: path))
    }
    @Test(arguments: ["off", "offWithMemory"])
    func offSettingsKeepsOnlyTheContractual404Body(name: String) async throws {
        let response = try #require(try fixture("dispatcher-settings.json")[name]?["response"])
        let body = try #require(response["body"])
        #expect(response["status"]?.integer == 404)
        let io = AnnexContractIO([try AnnexContract.response(response)])
        let transport = try await annexContractTransport(io)
        #expect(try await transport.read(.dispatcherSettings) == body)
        let requests = await io.requests
        #expect(requests.count == 1 && requests[0].httpMethod == "GET")
        #expect(requests[0].url?.path == "/api/v1/mobile/dispatcher/settings")
    }
    @Test(arguments: [403, 404])
    func refusalOrMalformedOffConfirmationNeverBecomesAuthority(status: Int) async throws {
        for body in [#"{"error":"dispatcher_off","forgetEverything":{"expectedState":42}}"#,
                     #"{"error":"other_error","forgetEverything":{"expectedState":"synthetic"}}"#] {
            let io = AnnexContractIO([.init(status: status, data: Data(body.utf8))])
            let transport = try await annexContractTransport(io)
            await #expect(throws: AnnexTransportError.self) { _ = try await transport.read(.dispatcherSettings) }
            #expect(await io.requests.allSatisfy { $0.httpMethod == "GET" })
        }
        // Even a valid-looking body at 403 cannot authorize the action.
        let io = AnnexContractIO([.init(status: status, data: Data(#"{"error":"dispatcher_off","forgetEverything":{"expectedState":null}}"#.utf8))])
        let transport = try await annexContractTransport(io)
        if status == 403 {
            await #expect(throws: AnnexTransportError.self) { _ = try await transport.read(.dispatcherSettings) }
        } else {
            #expect(try await transport.read(.dispatcherSettings)["forgetEverything"]?["expectedState"] == .null)
        }
    }
    @Test func offExceptionDoesNotApplyToOtherReadRoutes() async throws {
        let response = try #require(try fixture("dispatcher-settings.json")["offWithMemory"]?["response"])
        let io = AnnexContractIO([try AnnexContract.response(response)])
        let transport = try await annexContractTransport(io)
        await #expect(throws: AnnexTransportError.self) { _ = try await transport.read(.agentSettings(agentID: "synthetic")) }
    }
    @Test func forgetCommandContainsOnlyTheOpaqueExpectedStateBeyondItsEnvelope() throws {
        for item in try fixture("dispatcher.forgetEverything.json")["cases"].list where item["name"]?.string?.hasPrefix("accepted") == true {
            let request = try #require(item["request"])
            let token = try #require(request["expectedState"]?.string)
            let command = AnnexCommand(commandID: "synthetic-id", epoch: "synthetic-epoch", kind: .forgetDispatcherEverything(expectedState: token))
            let json = try JSONDecoder().decode(AnnexJSON.self, from: command.encoded())
            guard case .object(let fields) = json else { Issue.record("Command must be an object"); return }
            #expect(Set(fields.keys) == ["version", "commandId", "epoch", "type", "expectedState"])
            #expect(json["expectedState"]?.string == token)
            #expect(json["type"]?.string == "dispatcher.forgetEverything")
        }
    }
}
