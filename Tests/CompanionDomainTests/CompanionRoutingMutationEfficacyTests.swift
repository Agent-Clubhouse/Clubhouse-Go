import Foundation
import Testing
import ClubhouseTransport
@testable import CompanionDomain

@Suite struct CompanionRoutingMutationEfficacyTests {
    private typealias Routing = CompanionHelperRouting
    private typealias Messages = CompanionMessageRouting

    private func json(_ text: String) throws -> AnnexJSON {
        try JSONDecoder().decode(AnnexJSON.self, from: Data(text.utf8))
    }

    @Test func invalidEnvelopeFailsButMalformedEntriesStayLocal() throws {
        let emptyRevision = try json(#"{"revision":"","labels":{},"providers":{}}"#)
        #expect(throws: AnnexTransportError.malformedResponse) { try Routing(json: emptyRevision) }

        let routing = try Routing(json: json(#"""
        {
          "revision":"r2",
          "labels":{"reason":{"stale":false},"generic":{"unknownCode":"Unknown route"},"invalid":42},
          "providers":{"broken":null,"codex-cli":{"cells":{
            "minimum":{"source":"builtin"},
            "easy":{"state":"valid"},
            "hard":{"source":"custom","state":"stale","fallback":"builtin_preset",
                    "staleReason":"model_unavailable","custom":{"model":""},
                    "effective":{"model":"current","effort":"high"},"builtin":{"model":"default"}}
          }}}
        }
        """#))
        #expect(routing.label("reason", "stale") == "Unknown route")
        #expect(routing.labels["invalid"] == nil)
        #expect(Set(routing.providers.keys) == ["codex-cli"])
        let provider = try #require(routing.providers["codex-cli"])
        #expect(Set(provider.cells.keys) == ["hard"])
        let cell = try #require(provider.cells["hard"])
        #expect(cell.state == "stale")
        #expect(cell.custom == nil)
        #expect(cell.effective?.summary == "current, high effort")
        #expect(cell.builtin == .init(model: "default"))
        #expect(cell.fallback == "builtin_preset")
        #expect(!cell.editable)
    }

    @Test func modelPickerAndResolvedAliasesHaveDifferentMembership() throws {
        let routing = try Routing(json: json(#"""
        {"revision":"r","labels":{},"providers":{"claude-code":{
          "choices":{"source":"live","asOf":"2026-10-15T12:00:00Z","models":[
            {"id":"default","resolvedId":"first"},
            {"id":"default","resolvedId":"later"},
            {"id":"auto"},{"id":""},{"label":"No ID"},
            {"id":"small","efforts":["low",false,"high",null]},
            {"id":"large","label":"Large model","resolvedId":"large-v2"}
          ]}
        }}}
        """#))
        let provider = try #require(routing.providers["claude-code"])
        #expect(provider.choicesAsOf == "2026-10-15T12:00:00Z")
        #expect(provider.models == [
            .init(id: "small", label: "small", efforts: ["low", "high"]),
            .init(id: "large", label: "Large model", efforts: [])
        ])
        #expect(provider.resolvedModelIDs == ["default": "first", "large": "large-v2"])
    }

    @Test func autoEligibilityDoesNotNarrowTheQuotaRefreshSchedule() throws {
        let routing = try Routing(json: json(#"""
        {
          "revision":"r","labels":{},"serverTime":12500,
          "auto":{"effective":false,"source":"app","reason":"app_off","scopes":{}},
          "providers":{
            "codex-cli":{"autoEligible":true,"autoCandidate":false,
                         "quota":{"state":"known","refreshAfterSeconds":60}},
            "claude-code":{"autoEligible":true},
            "copilot-cli":{"autoEligible":false,"quota":{"state":"unknown","refreshAfterSeconds":2}}
          }
        }
        """#))
        #expect(routing.auto?.effective == false)
        #expect(routing.providers["codex-cli"]?.autoCandidate == false)
        #expect(routing.providers["claude-code"]?.autoCandidate == true)
        #expect(routing.serverTime == Date(timeIntervalSince1970: 12.5))
        #expect(routing.nextRefreshDelay == 5)
    }

    @Test func savedDecisionKeepsResolvedChoiceAndFallbackWording() throws {
        let raw = try json(#"""
        {
          "mode":"auto","reason":"capacity","fallback":"builtin_preset","model":"requested",
          "resolved":{"provider":"codex-cli","model":"fast","effort":"low","difficulty":"easy"},
          "display":{"reason":"More capacity","fallback":"Using the built-in preset"},
          "balanced":true,
          "skipped":{"c":"cooling_down","bad":42},"quota":{"a":{"state":"known"},"bad":{}}
        }
        """#)
        let decision = try #require(CompanionHelperRoutingDecision(json: raw))
        #expect(decision.selection.summary == "Codex CLI · fast · low effort · easy")
        #expect(decision.reasonText(labels: [:]) == "More capacity")
        #expect(decision.fallback == "builtin_preset")
        #expect(decision.displayFallback == "Using the built-in preset")
        #expect(decision.balanced)
        #expect(decision.skipped == ["c": "cooling_down"])
        #expect(decision.quota == ["a": .init(state: "known")])
    }

    @Test func legacyDecisionAcceptsBothWireNumberFormsWithinBounds() throws {
        let raw = AnnexJSON.object([
            "mode": .string("auto"), "reason": .string("capacity"), "provider": .string("codex-cli"),
            "load": .object(["a": .integer(3), "b": .number(2), "huge": .number(1e100), "missing": .null])
        ])
        let decision = try #require(CompanionHelperRoutingDecision(json: raw))
        #expect(decision.selection.summary == "Codex CLI")
        #expect(decision.load == ["a": 3, "b": 2])
    }

    @Test func emptyResolutionCannotBorrowTheRequestedModel() throws {
        let malformed = try json(#"{"mode":"auto","reason":"capacity","model":"request","resolved":{}}"#)
        #expect(CompanionHelperRoutingDecision(json: malformed) == nil)
        let difficultyOnly = CompanionRequestedRouting(json: .object(["difficulty": .string("hard")]))
        #expect(difficultyOnly?.summary == "hard")
    }

    private func request(_ id: String, expiresAt: Date? = nil) -> CompanionHelperRequest {
        .init(id: id, hostID: "mac", projectID: "project", kind: .start, requesterID: "planner",
              requesterName: "Planner", helperName: "Worker", expiresAt: expiresAt, summary: "Start worker")
    }

    @Test func expiredRequestsNeverOccupyACapacitySlot() {
        let now = Date(timeIntervalSince1970: 100)
        var records = CompanionConsumedHelperRequests(clockSkewMargin: 5, retention: -1)
        records.record(request("undated"), at: now)
        #expect(records.isEmpty)
        records.record(request("dated", expiresAt: now.addingTimeInterval(-5)), at: now)
        #expect(records.isEmpty)
    }

    @Test func simultaneousAnswersEvictInInsertionOrder() {
        let now = Date(timeIntervalSince1970: 100)
        var records = CompanionConsumedHelperRequests(maxPerHost: 2)
        let first = request("z"), second = request("a"), third = request("m")
        records.record(first, at: now)
        records.record(second, at: now)
        records.record(third, at: now)
        #expect(!records.contains(first, at: now))
        #expect(records.contains(second, at: now))
        #expect(records.contains(third, at: now))
    }

    @Test func longerListedExpiryProtectsAnAnswerFromPrematureEviction() {
        let now = Date(timeIntervalSince1970: 100)
        var records = CompanionConsumedHelperRequests(clockSkewMargin: 30, maxPerHost: 2)
        let oldest = request("oldest")
        let answered = request("answered", expiresAt: now.addingTimeInterval(-1))
        let listed = request("answered", expiresAt: now.addingTimeInterval(20))
        records.record(oldest, at: now.addingTimeInterval(-5))
        records.record(answered, listed: listed, at: now)
        records.record(request("incoming"), at: now)
        #expect(!records.contains(oldest, at: now))
        #expect(records.contains(answered, at: now.addingTimeInterval(49)))
        #expect(!records.contains(answered, at: now.addingTimeInterval(50)))
    }

    @Test func refusalUsesDesktopProseButDoesNotExposeInternalCodes() {
        let code = "grant_answer_failed"
        #expect(CompanionGrantRequestError.message(code: code, message: "disk_full")
                == "Couldn’t save the permission. Try again, or decline it.")
        #expect(CompanionGrantRequestError.message(code: code, message: "Disk full.") == "Disk full.")
    }

    @Test func personalSourcesKeepLiteralTextEvenWithStructuredSenders() {
        let text = "[FROM:Doc] TASK_RESULT:abc: hello"
        let routed = [CompanionRoutedMessagePart(sender: .init(name: "Doc"), text: "hello")]
        for source: String? in [nil, "voice"] {
            #expect(Messages.display(source: source, text: text, routed: routed) == .you(text))
        }
    }

    @Test func onlyAnExactUserShoulderTapIsPersonal() {
        let text = """
        Group Project notification — shoulder tap from "user@Docs" in "Docs"
        Check this
        second line

        ---
        RESPONSE INSTRUCTIONS:
        Internal details
        """
        #expect(Messages.display(source: "shoulder_tap", text: text) == .others([
            .init(sender: .init(name: "user"), text: "Check this\nsecond line")
        ]))
    }

    @Test func burstRequiresEveryDelimiterInSequence() {
        #expect(Messages.parseRoutedText("0 updates, oldest first:\n\n") == [])
        for malformed in [
            "1 updates, oldest first:\n\nprefix --- 1 of 1 ---\n[FROM:Doc] Hi",
            "3 updates, oldest first:\n\n--- 1 of 3 ---\nA\n\n--- 2 of 3 ---\nB\n\n--- 3 of 4 ---\nC"
        ] {
            #expect(Messages.parseRoutedText(malformed) == [.init(text: malformed)])
        }
    }

    @Test func missionWithTrailingClubhouseUpdateKeepsBothParts() {
        let text = "2 updates, oldest first:\n\n--- 1 of 2 ---\nHello\n\n--- 2 of 2 ---\n[Clubhouse] Ready"
        #expect(Messages.display(source: "mission", text: text) == .others([
            .init(text: "Hello"), .init(fromClubhouse: true, text: "Ready")
        ]))
    }

    @Test func leadingAtSignIsPartOfTheSenderName() {
        #expect(Messages.parseRoutedText("[FROM:@Docs] Hi") == [.init(sender: .init(name: "@Docs"), text: "Hi")])
    }

    private func desktop(_ id: String, name: String, agentName: String) -> CompanionHost {
        let agent = CompanionAgent(id: .init(hostID: id, projectID: "p", agentID: "docs"),
                                   name: agentName, subtitle: "", status: .idle)
        return .init(id: id, name: name, endpoint: "", connection: .connected,
                     projects: [.init(id: "p", name: "Project", agents: [agent])])
    }

    @Test func scopedNameMatchDoesNotAlsoAdmitUnrequestedIDs() {
        let local = desktop("local", name: "Laptop", agentName: "Writer")
        let resolver = CompanionSenderResolver(host: local, hosts: [local]).scoped(agentIDs: [], names: ["Writer"])
        #expect(resolver.resolve(.init(agentID: "", name: "Writer"))?.id == "docs")
        #expect(resolver.resolve(.init(agentID: "docs", name: "Writer")) == nil)
    }

    @Test func scopedRemoteAvatarKeepsTheOriginalAddressWhenTheAgentIsGone() {
        let local = desktop("local", name: "Laptop", agentName: "Writer")
        let remote = desktop("aa:bb:cc:dd:ee:ff:00:11:22:33:44:55:66:77:88:99", name: "Studio", agentName: "Editor")
        let gone = "gone@\(remote.id.uppercased())"
        let sender = CompanionRoutedMessagePart.Sender(agentID: gone, name: "Writer")
        let scoped = CompanionSenderResolver(host: local, hosts: [local, remote])
            .scoped(agentIDs: [gone], names: ["Writer"])
        #expect(scoped.resolve(sender) == nil)
        #expect(scoped.avatarIdentity(for: sender) == .init(id: gone, name: "Writer on Studio"))
        #expect(scoped.resolve(.init(agentID: "docs@\(remote.id)", name: "Editor")) == nil)
    }

    @Test func unnamedRemoteMachineDoesNotLeaveADanglingSuffix() {
        let local = desktop("local", name: "Laptop", agentName: "Writer")
        let remote = desktop("aa:bb:cc:dd:ee:ff:00:11:22:33:44:55:66:77:88:99", name: "", agentName: "Editor")
        let scoped = CompanionSenderResolver(host: local, hosts: [local, remote])
            .scoped(agentIDs: ["docs", "docs@\(remote.id)"], names: [])
        #expect(scoped.resolve(.init(agentID: "docs", name: "Old"))?.name == "Writer")
        #expect(scoped.resolve(.init(agentID: "docs@\(remote.id)", name: "Old"))?.name == "Editor")
    }
}
