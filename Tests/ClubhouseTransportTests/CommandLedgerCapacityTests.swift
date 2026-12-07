import AnnexTestSupport
import Foundation
import Testing
@testable import ClubhouseTransport

private actor LedgerDesktop {
    private let disposition: AnnexCommandReceipt.Status
    private var unresolved: Set<String>
    private(set) var requests: [URLRequest] = []
    init(disposition: AnnexCommandReceipt.Status = .completed, unresolved: Set<String> = []) {
        self.disposition = disposition; self.unresolved = unresolved
    }
    func resolve(_ id: String) { unresolved.remove(id) }
    func perform(_ request: URLRequest) throws -> AnnexHTTPResponse {
        requests.append(request)
        if request.url?.path.hasSuffix("capabilities") == true {
            guard case .object(var fields)? = try AnnexContract.json("capabilities.json")["response"]?["body"] else {
                throw AnnexTransportError.malformedResponse
            }
            fields["epoch"] = .string("ledger-epoch")
            return .init(status: 200, data: try AnnexContract.encode(.object(fields)))
        }
        let id: String
        if request.httpMethod == "POST" {
            let command = try JSONDecoder().decode(AnnexJSON.self, from: request.httpBody ?? Data())
            id = command["commandId"]?.string ?? ""
            if unresolved.contains(id) { throw URLError(.networkConnectionLost) }
            return try response(id: id, pending: true)
        }
        guard request.url?.path == "/api/v1/mobile/command-receipt" else { throw AnnexTransportError.invalidEndpoint }
        guard let url = request.url else { throw AnnexTransportError.invalidEndpoint }
        id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "commandId" }?.value ?? ""
        if unresolved.contains(id) { return .init(status: 503, data: Data()) }
        return try response(id: id, pending: false)
    }
    private func response(id: String, pending: Bool) throws -> AnnexHTTPResponse {
        var fields: [String: AnnexJSON] = ["version": .integer(1), "epoch": .string("ledger-epoch"),
            "commandId": .string(id), "status": .string(pending ? "pending" : disposition.rawValue)]
        if !pending, disposition != .completed {
            fields["error"] = .object(["code": .string("fixture_refusal"), "message": .string("Fixture refusal")])
        }
        return .init(status: pending ? 202 : 200, data: try AnnexContract.encode(.object(fields)))
    }
    func openWebSocket(_ request: URLRequest) throws -> any AnnexWebSocket { throw AnnexTransportError.disconnected }
}

private struct LedgerDesktopIO: AnnexIO {
    let desktop: LedgerDesktop
    func perform(_ request: URLRequest) async throws -> AnnexHTTPResponse { try await desktop.perform(request) }
    func openWebSocket(_ request: URLRequest) async throws -> any AnnexWebSocket { try await desktop.openWebSocket(request) }
}

@Suite struct CommandLedgerCapacityTests {
    private func command(_ id: String, agent: String = "agent") -> AnnexCommand {
        .init(commandID: id, epoch: "ledger-epoch", kind: .stop(agentID: agent))
    }
    private func transport(_ desktop: LedgerDesktop, clock: AnnexManualClock, capacity: Int = 256) async throws -> AnnexTransport {
        let host = try TrustedAnnexHost(endpoint: .init(host: "127.0.0.1", port: 7432),
            verifiedHostID: "01:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef",
            verifiedCertificatePin: .init(sha256: String(repeating: "ab", count: 32)))
        let credentials = MemoryAnnexCredentialStore()
        await credentials.save(try AnnexCredential(bearerToken: "fixture-only"), for: host.hostID)
        let transport = AnnexTransport(host: host, credentials: credentials, io: LedgerDesktopIO(desktop: desktop),
            commandCapacity: capacity, telemetry: AnnexTelemetry(), clock: clock.clock)
        _ = try await transport.read(.capabilities)
        return transport
    }

    @Test func threeHundredCompletedCommandsWithinOneHourAllReachTheDesktop() async throws {
        let clock = AnnexManualClock()
        let desktop = LedgerDesktop()
        let transport = try await transport(desktop, clock: clock)
        let start = clock.now
        for index in 0..<300 {
            #expect(try await transport.execute(command("completed-\(index)")).status == .completed)
            clock.advance(by: .seconds(1))
        }
        #expect(clock.now.timeIntervalSince(start) == 300, "All commands are within the advertised one-hour retry window")
        let posts = await desktop.requests.filter { $0.httpMethod == "POST" }
        #expect(posts.count == 300)
        let ids = try posts.map { try JSONDecoder().decode(AnnexJSON.self, from: $0.httpBody ?? Data())["commandId"]?.string }
        #expect(ids == (0..<300).map { "completed-\($0)" })
    }

    @Test func unresolvedCommandsAloneStillFillTheBoundedLedger() async throws {
        let clock = AnnexManualClock()
        let desktop = LedgerDesktop(unresolved: ["pending-0", "pending-1", "pending-2"])
        let transport = try await transport(desktop, clock: clock, capacity: 3)
        for index in 0..<3 {
            let command = command("pending-\(index)")
            await #expect(throws: AnnexTransportError.commandOutcomeUnknown(commandID: command.commandID)) {
                try await transport.execute(command)
            }
        }
        let count = await desktop.requests.count
        await #expect(throws: AnnexTransportError.queueOverflow) { try await transport.execute(command("overflow")) }
        #expect(await desktop.requests.count == count, "A full unresolved ledger refuses before IO")
        await #expect(throws: AnnexTransportError.duplicateCommandConflict) {
            try await transport.execute(command("pending-0", agent: "changed-agent"))
        }
        #expect(await desktop.requests.count == count)
    }

    @Test(arguments: [AnnexCommandReceipt.Status.completed, .failed, .rejected])
    func everyFinalDispositionCanMakeRoomForANewCommand(disposition: AnnexCommandReceipt.Status) async throws {
        let clock = AnnexManualClock()
        let desktop = LedgerDesktop(disposition: disposition)
        let transport = try await transport(desktop, clock: clock, capacity: 1)
        #expect(try await transport.execute(command("old-final")).status == disposition)
        clock.advance(by: .seconds(1))
        #expect(try await transport.execute(command("new-final")).status == disposition)
        #expect(await desktop.requests.filter { $0.httpMethod == "POST" }.count == 2)
    }

    @Test func theOldestResolvedReceiptIsEvictedAndRecoveryStaysGetOnly() async throws {
        let clock = AnnexManualClock()
        let desktop = LedgerDesktop()
        let transport = try await transport(desktop, clock: clock, capacity: 2)
        let oldest = command("oldest"), newer = command("newer")
        _ = try await transport.execute(oldest)
        clock.advance(by: .seconds(1))
        _ = try await transport.execute(newer)
        clock.advance(by: .seconds(1))
        _ = try await transport.execute(command("newest"))
        let before = await desktop.requests.count
        _ = try await transport.execute(newer)
        #expect(await desktop.requests.count == before, "The newer resolved receipt remains cached")
        #expect(try await transport.recoverCommandReceipt(oldest).status == .completed)
        let requests = await desktop.requests
        #expect(requests.count == before + 1 && requests.last?.httpMethod == "GET")
        #expect(requests.last?.url?.path == "/api/v1/mobile/command-receipt")
        let recoveredURL = try #require(requests.last?.url)
        #expect(URLComponents(url: recoveredURL, resolvingAgainstBaseURL: false)?.queryItems == [
            .init(name: "epoch", value: oldest.epoch), .init(name: "commandId", value: oldest.commandID)
        ])
        #expect(requests.filter { $0.httpMethod == "POST" }.count == 3, "Recovering an evicted receipt cannot re-POST it")
    }

    @Test func resolvingAnOldUnknownCommandMakesRoomWithoutEvictingOtherUnknowns() async throws {
        let clock = AnnexManualClock()
        let desktop = LedgerDesktop(unresolved: ["unknown", "other-unknown"])
        let transport = try await transport(desktop, clock: clock, capacity: 2)
        let original = command("unknown"), other = command("other-unknown")
        for pending in [original, other] {
            await #expect(throws: AnnexTransportError.commandOutcomeUnknown(commandID: pending.commandID)) {
                try await transport.execute(pending)
            }
        }
        await desktop.resolve("unknown")
        #expect(try await transport.recoverCommandReceipt(original).status == .completed)
        #expect(try await transport.execute(command("fresh")).status == .completed)
        let before = await desktop.requests.count
        await #expect(throws: AnnexTransportError.duplicateCommandConflict) {
            try await transport.execute(command("other-unknown", agent: "changed-agent"))
        }
        #expect(await desktop.requests.count == before, "The other unresolved original digest remains protected")
    }
}
