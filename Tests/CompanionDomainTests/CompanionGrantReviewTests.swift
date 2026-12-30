import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

// The digest a reviewed grant answer carries, against the desktop's own (GrantReviewVectors.swift), and what a request may be
// answered with.

private let vectors = try! JSONDecoder().decode(AnnexJSON.self, from: Data(GrantReviewVectors.json.utf8))

struct GrantReviewVector: CustomTestStringConvertible, Sendable {
    let name: String, row: AnnexJSON, required: Bool, digest: String?, canonical: String?
    var testDescription: String { name }
    static let all = vectors["vectors"].arrayValue.map { item in
        Self(name: item["name"]?.string ?? "", row: item["request"] ?? .null, required: item["required"].boolValue,
             digest: item["digest"]?.string, canonical: item["canonical"]?.string)
    }
    static func named(_ name: String) throws -> AnnexJSON { try #require(all.first { $0.name == name }?.row, "\(name)") }
}

private func request(_ row: AnnexJSON) throws -> CompanionGrantRequest {
    guard case .object(var fields) = row else { throw AnnexTransportError.malformedResponse }
    // The desktop's shortest examples leave these out.
    fields["projectId"] = fields["projectId"] ?? .string("demo")
    fields["agent"] = fields["agent"] ?? .object(["agentId": .string("dispatcher")])
    return try #require(CompanionLiveService.grantRequests(from: .array([.object(fields)]), hostID: "mac").first)
}
private func changed(_ row: AnnexJSON, _ edit: (inout [String: AnnexJSON]) -> Void) throws -> CompanionGrantRequest {
    guard case .object(var fields) = row else { throw AnnexTransportError.malformedResponse }
    edit(&fields)
    return try request(.object(fields))
}
private func body(_ request: CompanionGrantRequest, _ answer: AnnexCommand.GrantAnswer) throws -> AnnexJSON {
    try JSONDecoder().decode(AnnexJSON.self, from: AnnexCommand(commandID: "c", epoch: "e", kind: .answerGrant(
        requestID: request.id, answer: answer, reviewedDigest: request.digestToSend(for: answer))).encoded())
}

@MainActor struct CompanionGrantReviewTests {
    // MARK: Desktop parity

    @Test(arguments: GrantReviewVector.all) func matchesTheDesktop(_ vector: GrantReviewVector) throws {
        let row = try request(vector.row)
        #expect(row.requiresReviewedDigest == vector.required && row.reviewedDigest == vector.digest)
        if let canonical = vector.canonical {
            #expect((CompanionGrantReview.reviewView(for: row) ?? CompanionGrantReview.connectionView(for: row))?.canonical == canonical)
        }
        // Allow needs the digest when the desktop does; Decline carries it when there is one and never waits for it.
        #expect(row.canAllowGrant == (!vector.required || vector.digest != nil))
        #expect(row.canDeclineGrant)
        #expect(try body(row, .decline)["reviewedDigest"]?.string == vector.digest)
        #expect(try body(row, .allowOnce)["reviewedDigest"]?.string == vector.digest)
    }

    @Test func theVectorsCoverEveryReview() throws {
        let rows = GrantReviewVector.all.filter { $0.digest != nil }.map(\.row)
        for key in ["agentReview", "importReview", "deleteReview", "remoteCreateReview", "browserEvaluateReview", "grantChangeReview"] {
            #expect(rows.contains { $0[key] != nil }, "\(key)")
        }
        #expect(GrantReviewVector.all.filter { $0.name.hasPrefix("desktop ") }.count == 10)
    }

    @Test func keysSortByUTF16CodeUnit() throws {
        let keys = try #require(vectors["keys"]), text = try #require(keys["text"]?.string)
        let canonical = CompanionCanonicalJSON.string(try JSONDecoder().decode(AnnexJSON.self, from: Data(text.utf8)))
        #expect(canonical == keys["canonical"]?.string)
        // Case counts, digits aren't numbers, and a character outside the BMP sorts by its surrogate.
        for (first, second) in [("helperTargets", "helpers"), ("10", "2"), ("\u{1F600}", "\u{FFFD}")] {
            #expect(CompanionCanonicalJSON.string(.object([first: .null, second: .null])) == "{\"\(first)\":null,\"\(second)\":null}")
        }
    }

    @Test func numbersReadAsJavaScriptWritesThem() throws {
        let numbers = vectors["numbers"].arrayValue.map { Optional($0).arrayValue.compactMap(\.string) }
        try #require(numbers.count > 80)
        for pair in numbers {
            #expect(CompanionCanonicalJSON.string(try JSONDecoder().decode(AnnexJSON.self, from: Data(pair[0].utf8))) == pair[1])
        }
        #expect(CompanionCanonicalJSON.string(.number(-0.0)) == "0" && CompanionCanonicalJSON.string(.number(.infinity)) == "null")
    }

    @Test func stringsEscapeAsJSONStringify() {
        #expect(CompanionCanonicalJSON.string(.string("a/b\"\\\u{8}\u{c}\n\r\t\u{1}\u{1f}\u{7f}\u{2028}é😀"))
                == "\"a/b\\\"\\\\\\b\\f\\n\\r\\t\\u0001\\u001f\u{7f}\u{2028}é😀\"")
    }

    @Test func emptyTextIsNotMissingText() throws {
        let row = try GrantReviewVector.named("agentReviewNoText")
        let missing = try request(row)
        let empty = try changed(row) { $0["arguments"] = .string("") }
        #expect(missing.rawArguments == nil && empty.rawArguments == "" && empty.arguments == nil)
        #expect(missing.reviewedDigest != empty.reviewedDigest)
        #expect(try changed(row) { $0["details"] = .string("") }.reviewedDigest == missing.reviewedDigest)
    }

    // MARK: Limits

    @Test func aReviewStopsAt20000Bytes() throws {
        let row = try GrantReviewVector.named("agentReviewNoText")
        let small = try changed(row) { $0["details"] = .string("x") }
        let used = try #require(CompanionGrantReview.reviewView(for: small)?.canonical).utf8.count - 1
        let fits = try changed(row) { $0["details"] = .string(String(repeating: "x", count: 20_000 - used)) }
        let over = try changed(row) { $0["details"] = .string(String(repeating: "x", count: 20_001 - used)) }
        #expect(fits.canAllowGrant && fits.reviewedDigest != nil)
        #expect(!over.canAllowGrant && over.reviewedDigest == nil && over.requiresReviewedDigest && over.canDeclineGrant)
        // Bytes, not characters.
        #expect(try changed(row) { $0["details"] = .string(String(repeating: "é", count: 10_000)) }.reviewedDigest == nil)
    }

    @Test func aConnectionStopsAt4000Characters() throws {
        let row = try GrantReviewVector.named("connectionRelayed")
        func padded(_ length: Int) throws -> CompanionGrantRequest {
            let start = #"{"from":"A","to":"B","note":""#, end = #""}"#
            return try changed(row) { $0["arguments"] = .string(start + String(repeating: "x", count: length - start.count - end.count) + end) }
        }
        #expect(try padded(4000).canAllowGrant)
        #expect(try !padded(4001).canAllowGrant)
    }

    // MARK: Answers

    @Test func anEmptyAnswerListOffersNothing() throws {
        let row = try GrantReviewVector.named("unavailable")
        let none = try changed(row) { $0["answers"] = .array([]) }
        #expect(none.answers.isEmpty && !none.canAllowGrant && !none.canDeclineGrant && none.reviewUnavailable)
        #expect(try changed(row) { $0["answers"] = nil }.answers.isEmpty, "An unavailable review never gets a made-up answer")
        #expect(try changed(try GrantReviewVector.named("plain")) { $0["answers"] = .array([]) }.answers.isEmpty)
        #expect(try changed(try GrantReviewVector.named("plain")) { $0["answers"] = nil }.answers == [.allowOnce, .decline])
    }

    @Test func aFileOfferNeverCarriesADigest() throws {
        let offer = try request(try GrantReviewVector.named("fileOffer"))
        #expect(offer.canAllowGrant && offer.canDeclineGrant)
        // Not even one with another review beside it.
        let mixed = try changed(try GrantReviewVector.named("connectionLocal")) { $0["fileOfferReview"] = offer.fileOfferReview }
        for row in [offer, mixed] {
            for answer in [AnnexCommand.GrantAnswer.allowOnce, .decline] { #expect(try body(row, answer)["reviewedDigest"] == nil) }
        }
    }

    @Test func aFileOfferOutcomeTakesNoAnswer() throws {
        let outcome = try changed(try GrantReviewVector.named("plain")) {
            $0["fileOfferOutcome"] = .object(["state": .string("received")])
        }
        #expect(!outcome.canAllowGrant && !outcome.canDeclineGrant)
    }

    @Test func theStoreHoldsBackAllowButNeverDecline() async throws {
        let service = ReviewService(), store = CompanionStore(service: service)
        var blocked = try request(try GrantReviewVector.named("deleteSavePatchWrongTool"))
        blocked.agentID = "planner"; blocked.projectID = "p1"
        var host = CompanionHost(id: "mac", name: "MacBook", endpoint: "", connection: .connected, projects: [
            .init(id: "p1", name: "P1", agents: [.init(id: blocked.agentTarget, name: "Planner", subtitle: "", status: .idle)])])
        host.canControl = true; host.grantRequests = [blocked]
        store.apply(.hosts([host]))
        await store.answer(blocked, with: .allowOnce)
        #expect(service.answers.isEmpty && store.notices[.grantAnswer(slot: blocked.slot)] == CompanionGrantRequestError.reviewUnavailableMessage)
        await store.answer(blocked, with: .decline)
        #expect(service.answers == [.decline] && store.hosts[0].grantRequests.isEmpty)
    }

    @Test func aChangedReviewGetsANewCommandID() async throws {
        let service = ReviewService(), store = CompanionStore(service: service)
        let row = try GrantReviewVector.named("agentReview")
        let first = try request(row), second = try changed(row) { $0["details"] = .string("Changed") }
        var host = CompanionHost(id: "mac", name: "MacBook", endpoint: "", connection: .connected, projects: [])
        host.canControl = true; host.grantRequests = [first]
        store.apply(.hosts([host]))
        service.isLost = true
        await store.answer(first, with: .allowOnce)
        await store.answer(first, with: .allowOnce)
        await store.answer(second, with: .allowOnce)
        try #require(service.commandIDs.count == 3)
        #expect(service.commandIDs[0] == service.commandIDs[1] && service.commandIDs[1] != service.commandIDs[2])
    }

    @Test func refusalsHaveASentence() {
        for code in ["grant_request_changed", "review_unavailable", "invalid_review"] {
            #expect(CompanionGrantRequestError.message(code: code, message: "Said by the desktop.") == "Said by the desktop.")
            let own = CompanionGrantRequestError.message(code: code, message: code)
            #expect(own.contains("computer") && !own.contains(code) && own != CompanionGrantRequestError.message(code: "other", message: nil))
        }
    }

    // MARK: Requests without a listed agent

    @Test func appAndRelayedRequestsShowInNeedsYouWithoutAChat() throws {
        func appRow(_ name: String) throws -> CompanionGrantRequest {
            try changed(try GrantReviewVector.named(name)) {
                $0["projectId"] = .string("__app__"); $0["agent"] = .object(["agentId": .string("__app__"), "name": .string("Clubhouse")])
            }
        }
        let offer = try appRow("fileOffer"), relayed = try request(try GrantReviewVector.named("connectionRelayed"))
        var outcome = try appRow("plain")
        outcome.id = "file_offer_outcome_1"; outcome.answers = []; outcome.fileOfferOutcome = .object(["state": .string("received")])
        let store = CompanionStore(service: ReviewService())
        var host = CompanionHost(id: "mac", name: "MacBook", endpoint: "", connection: .connected, projects: [])
        host.canControl = true; host.grantRequests = [offer, relayed, outcome]
        store.apply(.hosts([host]))
        let items = store.attentionItems()
        #expect(Set(items.compactMap(\.grantRequest?.id)) == [offer.id, relayed.id, outcome.id])
        #expect(items.allSatisfy { $0.grantRequest?.showsWithoutAgent == true } && store.homeAttentionItems().isEmpty)
        #expect(store.needsYouBadgeCount == 2, "An outcome is news, not a question")
        #expect(items.first { $0.grantRequest?.id == relayed.id }?.projectName == "Desk")

        // The computer that holds it is connected here too, so its own row is the one to answer.
        var origin = CompanionHost(id: "m", name: "Desk", endpoint: "", connection: .connected, projects: [])
        origin.canControl = true
        store.apply(.hosts([host, origin]))
        #expect(!store.attentionItems().contains { $0.grantRequest?.id == relayed.id })
    }

    // MARK: What the person reads

    @Test func everyReviewIsShownWholeInPlainWords() throws {
        func sections(_ name: String) throws -> [CompanionGrantReviewSection] {
            CompanionGrantReviewSection.sections(for: try request(try GrantReviewVector.named(name)))
        }
        func value(_ label: String, _ section: CompanionGrantReviewSection?) -> String? { section?.rows.first { $0.label == label }?.value }
        let agent = try sections("agentReview")
        #expect(agent.map(\.id) == ["agent", "complete"])
        #expect(value("Name", agent[0]) == "Builder 😀" && value("Template", agent[0]) == "Reviewer" && value("Connect to Dispatcher", agent[0]) == "Yes")
        #expect(agent[0].notes.count == 2 && agent[0].notes[0].contains("⟦U+0001⟧"), "Hidden characters are spelled out")
        #expect(agent[1].code?.contains("\"maxHelpers\": 4") == true, "Settings the summary leaves out are in the complete review")
        #expect(value("Commit", try sections("importReview").first) == "abc")
        let deletion = try sections("deleteSavePatch")
        #expect(deletion[0].title == "Delete w" && deletion[0].warnings.contains { $0.contains("patch") } && value("Worktree", deletion[0]) == "Delete")
        #expect(value("Left out", try sections("remoteCreate").first) == "b, a")
        #expect(try sections("browser")[0].code?.contains("fetch(\"/a\")") == true)
        let change = try sections("grantChange")[0]
        #expect(value("Change", change) == "Off → Allow" && change.notes == ["Still asks first through All agents."] && change.warnings.count == 1)
        let file = try sections("fileOffer")[0]
        #expect(value("File", file) == "a.txt" && value("Sent by", file) == "River" && value("From", file) == "Desk" && value("Size", file) != nil)
        #expect(try sections("plain").isEmpty)
    }

    @Test func detailsShowUnlessTheyRepeatWhatIsBesideThem() throws {
        let row = try GrantReviewVector.named("importReview")
        #expect(try request(row).additionalDetails == "Import")
        #expect(try changed(row) { $0["detail"] = .string("Import") }.additionalDetails == nil)
        #expect(try changed(row) { $0["detail"] = .string("A"); $0["details"] = .string("A\n\n{}") }.additionalDetails == nil)
    }
}

@MainActor private final class ReviewService: CompanionService {
    var answers: [CompanionGrantRequest.Answer] = []
    var commandIDs: [String] = []
    var isLost = false
    func answerGrantRequest(_ request: CompanionGrantRequest, answer: CompanionGrantRequest.Answer, updateMode: AnnexUpdateMode?, clientCommandID: String) async throws {
        answers.append(answer); commandIDs.append(clientCommandID)
        if isLost { throw CompanionServiceError.uncertain("lost") }
    }
}
