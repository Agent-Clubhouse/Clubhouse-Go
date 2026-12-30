import Foundation
import Testing
import AnnexTestSupport
@testable import ClubhouseTransport
@testable import CompanionDomain

/// Domain 09: artifact comments, mentions and ordering. The desktop parses, routes and wakes; these cases bind the phone's
/// side of each scenario, with the desktop's answers written as its mobile routes send them.
@MainActor @Suite struct BehaviorSpec09ArtifactCommentsTests {
    typealias A = AnnexAgentArtifact
    typealias Parser = CompanionArtifactMentionParser
    typealias Directory = CompanionArtifactMentionDirectory

    private struct Fixture: Decodable {
        struct Ordering: Decodable {
            struct Artifact: Decodable { let artifactId: String; let latestVersion: Int; let versionDetails: [A.Summary.VersionDetail] }
            let scenario: String
            let artifacts: [Artifact]
            let versions: [Int]
            let expectedArtifactOrder: [String]
            let expectedVersionOrder: [Int]
        }
        struct AnchorDisplay: Decodable {
            struct Case: Decodable { let selector, textQuote, expected: String }
            let scenario: String
            let maxLength: Int
            let cases: [Case]
        }
        struct Assignment: Decodable {
            struct Case: Decodable { let configuredName, expectedLabel, expectedMention: String }
            let scenario: String
            let cases: [Case]
        }
        struct Threads: Decodable {
            let scenario, artifactId, ownerAgentId, mentionedAgentId, foreignAgentId, initialComment, ownerReply, collaboratorReply: String
        }
        struct Routing: Decodable {
            struct Delivery: Decodable { let agentId, status: String; let reason: String? }
            let scenario: String
            let targets: [A.MentionTarget]
            let humanComment, selfAssignComment: String
            let expectedParsedMentions, expectedRecordedMentions, expectedSelfAssignTargetIds: [String]
            let expectedDeliveredStatuses: [Delivery]
        }
        struct Mobile: Decodable {
            let scenario: String
            let capabilityVersion: Int
            let expectedCommentsPath, expectedCommentReplyPath, expectedMentionTargetsPath, commentText: String
        }
        let schemaVersion: Int
        let ordering: Ordering
        let anchorDisplay: AnchorDisplay
        let dispatcherAssignment: Assignment
        let threadReplies: Threads
        let mentionRouting: Routing
        let mobileContract: Mobile
    }
    private func fixture() throws -> Fixture {
        try JSONDecoder().decode(Fixture.self, from: BehaviorSpecFixtures.data("artifact-comments-and-ordering.json"))
    }
    private let digest = String(repeating: "a", count: 64)
    private let threadID = "11111111-1111-4111-8111-111111111111"
    private func scope(_ projectID: String = "project") -> CompanionTarget { .init(hostID: "h", projectID: projectID, agentID: "agent") }

    @Test func everyFixtureCaseNamesItsScenario() throws {
        let fixture = try fixture(), feature = try BehaviorSpecFixtures.featureText("artifact-comments-and-ordering.feature")
        #expect(fixture.schemaVersion == 1)
        let bound = [fixture.ordering.scenario, fixture.anchorDisplay.scenario, fixture.dispatcherAssignment.scenario,
                     fixture.threadReplies.scenario, fixture.mentionRouting.scenario, fixture.mobileContract.scenario]
        let scenarios = feature.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("Scenario: ") }.map { String($0.dropFirst("Scenario: ".count)) }
        #expect(bound == scenarios)
    }

    @Test func artifactAndVersionPickersListTheNewestEditsFirst() throws {
        let ordering = try fixture().ordering
        let items = try ordering.artifacts.map { artifact in
            let latest = try #require(artifact.versionDetails.first { $0.version == artifact.latestVersion })
            return A.Summary(artifactId: artifact.artifactId, agentId: "a", projectId: "p", title: artifact.artifactId,
                             versions: artifact.versionDetails.map(\.version), latestVersion: artifact.latestVersion,
                             latest: .init(version: latest.version, title: "", createdAt: latest.createdAt, bytes: latest.bytes, fileCount: 1,
                                           entryFile: A.entry, digest: digest),
                             versionDetails: artifact.versionDetails)
        }
        for items in [items, items.reversed()] {
            #expect(A.Summary.mostRecentlyEditedFirst(items).map(\.id) == ordering.expectedArtifactOrder)
        }
        #expect(A.Summary.versionsNewestFirst(ordering.versions) == ordering.expectedVersionOrder)
    }

    @Test func commentCardsHideRawPageSelectors() throws {
        let display = try fixture().anchorDisplay
        #expect(display.cases.count == 5)
        for item in display.cases {
            let anchor = try #require(CompanionArtifactAnchor(selector: item.selector, textQuote: item.textQuote, x: 0, y: 0, width: 0, height: 0))
            #expect((anchor.excerpt(limit: display.maxLength) ?? "") == item.expected, "\(item.selector)")
            #expect((anchor.excerpt ?? "") == item.expected, "\(item.selector)")
        }
    }

    @Test func quickAssignmentUsesTheConfiguredDispatcherName() throws {
        let cases = try fixture().dispatcherAssignment.cases
        #expect(cases.count == 4)
        for item in cases {
            #expect(Directory.assignLabel(item.configuredName) == item.expectedLabel)
            // What picking the Dispatcher types into the comment.
            let query = try #require(Parser.query(in: "@"))
            #expect(Parser.insert(Directory.dispatcherName(item.configuredName), for: query, in: "@").text == item.expectedMention + " ")
            // With and without the desktop's own label.
            for label in [item.expectedLabel, " "] {
                let wire = A.MentionTargets(version: 1, dispatcherName: item.configuredName, assignToDispatcherLabel: label,
                                            targets: [.init(agentId: "d", name: "D", kind: .dispatcher, projectId: nil, projectName: nil, running: true)])
                #expect(Directory(wire, scope: scope()).assignLabel == item.expectedLabel)
            }
        }
        let off = A.MentionTargets(version: 1, dispatcherName: "Navi", assignToDispatcherLabel: "Assign to Navi", targets: [])
        #expect(Directory(off, scope: scope()).assignLabel == nil)
    }

    // MARK: A desktop answering over its mobile routes

    /// Only what the phone can see of Desktop #6807: saved threads, `clientRequestId` replay and refusals by code.
    private final class Desktop: @unchecked Sendable {
        private let lock = NSLock()
        private var pins: [[String: AnnexJSON]] = []
        private var answered: [String: (body: Data, response: AnnexHTTPResponse)] = [:]
        private var refusals: [(Int, String)] = []
        private var dropsNextReply = false
        private var posts = 0
        var deliveries: AnnexJSON = .array([])
        var targets: AnnexJSON = .array([])

        var postCount: Int { lock.withLock { posts } }
        func refuseNext(_ status: Int, _ code: String) { lock.withLock { refusals.append((status, code)) } }
        /// Saves the next post but loses the answer.
        func loseNextReply() { lock.withLock { dropsNextReply = true } }
        func setPins(_ value: [[String: AnnexJSON]]) { lock.withLock { pins = value } }

        private static func ok(_ fields: [String: AnnexJSON]) throws -> AnnexHTTPResponse {
            .init(status: 200, data: try JSONEncoder().encode(AnnexJSON.object(fields.merging(["version": .integer(1)]) { $1 })))
        }

        func answer(_ request: A.Request) throws -> AnnexHTTPResponse {
            try lock.withLock {
                switch request {
                case .mentionTargets:
                    return try Self.ok(["dispatcherName": .string("Navi"), "assignToDispatcherLabel": .string("Assign to Navi"), "targets": targets])
                case .comments(let id):
                    return try Self.ok(["artifactId": .string(id), "clearGeneration": .integer(0), "comments": .array(pins.map { .object($0) })])
                case .createComment(let id, let draft), .reply(let id, _, let draft):
                    if !refusals.isEmpty {
                        let (status, code) = refusals.removeFirst()
                        return .init(status: status, data: Data(#"{"error":"\#(code)"}"#.utf8))
                    }
                    let body = try #require(try request.route().body), key = try #require(draft.clientRequestId)
                    if let earlier = answered[key] {
                        return earlier.body == body ? earlier.response : .init(status: 409, data: Data(#"{"error":"agent-artifact:version-mismatch"}"#.utf8))
                    }
                    posts += 1
                    let mentions = AnnexJSON.array((draft.mentions ?? []).map { .string($0) })
                    let newID = AnnexJSON.string(UUID().uuidString.lowercased())
                    let response: AnnexHTTPResponse
                    if case .reply(_, let thread, _) = request {
                        let reply: AnnexJSON = .object(["id": newID, "authorKind": .string("user"), "authorName": .string("Mobile"),
                                                        "body": .string(draft.comment), "createdAt": .integer(Int64(100 + posts)), "mentions": mentions])
                        guard let index = pins.firstIndex(where: { $0["id"] == .string(thread) }) else {
                            return .init(status: 404, data: Data(#"{"error":"agent-artifact:not-found"}"#.utf8))
                        }
                        pins[index]["replies"] = .array((BehaviorSpecFixtures.array(pins[index]["replies"]) ?? []) + [reply])
                        response = try Self.ok(["artifactId": .string(id), "threadId": .string(thread), "clearGeneration": .integer(0),
                                                "reply": reply, "deliveries": deliveries])
                    } else {
                        let anchor = try JSONDecoder().decode(AnnexJSON.self, from: JSONEncoder().encode(#require(draft.anchor)))
                        let pin: [String: AnnexJSON] = ["id": newID, "version": .integer(Int64(draft.version ?? 1)), "anchor": anchor, "detached": .bool(false),
                                                        "comment": .string(draft.comment), "createdAt": .integer(Int64(100 + posts)),
                                                        "authorName": .string("Mobile"), "mentions": mentions]
                        pins.append(pin)
                        response = try Self.ok(["artifactId": .string(id), "clearGeneration": .integer(0), "comment": .object(pin), "deliveries": deliveries])
                    }
                    answered[key] = (body, response)
                    if dropsNextReply { dropsNextReply = false; throw URLError(.timedOut) }
                    return response
                case .list, .manifest, .asset, .data: throw AnnexTransportError.invalidEndpoint
                }
            }
        }
    }

    private func block(comments: Bool) throws -> AnnexJSON {
        let root = "/api/v1/mobile/agent-artifacts", mobile = try fixture().mobileContract
        var fields: [String: AnnexJSON] = [
            "version": .integer(Int64(mobile.capabilityVersion)), "enabled": .bool(true), "listPath": .string(root),
            "manifestPath": .string(root + "/{artifactId}/versions/{version}/manifest"),
            "assetPath": .string(root + "/{artifactId}/versions/{version}/files/{path}"), "dataPath": .string(root + "/{artifactId}/data"),
            "wsEvent": .string("agent-artifact:changed"), "caps": try JSONDecoder().decode(AnnexJSON.self, from: JSONEncoder().encode(A.caps))]
        if comments {
            fields["commentsPath"] = .string(mobile.expectedCommentsPath)
            fields["commentReplyPath"] = .string(mobile.expectedCommentReplyPath)
            fields["mentionTargetsPath"] = .string(mobile.expectedMentionTargetsPath)
        }
        return .object(fields)
    }

    private func live(_ desktop: Desktop, comments: Bool = true) async throws -> (LiveServiceHarness, CompanionAgentArtifactScope) {
        let block = try block(comments: comments)
        let h = try await LiveServiceHarness.start(configure: {
            await $0.setCapability("agentArtifacts", block)
            await $0.onArtifact { try desktop.answer($0) }
        })
        return (h, try #require(h.store.agentArtifactScope(for: h.target)))
    }

    private func pin(_ comment: String, mentions: [String] = [], replies: [AnnexJSON] = []) -> [String: AnnexJSON] {
        ["id": .string(threadID), "version": .integer(1), "detached": .bool(false), "comment": .string(comment), "createdAt": .integer(10),
         "anchor": .object(["selector": .string("#card"), "textQuote": .string("Card"), "offset": .integer(0),
                            "rect": .object(["x": .integer(0), "y": .integer(0), "width": .integer(1), "height": .integer(1)])]),
         "mentions": .array(mentions.map { .string($0) }), "replies": .array(replies)]
    }

    @Test func ownersAndMentionedAgentsReplyInsideTheThread() async throws {
        let threads = try fixture().threadReplies
        let desktop = Desktop()
        func reply(_ index: Int, _ agent: String, _ body: String) -> AnnexJSON {
            .object(["id": .string("22222222-2222-4222-8222-22222222222\(index)"), "authorKind": .string("agent"), "authorId": .string(agent),
                     "authorName": .string(agent), "body": .string(body), "createdAt": .integer(Int64(20 + index))])
        }
        desktop.setPins([pin(threads.initialComment, mentions: [threads.mentionedAgentId],
                             replies: [reply(2, threads.mentionedAgentId, threads.collaboratorReply), reply(1, threads.ownerAgentId, threads.ownerReply)])])
        let (h, scope) = try await live(desktop)
        defer { h.stop() }
        let loaded = try await h.store.agentArtifactThreads(scope, artifactID: threads.artifactId)
        let thread = try #require(loaded.first)
        #expect(loaded.count == 1 && thread.text == threads.initialComment && thread.author == .user)
        #expect(thread.mentions.map(\.agentID) == [threads.mentionedAgentId])
        #expect(thread.replies.map(\.text) == [threads.ownerReply, threads.collaboratorReply])
        #expect(thread.replies.map(\.author.agentID) == [threads.ownerAgentId, threads.mentionedAgentId])
        #expect(!thread.replies.contains { $0.author.agentID == threads.foreignAgentId })

        // The phone's own reply joins the same thread, and a reload doesn't show it twice.
        let post = try await h.store.postAgentArtifactComment(
            .reply(id: "r", artifactID: threads.artifactId, threadID: thread.id, body: .init(text: "Thanks", mentions: [])), scope: scope)
        let merged = post.merged(into: loaded)
        #expect(merged.map(\.id) == [thread.id] && merged[0].replies.map(\.text).last == "Thanks")
        #expect(try await h.store.agentArtifactThreads(scope, artifactID: threads.artifactId) == merged)
    }

    @Test func humanMentionsReachLocalAgentsAndRemoteOnesAreRefused() async throws {
        let routing = try fixture().mentionRouting
        let desktop = Desktop()
        desktop.targets = .array(routing.targets.map { target in
            .object(["agentId": .string(target.agentId), "name": .string(target.name), "kind": .string(target.kind.rawValue),
                     "projectId": .string("project"), "running": .bool(target.running)])
        })
        desktop.deliveries = .array(routing.expectedDeliveredStatuses.map { delivery in
            var fields: [String: AnnexJSON] = ["agentId": .string(delivery.agentId), "status": .string(delivery.status),
                                               "name": .string(routing.targets.first { $0.agentId == delivery.agentId }?.name ?? "")]
            if let reason = delivery.reason { fields["reason"] = .string(reason) }
            return .object(fields)
        })
        let (h, scope) = try await live(desktop)
        defer { h.stop() }
        let directory = try #require(await h.store.agentArtifactMentionDirectory(scope))
        #expect(directory.dispatcherName == "Navi" && directory.assignLabel == "Assign to Navi")
        #expect(directory.candidates.filter(\.isSleeping).map(\.name).sorted() == routing.targets.filter { !$0.running }.map(\.name).sorted())

        // The address is ignored, and "@Navi Pro" isn't "@Navi".
        let mentions = Parser.resolve(routing.humanComment, picked: [], candidates: directory.candidates)
        #expect(mentions.map(\.agentID) == routing.expectedParsedMentions)
        let anchor = CompanionArtifactAnchor.viewportPoint(x: 1, y: 2)
        let post = try await h.store.postAgentArtifactComment(
            .create(id: "c", artifactID: "one", version: 1, anchor: anchor, body: .init(text: routing.humanComment, mentions: mentions)), scope: scope)
        #expect(post.deliveries.map(\.agentId) == routing.expectedDeliveredStatuses.map(\.agentId))
        #expect(post.deliveries.map(\.status.rawValue) == routing.expectedDeliveredStatuses.map(\.status))
        #expect(post.deliveries.filter { $0.status == .wokenAndDelivered }.map(\.agentId) == routing.expectedRecordedMentions)
        #expect(post.deliveryNotice == "RemoteBot is on another computer, so it wasn’t told.")
        guard case .createComment(_, let sent)? = await h.transport.artifactRequests.last else { Issue.record("Expected a comment"); return }
        #expect(sent.mentions == routing.expectedParsedMentions && sent.assignToDispatcher == nil && sent.version == 1)

        #expect(Parser.resolve(routing.selfAssignComment, picked: [], candidates: directory.candidates).map(\.agentID) == routing.expectedSelfAssignTargetIds)
    }

    @Test func pairedPhonesCommentOverTheAdditiveRoutes() async throws {
        let mobile = try fixture().mobileContract
        let desktop = Desktop()
        let (h, scope) = try await live(desktop)
        defer { h.stop() }
        #expect(h.store.agentArtifactCommentsSupported(for: scope))
        let anchor = CompanionArtifactAnchor.viewportPoint(x: 1, y: 2)
        func create(_ id: String, _ text: String? = nil) -> CompanionArtifactCommentRequest {
            .create(id: id, artifactID: "one", version: 1, anchor: anchor, body: .init(text: text ?? mobile.commentText, mentions: []))
        }
        // Listed with per-version times and sizes beside the existing fields.
        let listing = Data(#"{"version":1,"artifacts":[{"artifactId":"one","agentId":"a","projectId":"p","title":"One","versions":[1],"versionDetails":[{"version":1,"createdAt":50,"bytes":3}],"latestVersion":1,"latest":{"version":1,"title":"One","createdAt":50,"bytes":3,"fileCount":1,"entryFile":"index.html","digest":"\#(digest)"}}]}"#.utf8)
        #expect(try A.list(from: listing, agentID: nil, projectID: nil).first?.versionDetails == [.init(version: 1, createdAt: 50, bytes: 3)])

        // A read-only phone and an ambiguous name are refused with their own codes, and nothing is saved.
        for (status, code) in [(403, "agent-artifact:denied"), (400, "agent-artifact:ambiguous"), (409, "agent-artifact:agent-waiting")] {
            desktop.refuseNext(status, code)
            await #expect(throws: AnnexTransportError.rejected(status: status, code: code)) {
                try await h.store.postAgentArtifactComment(create("first"), scope: scope)
            }
        }
        #expect(desktop.postCount == 0)

        // A controller succeeds. When the answer is lost, the same id posts nothing twice.
        desktop.loseNextReply()
        await #expect(throws: URLError.self) { try await h.store.postAgentArtifactComment(create("first"), scope: scope) }
        let post = try await h.store.postAgentArtifactComment(create("first"), scope: scope)
        #expect(try await h.store.postAgentArtifactComment(create("first"), scope: scope) == post)
        #expect(desktop.postCount == 1)
        guard case .thread(let thread) = post.entry else { Issue.record("Expected a thread"); return }
        #expect(thread.text == mobile.commentText && thread.anchor == anchor && !thread.assignedToDispatcher)
        #expect(try await h.store.agentArtifactThreads(scope, artifactID: "one") == [thread])
        await #expect(throws: AnnexTransportError.rejected(status: 409, code: "agent-artifact:version-mismatch")) {
            try await h.store.postAgentArtifactComment(create("first", "Something else"), scope: scope)
        }

        // The socket says the comments changed; reading them again shows the agent's answer.
        let changes = h.store.agentArtifactChanges(scope)
        desktop.setPins([pin(mobile.commentText, replies: [.object([
            "id": .string("33333333-3333-4333-8333-333333333333"), "authorKind": .string("agent"), "authorId": .string("agent"),
            "authorName": .string("Agent"), "body": .string("Done"), "createdAt": .integer(200)])])])
        await h.transport.emit(.message(.init(type: "agent-artifact:changed", payload: .object([
            "action": .string("comments"), "artifactId": .string("one"), "agentId": .string(h.target.agentID), "projectId": .string(h.target.projectID),
            "title": .string("One"), "version": .integer(1), "latestVersion": .integer(1), "versions": .array([.integer(1)]), "digest": .string(digest),
            "bytes": .integer(3), "fileCount": .integer(1), "createdAt": .integer(50), "dataRevision": .integer(0), "clearGeneration": .integer(0)]))))
        for await change in changes {
            #expect(change.action == .comments && change.artifactId == "one")
            break
        }
        #expect(try await h.store.agentArtifactThreads(scope, artifactID: "one").first?.replies.map(\.text) == ["Done"])

        // Once the transport is replaced, nothing more is sent for the old scope.
        let sent = await h.transport.artifactRequests.count
        h.service.retireInstalledTransport(hostID: scope.target.hostID)
        #expect(!h.store.agentArtifactCommentsSupported(for: scope))
        await #expect(throws: AnnexTransportError.disconnected) { try await h.store.postAgentArtifactComment(create("late"), scope: scope) }
        #expect(await h.transport.artifactRequests.count == sent)
    }

    @Test func olderDesktopsKeepArtifactsWithoutComments() async throws {
        let (h, scope) = try await live(Desktop(), comments: false)
        defer { h.stop() }
        #expect(!h.store.agentArtifactCommentsSupported(for: scope))
        #expect(await h.store.agentArtifactMentionDirectory(scope) == nil)
        await #expect(throws: AnnexTransportError.unsupportedCapability("agentArtifactComments")) {
            try await h.store.agentArtifactThreads(scope, artifactID: "one")
        }
        #expect(await h.transport.artifactRequests.isEmpty)
    }
}
