import Foundation
import Testing
@testable import ClubhouseTransport

/// `grant.answer` (grant requests v1): the command the phone sends to answer a Clubhouse grant request.
@Suite struct GrantAnswerCommandTests {
    @Test(arguments: AnnexCommand.GrantAnswer.allCases) func encodesTheRequestAndAnswerOnly(_ answer: AnnexCommand.GrantAnswer) throws {
        let command = AnnexCommand(commandID: "cmd_1", epoch: "e", kind: .answerGrant(requestID: "grant_1", answer: answer))
        #expect(command.type == "grant.answer" && command.agentReference == nil && command.diagnosticOperation == .grantRequest)
        let sent = try JSONDecoder().decode(AnnexJSON.self, from: command.encoded())
        #expect(sent == .object(["version": .integer(1), "commandId": .string("cmd_1"), "epoch": .string("e"), "type": .string("grant.answer"),
                                 "requestId": .string("grant_1"), "answer": .string(answer.rawValue)]))
    }

    @Test func aRetryIsByteForByteTheSameCommand() throws {
        let first = AnnexCommand(commandID: "cmd_1", epoch: "e", kind: .answerGrant(requestID: "grant_1", answer: .allowOnce))
        let retry = AnnexCommand(commandID: "cmd_1", epoch: "e", kind: .answerGrant(requestID: "grant_1", answer: .allowOnce))
        #expect(try first.encoded() == retry.encoded())
    }

    @Test func refusesAnEmptyOrOversizedRequestID() {
        for id in ["", String(repeating: "g", count: 257)] {
            #expect(throws: AnnexTransportError.malformedResponse) {
                try AnnexCommand(commandID: "c", epoch: "e", kind: .answerGrant(requestID: id, answer: .decline)).encoded()
            }
        }
    }

}
