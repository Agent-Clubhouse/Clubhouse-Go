import Foundation
import Testing
@testable import ClubhouseTransport

@Suite struct RemoteWorkflowRouteTests {
    private let epoch = "00000000-0000-4000-8000-000000000001"
    private func fixture(_ file: String, _ name: String) throws -> AnnexJSON {
        try #require(try AnnexContract.json(file)[name])
    }
    @Test func handoffPagesAndTargetsUseTheDeclaredGetRoutesOnly() async throws {
        let list = try fixture("handoffs-v1.json", "list"), targets = try fixture("handoffs-v1.json", "targets")
        let io = AnnexContractIO([try AnnexContract.response(try AnnexContract.json("capabilities.json")["response"]),
            try AnnexContract.response(list["response"]), try AnnexContract.response(targets["response"])])
        let transport = try await annexContractTransport(io)
        _ = try await transport.read(.capabilities)
        #expect(try await transport.read(.handoffs(agentID: "durable_sleepy", epoch: epoch)) == list["response"]?["body"])
        #expect(try await transport.read(.handoffTargets(agentID: "durable_sleepy", id: "00000000-0000-4000-8000-900000000001", epoch: epoch)) == targets["response"]?["body"])
        let requests = await io.requests
        #expect(requests.map { $0.httpMethod ?? "GET" } == ["GET", "GET", "GET"])
        #expect(requests[1].url?.path == list["request"]?["path"]?.string)
        #expect(requests[2].url?.path == "/api/v1/mobile/agents/durable_sleepy/handoff-targets")
        #expect(requests[2].url?.query == "id=00000000-0000-4000-8000-900000000001")
    }

    @Test func aRolePostAcknowledgesOnlyAndTheOriginalGetCarriesItsOutcome() async throws {
        let view = try fixture("group-roles-v1.json", "view"), ack = try fixture("group-roles-v1.json", "acknowledgement")
        let outcome = try fixture("group-roles-v1.json", "outcome")
        let io = AnnexContractIO([try AnnexContract.response(try AnnexContract.json("capabilities.json")["response"]),
            try AnnexContract.response(view["response"]), try AnnexContract.response(ack["response"]), try AnnexContract.response(outcome["response"])])
        let transport = try await annexContractTransport(io)
        _ = try await transport.read(.capabilities)
        #expect(try await transport.read(.groupRoles(groupID: "phone_roles", epoch: epoch)) == view["response"]?["body"])
        let change = AnnexGroupRoleChange(operation: "00000000-0000-4000-8000-000000000001", groupID: "phone_roles",
            agentID: "durable_sleepy", role: .lead, mode: .ask, revision: String(repeating: "a", count: 64))
        try await transport.submitGroupRole(change, epoch: epoch)
        #expect(try await transport.read(.groupRoleOutcome(groupID: change.groupID, operation: change.operation, epoch: epoch)) == outcome["response"]?["body"])
        let requests = await io.requests
        #expect(requests.map { "\($0.httpMethod ?? "GET") \($0.url?.path ?? "")" } == [
            "GET /api/v1/mobile/capabilities", "GET /api/v1/group-projects/phone_roles/roles",
            "POST /api/v1/group-projects/phone_roles/roles", "GET /api/v1/group-projects/phone_roles/roles/operations/\(change.operation)"
        ])
        #expect(try JSONDecoder().decode(AnnexJSON.self, from: #require(requests[2].httpBody)) == ack["request"]?["body"])
    }

    @Test func anOriginalRoleOperationCannotBeReadOrWrittenOnAnotherEpoch() async throws {
        let io = AnnexContractIO([try AnnexContract.response(try AnnexContract.json("capabilities.json")["response"])])
        let transport = try await annexContractTransport(io)
        _ = try await transport.read(.capabilities)
        let change = AnnexGroupRoleChange(operation: "00000000-0000-4000-8000-000000000001", groupID: "phone_roles",
            agentID: "durable_sleepy", role: .lead, mode: .ask, revision: String(repeating: "a", count: 64))
        await #expect(throws: AnnexTransportError.self) { try await transport.submitGroupRole(change, epoch: "old-epoch") }
        await #expect(throws: AnnexTransportError.self) {
            try await transport.read(.groupRoleOutcome(groupID: change.groupID, operation: change.operation, epoch: "old-epoch"))
        }
        #expect(await io.requests.count == 1)
    }

    @Test func withoutControlRoleAndHandoffReadsNeverBecomeRequests() async throws {
        guard case .object(var fields)? = try AnnexContract.json("capabilities.json")["response"]?["body"] else { throw AnnexTransportError.malformedResponse }
        fields["controlAvailable"] = .bool(false)
        let io = AnnexContractIO([.init(status: 200, data: try AnnexContract.encode(.object(fields)))])
        let transport = try await annexContractTransport(io)
        _ = try await transport.read(.capabilities)
        await #expect(throws: AnnexTransportError.self) { try await transport.read(.groupRoles(groupID: "phone_roles", epoch: epoch)) }
        await #expect(throws: AnnexTransportError.self) { try await transport.read(.handoffs(agentID: "durable_sleepy", epoch: epoch)) }
        #expect(await io.requests.count == 1)
    }
    @Test(arguments: [URLError.Code.cannotFindHost, .cannotConnectToHost, .notConnectedToInternet, .timedOut, .networkConnectionLost, .cancelled, .secureConnectionFailed])
    func roleWritesDistinguishOnlyProvenPreConnectionFailures(code: URLError.Code) async throws {
        let io = AnnexContractIO([try AnnexContract.response(try AnnexContract.json("capabilities.json")["response"])])
        let transport = try await annexContractTransport(io)
        _ = try await transport.read(.capabilities)
        await io.failNextPost(code)
        let change = AnnexGroupRoleChange(operation: "00000000-0000-4000-8000-000000000001", groupID: "phone_roles",
            agentID: "durable_sleepy", role: .lead, mode: .ask, revision: String(repeating: "a", count: 64))
        do { try await transport.submitGroupRole(change, epoch: epoch); Issue.record("The role POST failed") }
        catch {
            if [URLError.Code.cannotFindHost, .cannotConnectToHost, .notConnectedToInternet].contains(code) { #expect(error as? AnnexTransportError == .commandNotSent) }
            else { #expect((error as? URLError)?.code == code, "Timeout, connection loss, cancellation and TLS failures stay ambiguous") }
        }
        #expect(await io.requests.map { $0.httpMethod ?? "GET" } == ["GET", "POST"], "No automatic role POST retry or invented receipt lookup")
    }

}
