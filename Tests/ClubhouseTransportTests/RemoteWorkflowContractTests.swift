import Foundation
import Testing
@testable import ClubhouseTransport

@Suite struct RemoteWorkflowContractTests {
    @Test func aGroupCreateEncodesOnlyTheDeclaredHumanScopeAndMembership() throws {
        let fixture = try AnnexContract.json("group-create-v1.json")
        let expected = try #require(fixture["submit"]?["body"])
        let kind = AnnexCommand.Kind.groupCreate(.init(name: "Phone planning", projectID: "proj_app", reach: .local,
            autoJoin: true, includeLinkedComputers: false))
        let command = AnnexCommand(commandID: "phone-group-create", epoch: try #require(expected["epoch"]?.string), kind: kind)
        #expect(try JSONDecoder().decode(AnnexJSON.self, from: command.encoded()) == expected)
        #expect(command.agentReference == nil)
        #expect(try AnnexContract.cases("commands/group.create.json").first?["request"] == expected)
        let pending = try #require(fixture["accepted"]?["body"])
        #expect(throws: DecodingError.self) { try pending.decode(AnnexCommandReceipt.self) }
    }

    @Test func handoffCommandsMatchTheSavedActorContract() throws {
        let id = "00000000-0000-4000-8000-000000000016"
        let cases: [(String, Int, AnnexHandoffIntent)] = [
            ("commands/handoff.offer.json", 0, .offer(to: "receiver", task: "Continue the task", brief: "Goal, remaining work and verification.", mode: .worktree)),
            ("commands/handoff.respond.json", 0, .respond(id: id, accept: true)),
            ("commands/handoff.respond.json", 1, .respond(id: id, accept: false, reason: "Keep the task here.")),
            ("commands/handoff.cancel.json", 0, .cancel(id: id))
        ]
        for (file, index, intent) in cases {
            let expected = try #require(try AnnexContract.cases(file)[index]["request"])
            let command = AnnexCommand(commandID: try #require(expected["commandId"]?.string),
                epoch: try #require(expected["epoch"]?.string), kind: .handoff(agentID: "durable_sleepy", intent: intent))
            #expect(try JSONDecoder().decode(AnnexJSON.self, from: command.encoded()) == expected)
            #expect(command.agentReference == "durable_sleepy")
        }
    }

    @Test func decliningCannotSelectAReceiverOrCreateAHelper() throws {
        let invalid: [AnnexHandoffIntent] = [
            .respond(id: "00000000-0000-4000-8000-000000000016", accept: false, targetAgent: "new_helper"),
            .respond(id: "00000000-0000-4000-8000-000000000016", accept: true, targetAgent: "receiver", targetProject: "project"),
            .offer(to: "receiver", task: "", brief: "Brief", mode: .branch),
            .cancel(id: "invalid-id")
        ]
        for intent in invalid {
            #expect(throws: AnnexTransportError.self) {
                try AnnexCommand(epoch: "e", kind: .handoff(agentID: "agent", intent: intent)).encoded()
            }
        }
    }
}


extension RemoteWorkflowContractTests {
    @Test func groupCreationRequiresTheOriginalGetEvenIfPostClaimsCompletion() async throws {
        let fixture = try AnnexContract.json("group-create-v1.json")
        let get = try #require(fixture["recovery"]?["response"])
        var premature = try #require(get["body"])
        if case .object(var fields) = premature {
            fields["result"] = .object(["groupProjectId": .string("unverified-post-result")]); premature = .object(fields)
        }
        let io = AnnexContractIO([
            try AnnexContract.response(try AnnexContract.json("capabilities.json")["response"]),
            .init(status: 200, data: try AnnexContract.encode(premature)), try AnnexContract.response(get)
        ])
        let transport = try await annexContractTransport(io)
        _ = try await transport.read(.capabilities)
        let expected = try #require(fixture["submit"]?["body"])
        let command = AnnexCommand(commandID: "phone-group-create", epoch: try #require(expected["epoch"]?.string),
            kind: .groupCreate(.init(name: "Phone planning", projectID: "proj_app")))
        #expect(try await transport.execute(command).result == get["body"]?["result"])
        let steps = await io.requests.map { "\($0.httpMethod ?? "GET") \($0.url?.path ?? "")\($0.url?.query.map { "?" + $0 } ?? "")" }
        #expect(steps == ["GET /api/v1/mobile/capabilities", "POST /api/v1/mobile/commands?receiptVersion=1",
            "GET /api/v1/mobile/command-receipt?epoch=\(command.epoch)&commandId=phone-group-create"])
    }

    @Test func groupCreateCannotPostWithoutTheDeclaredReceiptProtocol() async throws {
        guard case .object(var fields)? = try AnnexContract.json("capabilities.json")["response"]?["body"] else {
            throw AnnexTransportError.malformedResponse
        }
        fields["commandReceipts"] = nil
        let io = AnnexContractIO([.init(status: 200, data: try AnnexContract.encode(.object(fields)))])
        let transport = try await annexContractTransport(io)
        let caps = try await transport.read(.capabilities)
        let command = AnnexCommand(epoch: try #require(caps["epoch"]?.string), kind: .groupCreate(.init(name: "Project group")))
        await #expect(throws: AnnexTransportError.unsupportedCapability("commandReceipts")) { try await transport.execute(command) }
        #expect(await io.requests.count == 1)
    }

    @Test func groupNamesAndScopeIDsCannotContainControlCharactersOrExceedDesktopLimits() throws {
        for input in [AnnexGroupCreate(name: " "), .init(name: String(repeating: "a", count: 101)),
                      .init(name: "Group\nname"), .init(name: "Group", projectID: "invalid\0id")] {
            #expect(throws: AnnexTransportError.self) { try AnnexCommand(epoch: "e", kind: .groupCreate(input)).encoded() }
        }
        let app = AnnexCommand(epoch: "e", kind: .groupCreate(.init(name: "App group", reach: .network)))
        let body = try JSONDecoder().decode(AnnexJSON.self, from: app.encoded())
        #expect(body["scope"] == .object(["level": .string("app"), "reach": .string("network")]))
        #expect(body["scope"]?["projectId"] == nil)
    }
}
