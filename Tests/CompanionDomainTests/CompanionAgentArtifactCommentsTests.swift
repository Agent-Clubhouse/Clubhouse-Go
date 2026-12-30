import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

@MainActor struct CompanionAgentArtifactCommentsTests {
    typealias A = AnnexAgentArtifact
    typealias Parser = CompanionArtifactMentionParser
    typealias Candidate = CompanionArtifactMentionCandidate
    private let target = CompanionPreviewService.target

    private func anchor(_ quote: String = "") throws -> CompanionArtifactAnchor {
        try #require(CompanionArtifactAnchor(selector: "#chart", textQuote: quote, x: 1, y: 2, width: 3, height: 4))
    }
    private func candidate(_ id: String, _ name: String, project: String = "clubhouse", sleeping: Bool = false) -> Candidate {
        Candidate(id: .init(hostID: "h", projectID: project, agentID: id), name: name, projectName: project,
                  isSleeping: sleeping, isCurrentProject: project == "clubhouse")
    }
    private func preview() async throws -> (CompanionPreviewService, CompanionStore, CompanionAgentArtifactScope) {
        let service = CompanionPreviewService(showsDispatcher: true)
        let store = CompanionStore(service: service)
        store.start()
        for _ in 0..<200 where store.hosts.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        return (service, store, try #require(store.agentArtifactScope(for: target)))
    }

    // MARK: Sorting

    @Test func listingAndVersionsStayNewestFirstAcrossLiveChanges() async throws {
        let (service, store, scope) = try await preview()
        defer { store.shutdown() }
        #expect(try await store.agentArtifacts(scope).map(\.id) == ["tides", "orbit"])
        service.previewArtifactChange("orbit", action: .published)
        let published = try await store.agentArtifacts(scope)
        #expect(published.map(\.id) == ["orbit", "tides"])
        #expect(published[0].latest.createdAt > published[1].latest.createdAt)
        _ = try await store.agentArtifactData(.set("a", .integer(1)), scope: scope, id: "tides")
        let edited = try await store.agentArtifacts(scope)
        #expect(edited.map(\.id) == ["tides", "orbit"])
        #expect(edited[0].latest.createdAt < edited[1].latest.createdAt)

        var fixture = CompanionAgentArtifactFixture()
        var selection = CompanionAgentArtifactSelection(try #require(edited.first))
        #expect(selection.versions == [2, 1])
        selection.receive(try fixture.change("tides", action: .published))
        #expect(selection.versions == [3, 2, 1])
    }

    // MARK: Anchors

    @Test func anchorsAreBoundedAndClamped() throws {
        let long = String(repeating: "a", count: 513)
        #expect(CompanionArtifactAnchor(selector: long, textQuote: "", x: 0, y: 0, width: 0, height: 0) == nil)
        #expect(CompanionArtifactAnchor(selector: "", textQuote: "", x: 0, y: 0, width: 0, height: 0) == nil)
        #expect(CompanionArtifactAnchor(selector: "p", textQuote: long, x: 0, y: 0, width: 0, height: 0) == nil)
        // JavaScript counts UTF-16 units, so 257 emoji are too many even though they are 257 characters.
        #expect(CompanionArtifactAnchor(selector: "p", textQuote: String(repeating: "🌊", count: 257), x: 0, y: 0, width: 0, height: 0) == nil)
        for bad in [Double.nan, .infinity, -.infinity] {
            #expect(CompanionArtifactAnchor(selector: "p", textQuote: "", x: bad, y: 0, width: 0, height: 0) == nil)
            #expect(CompanionArtifactAnchor.viewportPoint(x: bad, y: 5).rect == .init(x: 0, y: 5, width: 0, height: 0))
        }
        let huge = try #require(CompanionArtifactAnchor(selector: "p", textQuote: "", x: -5, y: 8000, width: 9e9, height: 9e9))
        #expect(huge.rect == .init(x: 0, y: 8000, width: 2048, height: 192))
        let point = CompanionArtifactAnchor.viewportPoint(x: 1e9, y: 40)
        #expect(point.rect == .init(x: 8192, y: 40, width: 0, height: 0))
        #expect(point.textQuote.isEmpty && point.excerpt == nil)
        #expect(point.selector.utf16.count <= CompanionArtifactAnchor.maximumText && !point.selector.isEmpty)
    }

    @Test func observationsAreParsedStrictly() {
        let good: [String: Any] = ["selector": "#a", "textQuote": "Tide", "x": 1.0, "y": 2.0, "width": 3.0, "height": 4.0]
        #expect(CompanionArtifactAnchor(observation: good)?.rect == .init(x: 1, y: 2, width: 3, height: 4))
        #expect(CompanionArtifactAnchor(observation: nil) == nil)
        #expect(CompanionArtifactAnchor(observation: "#a") == nil)
        for key in good.keys {
            var bad = good
            bad[key] = nil
            #expect(CompanionArtifactAnchor(observation: bad) == nil)
            bad[key] = ["nested"]
            #expect(CompanionArtifactAnchor(observation: bad) == nil)
        }
        var extra = good
        extra["html"] = "<div>"
        #expect(CompanionArtifactAnchor(observation: extra) == nil)
    }

    @Test func excerptIsCompactAndNeverTheSelector() throws {
        #expect(try anchor(" \n\t ").excerpt == nil)
        #expect(try anchor("  High\n\n tide\u{202E}\u{0} at  noon ").excerpt == "High tide at noon")
        let long = try #require(try anchor(String(repeating: "wave ", count: 60)).excerpt)
        #expect(long.count <= 90 && long.hasSuffix("…"))
        #expect(!long.contains("#chart"))
        // Page text that merely looks a little like markup stays.
        for text in ["#1 in sales", "Temp > 20 > ok!", "[draft] Intro", "div", "a:b"] { #expect(try anchor(text).excerpt == text) }
        for markup in ["#chart", " #other-id ", "div > span", "[data-id='a']", "p:nth-of-type(2)"] { #expect(try anchor(markup).excerpt == nil) }
    }

    @Test func anchorsFromADesktopKeepTheirPlaceWhenOutOfBounds() throws {
        let original = try anchor("Quote")
        #expect(CompanionArtifactAnchor(original.wire) == original)
        let odd = AnnexAgentArtifact.Anchor(selector: "", textQuote: "Quote", rect: .init(x: 5, y: 6, width: 7, height: 8))
        #expect(CompanionArtifactAnchor(odd) == .viewportPoint(x: 5, y: 6))
    }

    // MARK: Mentions

    @Test func queryOpensOnlyAtTheStartOrAfterWhitespace() {
        func query(_ text: String) -> String? { Parser.query(in: text)?.text }
        #expect(query("@") == "")
        #expect(query("@Ce") == "Ce")
        #expect(query("Ask @ju") == "ju")
        #expect(query("Ask\n@ju") == "ju")
        #expect(query("@Fix li") == "Fix li")
        for closed in ["", "hello", "a@b.com", "a@", "(@x", "@Cedar\nnext", "@Cedar a@b", "@@", "@" + String(repeating: "x", count: 80)] {
            #expect(query(closed) == nil, "\(closed)")
        }
        let text = "Hi @ce and more"
        #expect(Parser.query(in: text, caret: text.index(text.startIndex, offsetBy: 6))?.text == "ce")
        #expect(Parser.query(in: text, caret: text.index(text.startIndex, offsetBy: 2)) == nil)
        #expect(Parser.query(in: text, caret: text.startIndex) == nil)
    }

    @Test func matchesRankTheCurrentProjectFirst() {
        let agents = [candidate("1", "Cedar"), candidate("2", "Red Cedar"), candidate("3", "Élan"), candidate("4", "Cedric", project: "website")]
        func names(_ query: String) -> [String] { Parser.matches(query, in: agents).map(\.name) }
        #expect(names("") == agents.map(\.name))
        #expect(names("CED") == ["Cedar", "Red Cedar", "Cedric"])
        #expect(names("elan") == ["Élan"])
        #expect(names("dar").isEmpty)
        #expect(names(" ").isEmpty)
        #expect(names("Cedar").first == "Cedar")
        #expect(names("Cedar ").isEmpty)
        #expect(names("Cedar please").isEmpty)
        #expect(names("red c") == ["Red Cedar"])
    }

    @Test func insertingReplacesOnlyWhatWasTyped() throws {
        func insert(_ text: String, caret: Int, _ name: String) throws -> (String, Int) {
            let query = try #require(Parser.query(in: text, caret: text.index(text.startIndex, offsetBy: caret)))
            let result = Parser.insert(name, for: query, in: text)
            return (result.text, result.text.distance(from: result.text.startIndex, to: result.caret))
        }
        #expect(try insert("@", caret: 1, "Cedar") == ("@Cedar ", 7))
        #expect(try insert("🌊 @ju", caret: 5, "Juniper") == ("🌊 @Juniper ", 11))
        #expect(try insert("Ask @ju please", caret: 7, "Juniper") == ("Ask @Juniper please", 13))
        #expect(try insert("@cedar", caret: 3, "Cedar") == ("@Cedar ", 7))
    }

    @Test func resolvingUsesPicksAndIgnoresAmbiguityAndAddresses() {
        let agents = [candidate("c1", "Cedar"), candidate("c2", "Cedar Two", sleeping: true), candidate("r1", "River"),
                      candidate("r2", "River", project: "website", sleeping: true),
                      candidate("m1", "Maple", project: "website"), candidate("m2", "Maple", project: "notes")]
        func ids(_ text: String, _ picked: [String] = []) -> [String] {
            Parser.resolve(text, picked: picked.compactMap { id in agents.first { $0.id.agentID == id }?.id }, candidates: agents).map(\.agentID)
        }
        #expect(ids("@cedar look, @Cedar Two too") == ["c1", "c2"])
        #expect(ids("mail a@Cedar or @Cedarwood") == [])
        #expect(ids("@River,") == ["r1"])
        // As on the desktop: a domain or a longer handle is another name, a full stop isn't.
        #expect(ids("@Cedar.com @Cedar-bot") == [])
        #expect(ids("ask @Cedar.") == ["c1"])
        #expect(ids("@Cedar- now") == ["c1"])
        #expect(ids("@River", ["r2"]) == ["r2"])
        #expect(ids("@River and @River", ["r2", "r1"]) == ["r2", "r1"])
        #expect(ids("@Maple") == [])
        #expect(ids("@Maple", ["m2"]) == ["m2"])
        // A pick that was deleted again isn't mentioned.
        #expect(ids("never mind", ["c1"]) == [])
        #expect(ids("@Cedar @Cedar") == ["c1"])
        #expect(Parser.resolve("@Cedar Two", picked: [], candidates: agents)
            == [.init(agentID: "c2", projectID: "clubhouse", name: "Cedar Two", wakeIfSleeping: true)])
    }

    @Test func deletingAMentionForgetsItsPick() throws {
        let agents = [candidate("r1", "River"), candidate("r2", "River", project: "website", sleeping: true),
                      candidate("t", "River Two"), candidate("c", "Cedar")]
        let (r1, r2, two, cedar) = (agents[0].id, agents[1].id, agents[2].id, agents[3].id)
        /// Replays the composer: picks append, then every edit prunes.
        var text = "", picked: [CompanionTarget] = []
        func edit(_ new: String, picking id: CompanionTarget? = nil) {
            if let id { picked.append(id) }
            text = new
            picked = Parser.prune(picked, for: text, candidates: agents)
        }
        func resolved() -> [String] { Parser.resolve(text, picked: picked, candidates: agents).map(\.agentID) }

        // Pick, delete, pick the other agent with the same name.
        edit("@River ", picking: r2)
        #expect(resolved() == ["r2"])
        edit("@")
        #expect(picked.isEmpty)
        edit("@River ", picking: r1)
        #expect(resolved() == ["r1"])
        // Pick, delete, type the name by hand: it means this project's River again.
        edit("")
        edit("@River ", picking: r2)
        edit("")
        edit("@River")
        #expect(picked.isEmpty && resolved() == ["r1"])

        // One occurrence keeps only the newest pick; other names and longer names keep theirs.
        #expect(Parser.prune([r2, cedar, r1], for: "@River @Cedar", candidates: agents) == [cedar, r1])
        #expect(Parser.prune([r2, r1], for: "@river and @River", candidates: agents) == [r2, r1])
        #expect(Parser.prune([r2, two], for: "@River Two", candidates: agents) == [two])
        #expect(Parser.prune([r2], for: "a@River @Riverside", candidates: agents) == [])
        // With the computer's agents briefly unavailable, typing doesn't lose a pick.
        #expect(Parser.prune([r2], for: "@River x", candidates: []) == [r2])
    }

    @Test func finishedNamesAreFoundWhenCaseFoldingChangesTheirLength() {
        let agents = [candidate("1", "Strasse"), candidate("2", "Strasse Two")]
        // "ß" folds to "ss", so the finished query has fewer or as many characters as the name.
        #expect("Straße".range(of: "Strasse", options: [.caseInsensitive, .diacriticInsensitive, .anchored]) != nil)
        #expect(Parser.matches("Straße ", in: agents).isEmpty)
        #expect(!Parser.matches("Strasse", in: agents).isEmpty)
    }

    @Test func candidatesAreDurableAgentsOnTheArtifactsComputer() async throws {
        let (_, store, _) = try await preview()
        defer { store.shutdown() }
        let list = store.agentArtifactMentionCandidates(for: target)
        #expect(list.map(\.name) == ["Cedar", "Juniper", "River", "Birch", "Maple"])
        #expect(list.filter(\.isSleeping).map(\.name) == ["Juniper", "Birch"])
        #expect(list.allSatisfy { $0.id.hostID == target.hostID })
        #expect(list.filter(\.isCurrentProject).count == 3)
        #expect(store.agentArtifactMentionCandidates(for: .init(hostID: "missing", projectID: "p", agentID: "a")).isEmpty)
    }

    @Test func dispatcherNameFallsBackWhenUnsetOrBlank() async throws {
        let (_, store, _) = try await preview()
        defer { store.shutdown() }
        #expect(store.agentArtifactDispatcherName(for: target) == "Dispatcher")
        var hosts = store.hosts
        hosts[0].dispatcher?.agent?.name = "Navi"
        store.apply(.hosts(hosts))
        #expect(store.agentArtifactDispatcherName(for: target) == "Navi")
        hosts[0].dispatcher?.agent?.name = "  "
        store.apply(.hosts(hosts))
        #expect(store.agentArtifactDispatcherName(for: target) == "Dispatcher")
        hosts[0].dispatcher = nil
        store.apply(.hosts(hosts))
        #expect(store.agentArtifactDispatcherName(for: target) == "Dispatcher")
    }

    // MARK: Threads

    @Test func commentsRepliesAndAgentAnswersShareOneThread() async throws {
        let (service, store, scope) = try await preview()
        defer { store.shutdown() }
        #expect(store.agentArtifactCommentsSupported(for: scope))
        #expect(try await store.agentArtifactThreads(scope, artifactID: "tides").isEmpty)
        let changes = store.agentArtifactChanges(scope)
        let juniper = CompanionArtifactMention(agentID: "juniper", projectID: "clubhouse", name: "Juniper", wakeIfSleeping: true)
        let create = CompanionArtifactCommentRequest.create(id: "c1", artifactID: "tides", version: 2, anchor: try anchor("High tide"),
            body: .init(text: "@Juniper check this", mentions: [juniper], assignedToDispatcher: true))
        let created = try await store.postAgentArtifactComment(create, scope: scope)
        guard case .thread(let thread) = created.entry else { Issue.record("Expected a thread"); return }
        #expect(thread.assignedToDispatcher && thread.mentions == [juniper] && thread.version == 2)
        // The comment itself, then both answers.
        var seen = 0
        for await change in changes {
            #expect(change.artifactId == "tides" && change.action == .comments)
            seen += 1
            if seen == 3 { break }
        }
        var stored = try #require(try await store.agentArtifactThreads(scope, artifactID: "tides").first)
        #expect(stored.replies.map(\.author.kind) == [.agent, .dispatcher])
        #expect(stored.replies.map(\.author.name) == ["Juniper", "Dispatcher"])
        let reply = CompanionArtifactCommentRequest.reply(id: "r1", artifactID: "tides", threadID: "c1", body: .init(text: "Thanks", mentions: []))
        let posted = try await store.postAgentArtifactComment(reply, scope: scope)
        stored = try #require(posted.merged(into: [stored]).first)
        #expect(stored.replies.last?.text == "Thanks" && stored.replies.last?.author == .user)
        // Sending either one again after a lost reply doesn't duplicate it.
        _ = try await store.postAgentArtifactComment(create, scope: scope)
        #expect(try await store.postAgentArtifactComment(reply, scope: scope) == posted)
        #expect(posted.merged(into: [stored]) == [stored])
        stored = try #require(try await store.agentArtifactThreads(scope, artifactID: "tides").first)
        #expect(stored.replies.filter { $0.id == "r1" }.count == 1)
        #expect(try await store.agentArtifactThreads(scope, artifactID: "tides").count == 1)
        #expect(try await store.agentArtifactThreads(scope, artifactID: "orbit").isEmpty)
        service.previewArtifactChange("tides", action: .cleared)
        #expect(try await store.agentArtifactThreads(scope, artifactID: "tides").isEmpty)
    }

    @Test func failedPostCanBeRetriedAndBlankTextIsRefused() async throws {
        let (service, store, scope) = try await preview()
        defer { store.shutdown() }
        service.previewArtifactComments(failingPosts: 1)
        func create(_ text: String) throws -> CompanionArtifactCommentRequest {
            .create(id: "c", artifactID: "orbit", version: 1, anchor: try anchor(), body: .init(text: text, mentions: []))
        }
        let request = try create("Try")
        await #expect(throws: AnnexTransportError.disconnected) { try await store.postAgentArtifactComment(request, scope: scope) }
        #expect(try await store.agentArtifactThreads(scope, artifactID: "orbit").isEmpty)
        #expect(try await store.postAgentArtifactComment(request, scope: scope).threadID == "c")
        for text in ["", " \n ", String(repeating: "x", count: CompanionArtifactCommentText.maximumBytes + 1)] {
            let bad = try create(text)
            await #expect(throws: AnnexTransportError.commandTooLarge) { try await store.postAgentArtifactComment(bad, scope: scope) }
        }
        let crowd = Array(repeating: CompanionArtifactMention(agentID: "a", projectID: "p", name: "A", wakeIfSleeping: false), count: 17)
        let crowded = CompanionArtifactCommentRequest.create(id: "c", artifactID: "orbit", version: 1, anchor: try anchor(), body: .init(text: "Hi", mentions: crowd))
        await #expect(throws: AnnexTransportError.rejected(status: 400, code: "agent-artifact:comment-budget")) {
            try await store.postAgentArtifactComment(crowded, scope: scope)
        }
        let stale = CompanionAgentArtifactScope(target: target, transportID: UUID(), epoch: scope.epoch)
        await #expect(throws: AnnexTransportError.disconnected) { try await store.agentArtifactThreads(stale, artifactID: "orbit") }
    }

    @Test func threadsSortByNewestActivity() throws {
        func thread(_ id: String, _ created: Int64, _ replies: [Int64] = []) throws -> CompanionArtifactThread {
            .init(id: id, artifactID: "a", version: 1, anchor: try anchor(), author: .user, text: id, mentions: [], assignedToDispatcher: false,
                  createdAt: created, replies: replies.map { .init(id: "\(id)-\($0)", author: .user, text: "", mentions: [], createdAt: $0) })
        }
        let sorted = CompanionArtifactThread.sorted([try thread("a", 5), try thread("b", 1, [9, 3]), try thread("c", 5)])
        #expect(sorted.map(\.id) == ["b", "a", "c"])
        #expect(sorted[0].replies.map(\.createdAt) == [3, 9])
        #expect(CompanionArtifactThread.merging(try thread("c", 5, [20]), into: sorted).map(\.id) == ["c", "b", "a"])
    }

    // MARK: Retries

    @Test func anUnchangedDraftKeepsItsRequestID() throws {
        typealias Attempt = CompanionArtifactCommentAttempt
        let awake = [candidate("r1", "River"), candidate("c", "Cedar")]
        let changed = [candidate("r2", "River", sleeping: true), candidate("c", "Cedar", sleeping: true)]
        let place = Attempt.Draft.Place(version: 1, anchor: try anchor())
        let draft = Attempt.Draft(text: " @River look ", picked: [], assigned: false, place: place)
        let first = Attempt.next(for: draft, after: nil, candidates: awake)
        #expect(first.body.text == "@River look" && first.body.mentions.map(\.agentID) == ["r1"])
        #expect(first.id.utf8.count <= AnnexAgentArtifact.commentCaps.requestIDBytes)

        // An uncertain failure: the same id and the same body, whatever the agent list says by now.
        for error in [AnnexTransportError.disconnected, .rateLimited(code: nil, retryAfterSeconds: 1), .rejected(status: 500, code: nil)] as [any Error] + [URLError(.timedOut)] {
            let failed = try #require(first.failed(with: error))
            let retry = Attempt.next(for: draft, after: failed, candidates: changed)
            #expect(retry.id == first.id && retry.body == first.body)
        }
        // A refusal saved nothing: the same id, with mentions as they are now.
        let refused = try #require(first.failed(with: AnnexTransportError.rejected(status: 400, code: "agent-artifact:ambiguous")))
        let corrected = Attempt.next(for: draft, after: refused, candidates: changed)
        #expect(corrected.id == first.id && corrected.body.mentions.map(\.agentID) == ["r2"])
        #expect(first.failed(with: AnnexTransportError.rejected(status: 409, code: "agent-artifact:version-mismatch")) == nil)

        // Any edit is another comment, and so is pointing it somewhere else.
        let moved = Attempt.Draft.Place(version: 1, anchor: try anchor("Elsewhere"))
        for other in [Attempt.Draft(text: "@River look!", picked: [], assigned: false, place: place),
                      .init(text: draft.text, picked: [], assigned: true, place: place),
                      .init(text: draft.text, picked: [awake[0].id], assigned: false, place: place),
                      .init(text: draft.text, picked: [], assigned: false, place: moved)] {
            #expect(Attempt.next(for: other, after: first, candidates: awake).id != first.id)
        }
    }

    @Test func failuresAndMissedDeliveriesAreExplained() {
        typealias Failure = CompanionArtifactCommentFailure
        let codes = ["denied", "ambiguous", "agent-waiting", "comment", "comment-budget", "anchor", "not-found", "version-mismatch", "rate", "unavailable"]
        let messages = codes.map { Failure.message(for: AnnexTransportError.rejected(status: 400, code: "agent-artifact:" + $0)) }
        let generic = Failure.message(for: URLError(.timedOut))
        #expect(Set(messages + [generic]).count == codes.count + 1)
        #expect(messages.allSatisfy { !$0.contains("agent-artifact") })
        #expect(Failure.message(for: AnnexTransportError.forbidden) == messages[0])
        #expect(Failure.message(for: AnnexTransportError.rejected(status: 418, code: "agent-artifact:new")) == generic)

        func notice(_ outcomes: [(AnnexAgentArtifact.DeliveryOutcome.Status, String?)]) -> String? {
            let reply = CompanionArtifactReply(id: "r", author: .user, text: "", mentions: [], createdAt: 1)
            return CompanionArtifactPost(entry: .reply(reply, threadID: "t"), deliveries: outcomes.map {
                .init(agentId: "a", name: "Cedar", status: $0.0, reason: $0.1)
            }).deliveryNotice
        }
        #expect(notice([]) == nil)
        #expect(notice([(.delivered, nil), (.wokenAndDelivered, nil)]) == nil)
        #expect(notice([(.delivered, nil), (.waiting, nil)]) == "Cedar is waiting for an answer, so it wasn’t told.")
        #expect(notice([(.refused, "remote_target_refused"), (.unavailable, "wake_failed")])
            == "Cedar is on another computer, so it wasn’t told.\nCedar couldn’t be reached.")
    }

    // MARK: Capability

    @Test func commentsOffHidesThemAndKeepsSorting() async throws {
        let (service, store, scope) = try await preview()
        defer { store.shutdown() }
        service.previewArtifactComments(supported: false)
        #expect(!store.agentArtifactCommentsSupported(for: scope))
        await #expect(throws: AnnexTransportError.unsupportedCapability("agentArtifactComments")) {
            try await store.agentArtifactThreads(scope, artifactID: "tides")
        }
        #expect(await store.agentArtifactMentionDirectory(scope) == nil)
        #expect(try await store.agentArtifacts(scope).map(\.id) == ["tides", "orbit"])
    }

    @Test func liveV1HostNeverSendsCommentRequests() async throws {
        let root = "/api/v1/mobile/agent-artifacts"
        let block: AnnexJSON = .object(["version": .integer(1), "enabled": .bool(true), "listPath": .string(root),
            "manifestPath": .string(root+"/{artifactId}/versions/{version}/manifest"),
            "assetPath": .string(root+"/{artifactId}/versions/{version}/files/{path}"), "dataPath": .string(root+"/{artifactId}/data"),
            "wsEvent": .string("agent-artifact:changed"), "caps": try JSONDecoder().decode(AnnexJSON.self, from: JSONEncoder().encode(A.caps))])
        let h = try await LiveServiceHarness.start(configure: { await $0.setCapability("agentArtifacts", block) })
        defer { h.stop() }
        let scope = try #require(h.store.agentArtifactScope(for: h.target))
        #expect(!h.store.agentArtifactCommentsSupported(for: scope))
        await #expect(throws: AnnexTransportError.unsupportedCapability("agentArtifactComments")) {
            try await h.store.agentArtifactThreads(scope, artifactID: "one")
        }
        let body = CompanionArtifactCommentText(text: "Hi", mentions: [])
        let reply = CompanionArtifactCommentRequest.reply(id: "r", artifactID: "one", threadID: "t", body: body)
        await #expect(throws: AnnexTransportError.unsupportedCapability("agentArtifactComments")) {
            try await h.store.postAgentArtifactComment(reply, scope: scope)
        }
        #expect(await h.store.agentArtifactMentionDirectory(scope) == nil)
        #expect(await h.transport.artifactRequests.isEmpty)
    }
}
