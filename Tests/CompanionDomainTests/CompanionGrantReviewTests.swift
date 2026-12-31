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
        #expect(agent.map(\.id) == ["agent"])
        #expect(value("Name", agent[0]) == "Builder 😀" && value("Template", agent[0]) == "Reviewer" && value("Connect to Dispatcher", agent[0]) == "Yes")
        #expect(agent[0].notes.count == 2 && agent[0].notes[0].contains("⟦U+0001⟧"), "Hidden characters are spelled out")
        #expect(value("Max helpers", agent[0]) == "4" && value("Setting: ratio", agent[0]) == "0.1")
        let raw = CompanionGrantReviewSection.rawReview(for: try request(try GrantReviewVector.named("agentReview")))
        #expect(raw?.contains("\"maxHelpers\": 4") == true, "The request as sent is still there to read")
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

    // Raw details are closed by default, so each of these has to be in the summary.

    private func summary(_ key: String, _ json: String, vector: String = "plain") throws -> [CompanionGrantReviewSection] {
        let review = try JSONDecoder().decode(AnnexJSON.self, from: Data(json.utf8))
        return CompanionGrantReviewSection.sections(for: try changed(try GrantReviewVector.named(vector)) { $0[key] = review })
    }
    private func values(_ label: String, _ sections: [CompanionGrantReviewSection]) -> [String] {
        sections.flatMap(\.rows).filter { $0.label == label }.map(\.value)
    }

    @Test func aNewAgentShowsEverySettingAndPartUpFront() throws {
        let agent = try summary("agentReview", #"""
        {"importId":"i","projectId":"p","projectPath":"/projects/p","name":"Willow","templateName":"Reviewer","connectToDispatcher":true,
         "settings":{"orchestrator":"codex-cli","model":"m1","effort":"high","contextWindow":"1m","access":"full_access","freeAgentMode":true,
           "sandbox":"danger-full-access","approvalPolicy":"never","idleSleep":"never","helperTemplateId":"helper-t",
           "orchestration":{"orchestrate":true,"access":"bypass","control":"hands-off","maxHelpers":7,"crossProjectHelpers":true,
             "connectToDispatcher":false,"autoHelpers":true,"later":"x"},
           "grants":[{"action":"agent.create","target":{"kind":"project","project":{"path":"/projects/q"}},"mode":"allow"},
                     {"action":"connection.manage","target":{"kind":"any"},"mode":"ask"}],
           "somethingNew":{"a":1}},
         "setup":{"version":2,"mcps":["playwright"],"skills":["review"],"blocks":["identity"],
           "plugins":[{"id":"on","enabled":true,"excludedConstituents":["hook"]},{"id":"off","enabled":false,"excludedConstituents":[]}]},
         "effects":["Leave it asleep."],"alsoNew":true}
        """#)
        #expect(agent.count == 1 && agent[0].id == "agent")
        let expected = [("Name", "Willow"), ("Template", "Reviewer"), ("Project", "/projects/p"), ("CLI", "codex-cli"), ("Model", "m1"),
                        ("Effort", "high"), ("Context window", "1m"), ("Access", "Full access"), ("Sandbox", "No sandbox"),
                        ("Approval policy", "Never ask"), ("Auto-sleep", "Never"), ("Helper template", "helper-t"),
                        ("Can start helpers", "Yes"), ("Helper access", "Full access"), ("Helper approvals", "None"), ("Max helpers", "7"),
                        ("Helpers in other projects", "Yes"), ("Auto provider for helpers", "Yes"), ("Dispatcher setting", "No"),
                        ("Orchestration: later", "x"), ("Setting: somethingNew", #"{"a":1}"#), ("MCP servers", "playwright"),
                        ("Skills", "review"), ("Instruction blocks", "identity"), ("Plugins", "on (without hook)"),
                        ("Connect to Dispatcher", "Yes"), ("alsoNew", "true")]
        for (label, value) in expected { #expect(values(label, agent) == [value], "\(label)") }
        #expect(values("Permission", agent) == [#"agent.create on project (project {"path":"/projects/q"}) → Allow"#,
                                               "connection.manage on any → Ask first"])
        #expect(agent[0].warnings.count == 4 && agent[0].notes == ["Leave it asleep."])
        for word in ["Full access", "No sandbox", "never asks", "helpers"] { #expect(agent[0].warnings.contains { $0.contains(word) }, "\(word)") }
    }

    @Test func freeAgentModeCountsOnlyWithoutAnAccessLevel() throws {
        let free = try summary("agentReview", #"{"name":"a","settings":{"freeAgentMode":true}}"#)
        #expect(values("Access", free) == ["Free Agent Mode"] && free[0].warnings.count == 1)
        let ask = try summary("agentReview", #"{"name":"a","settings":{"access":"ask","freeAgentMode":false}}"#)
        #expect(values("Access", ask) == ["Ask first"] && ask[0].warnings.isEmpty)
    }

    @Test func otherReviewsShowEverySecurityFieldUpFront() throws {
        let repository = try summary("importReview", #"""
        {"id":"i","agentId":"a","url":"https://x/y","branch":"b","commit":"c1","destination":"/d","parent":"/","defaultBranch":"main",
         "headCommit":"c2","parentIdentity":"1:2","createdAt":1,"expiresAt":2,"effects":["Clone"],"submodules":true}
        """#)
        #expect(repository[0].rows.map(\.value) == ["https://x/y", "b", "c1", "/d", "/", "main", "c2", "true"])

        let deletion = try summary("deleteReview", #"""
        {"items":[{"index":0,"requestedProject":"p","requestedAgent":"w","status":"ready","worktree":"delete","helpers":"dispose","force":true,
          "target":{"project":"p","agentId":"a","name":"w","worktreePath":"/w","branch":"wb",
            "work":{"isValid":true,"branch":"wb","uncommittedFiles":[{}],"unpushedCommits":[{},{}],"hasRemote":false}},
          "helperTargets":[{"project":"p","agentId":"h","name":"helper","worktreePath":"/h","branch":"hb",
            "work":{"isValid":false,"checkError":"git failed","uncommittedFiles":[],"unpushedCommits":[],"hasRemote":true}}]}]}
        """#)
        for (label, value) in [("Project", "p"), ("Worktree", "Delete"), ("Folder", "/w"), ("Branch", "wb"), ("Helpers", "Delete"),
                               ("Its helpers", "helper (hb, /h)")] {
            #expect(values(label, deletion) == [value], "\(label)")
        }
        for words in ["Force is on", "1 uncommitted file and 2 unpushed commits", "no remote", "git failed"] {
            #expect(deletion[0].warnings.contains { $0.contains(words) }, "\(words)")
        }

        let group = try summary("remoteCreateReview", #"""
        {"machine":"AA:BB","machineName":"Desk","name":"G","scopeLabel":"The whole app","membershipLabel":"All","excluded":[]}
        """#)
        #expect(group[0].rows.map(\.value) == ["Desk", "AA:BB", "G", "The whole app", "All", "None"])

        let script = "fetch('/a')\n// " + String(repeating: "x", count: 3000) + "\u{202E}end"
        let browser = try summary("browserEvaluateReview", String(decoding: try JSONEncoder().encode(AnnexJSON.object([
            "url": .string("https://page"), "widgetId": .string("w1"), "expression": .string(script)])), as: UTF8.self))
        #expect(values("Page", browser) == ["https://page"] && values("Browser", browser) == ["w1"] && browser[0].warnings.count == 1)
        #expect(browser[0].code == CompanionManagedHookText.inline(script), "The whole script, hidden characters spelled out")

        let change = try summary("grantChangeReview", #"""
        {"action":"agent.create","actionLabel":"Create agents","target":{"kind":"app"},"targetLabel":"the app","beforeMode":"ask",
         "afterMode":"allow","direction":"raise","triggeredByRemote":true}
        """#)
        #expect(change[0].rows.map(\.value) == ["Create agents", "the app", "Ask first → Allow"] && change[0].warnings.count == 1)

        let file = try summary("fileOfferReview", #"""
        {"offerId":"o","machine":"CC:DD","machineName":"Desk","sender":{"actor":"human","name":"Sam"},
         "file":{"name":"a.zip","size":2048,"reportedType":"application/zip"},"offerExpiresAt":"2026-12-31T10:00:00Z"}
        """#)
        for (label, value) in [("File", "a.zip"), ("Type", "application/zip"), ("Sent by", "Sam"), ("Sender is", "A person"),
                               ("From", "Desk"), ("Computer ID", "CC:DD")] {
            #expect(values(label, file) == [value], "\(label)")
        }
        #expect(values("Size", file).count == 1 && values("Expires", file).first?.contains("2026") == true)
    }

    @Test func disposingHelpersWarnsOfTheirLossWhenTheAgentsWorktreeIsKept() throws {
        func deletion(helpers: String) throws -> CompanionGrantReviewSection {
            try #require(try summary("deleteReview", """
            {"items":[{"status":"ready","worktree":"keep","helpers":"\(helpers)",
              "target":{"name":"w","work":{"hasRemote":false}},
              "helperTargets":[{"name":"helper","work":{"isValid":true,"hasRemote":false},"later":"x"}]}]}
            """).first)
        }
        let disposed = try deletion(helpers: "dispose")
        #expect(disposed.warnings == ["helper has no remote, so its commits are only on this computer."])
        #expect(disposed.notes.contains { $0.contains("nested repositories") })
        #expect(values("Helper helper: later", [disposed]) == ["x"])
        let kept = try deletion(helpers: "keep")
        #expect(kept.warnings.isEmpty && kept.notes.isEmpty)
    }

    @Test func aBlankAccessLevelOrProjectPathHidesNothing() throws {
        let agent = try summary("agentReview", #"{"name":"a","projectId":"p1","settings":{"access":"","freeAgentMode":true}}"#)
        #expect(values("Access", agent) == ["Free Agent Mode"] && agent[0].warnings.count == 1)
        #expect(values("Project", agent) == ["p1"])
    }

    @Test func aReviewInAnUnexpectedShapeIsStillShown() throws {
        #expect(values("Review", try summary("agentReview", #""surprise""#)) == ["surprise"])
        #expect(values("MCP servers", try summary("agentReview", #"{"setup":{"mcps":"all"}}"#)) == ["all"])
    }

    @Test func aConnectionChangeReadsInWords() throws {
        func connection(_ arguments: String, tool: String = "set_connection_tools") throws -> [CompanionGrantReviewSection] {
            CompanionGrantReviewSection.sections(for: try changed(try GrantReviewVector.named("connectionLocal")) {
                $0["toolName"] = .string(tool); $0["arguments"] = .string(arguments)
            })
        }
        let shown = try connection(#"{"from":"A","to":"B","two_way":true,"allow":["send_message","wake_agent"],"allow_back":[],"note":"n"}"#)
        #expect(shown.map(\.id) == ["connection"])
        #expect(shown[0].rows.map(\.label) == ["Action", "From", "To", "Two-way", "Allow", "Allow back", "note"])
        #expect(shown[0].rows.map(\.value) == ["Change what a connection allows", "A", "B", "Yes", "send_message, wake_agent", "None", "n"])
        // Arguments that don't read cleanly get no summary, so they stay on screen as sent.
        #expect(try connection(#"{"from":"A"}"#, tool: "connect_agents").isEmpty)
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
