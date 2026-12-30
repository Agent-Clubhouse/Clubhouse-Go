import CryptoKit
import Foundation
import Testing
import AnnexTestSupport
@testable import ClubhouseTransport
@testable import CompanionDomain

/// Domain 10, `grant-approval-digest-parity.feature`: the phone reads a waiting request, works out the desktop's digest for
/// it, and sends it with the answer. The desktop's own checks of that digest aren't exercised here.
@Suite @MainActor struct BehaviorSpec10GrantDigestParityTests {
    /// Builds the command the live service sends.
    private final class AnsweringService: CompanionService {
        var sent: [AnnexJSON] = []
        func answerGrantRequest(_ request: CompanionGrantRequest, answer: CompanionGrantRequest.Answer, updateMode: AnnexUpdateMode?, clientCommandID: String) async throws {
            let command = AnnexCommand(commandID: clientCommandID, epoch: "e", kind: .answerGrant(
                requestID: request.id, answer: answer, updateMode: updateMode, reviewedDigest: request.digestToSend(for: answer)))
            sent.append(try JSONDecoder().decode(AnnexJSON.self, from: command.encoded()))
        }
    }

    private func fixture() throws -> AnnexJSON { try BehaviorSpecFixtures.json("grant-approval-digest-parity.json") }
    private func decoded(_ item: AnnexJSON) throws -> CompanionGrantRequest {
        let row = try #require(item["request"])
        return try #require(CompanionLiveService.grantRequests(from: .array([row]), hostID: "mac").first)
    }
    /// What goes out when a person answers through the store. Nil when nothing did.
    private func sent(_ request: CompanionGrantRequest, _ answer: CompanionGrantRequest.Answer) async -> AnnexJSON? {
        let service = AnsweringService(), store = CompanionStore(service: service)
        var request = request
        request.expiresAt = nil   // The fixture's requests have a fixed date.
        var host = CompanionHost(id: "mac", name: "MacBook", endpoint: "", connection: .connected, projects: [])
        host.canControl = true
        host.grantRequests = [request]
        store.apply(.hosts([host]))
        await store.answer(request, with: answer)
        return service.sent.first
    }

    @Test func everyReviewHasTheDesktopsDigest() async throws {
        let vectors = try fixture()["vectors"].arrayValue
        #expect(vectors.count == 11)
        #expect(Set(vectors.compactMap { $0["reviewType"]?.string }) == ["deleteReview", "remoteCreateReview", "browserEvaluateReview", "grantChangeReview",
                                                                       "importReview", "agentReview", "connection"])
        for vector in vectors {
            let id = vector["id"]?.string ?? ""
            let canonical = try #require(vector["canonical"]?.string), digest = try #require(vector["sha256Hex"]?.string)
            let request = try decoded(vector)
            let view = try #require(CompanionGrantReview.reviewView(for: request) ?? CompanionGrantReview.connectionView(for: request), "\(id)")
            #expect(view.canonical == canonical, "\(id)")
            // An independent hash of the fixture's bytes, so a wrong fixture can't pass either.
            #expect(SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined() == digest, "\(id)")
            #expect(request.reviewedDigest == digest && request.requiresReviewedDigest && request.canAllowGrant, "\(id)")
            for answer in [try #require(request.allowAnswer), .decline] {
                let command = await sent(request, answer)
                #expect(command?["reviewedDigest"]?.string == digest && command?["answer"]?.string == answer.rawValue, "\(id)")
            }
            #expect(!CompanionGrantReviewSection.sections(for: request).isEmpty || request.arguments != nil, "\(id) is shown before Allow")
        }
    }

    @Test func requestsWithoutAReviewSendNoDigest() async throws {
        let plain = try fixture()["plainRequests"].arrayValue
        #expect(plain.compactMap { $0["id"]?.string } == ["connection-read", "file-offer"])
        for item in plain {
            let request = try decoded(item)
            #expect(!request.requiresReviewedDigest && request.reviewedDigest == nil && request.canAllowGrant)
            for answer in [try #require(request.allowAnswer), .decline] {
                let command = await sent(request, answer)
                #expect(command != nil && command?["reviewedDigest"] == nil)
            }
        }
    }

    @Test func declineWorksWithoutADigestButAllowDoesNot() async throws {
        for vector in try fixture()["vectors"].arrayValue {
            var request = try decoded(vector)
            request.reviewUnavailable = true
            let allow = try #require(request.allowAnswer)
            #expect(await sent(request, allow) == nil)
            let declined = await sent(request, .decline)
            #expect(declined?["answer"]?.string == "decline" && declined?["reviewedDigest"] == nil)
        }
    }

    @Test func thePhoneSaysItShowsEveryReviewThatNeedsAFeature() throws {
        let document = try fixture()
        let needed = Set((document["vectors"].arrayValue + document["plainRequests"].arrayValue)
            .flatMap { $0["requiredFeatures"].arrayValue.compactMap(\.string) })
        #expect(needed == Set(AnnexClientInfo.approvalFeatures.split(separator: ",").map(String.init)))
    }
}
