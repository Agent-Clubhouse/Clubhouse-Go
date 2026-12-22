import Foundation
import Testing
@testable import ClubhouseTransport
@testable import CompanionDomain

/// Managed-hook review (desktop #6004 Phase 4), against the sample computer's in-memory ledger and hand-made replies.
@Suite @MainActor struct CompanionManagedHooksTests {
    private typealias Failure = CompanionManagedHookError
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let target = CompanionTarget(hostID: "host", projectID: "project", agentID: "durable_1")
    private let digest = String(repeating: "a", count: 64)
    private var pin: CompanionManagedHookPin {
        .init(key: .init(pluginID: "plugin", constituentKey: "guard"), reviewID: "review-1", expectedDigest: digest)
    }

    /// Sends requests to a sample computer through the real encoder and decoder.
    @MainActor private final class Computer {
        var sample: CompanionManagedHooksSample
        var now: Date
        var requests: [CompanionManagedHookRequest] = []
        /// Changes one decoded reply before the client sees it.
        var tamper: ((CompanionManagedHookRequest, CompanionManagedHookReply) -> CompanionManagedHookReply)?
        init(_ sample: CompanionManagedHooksSample = .init(chunkBytes: 700), now: Date) { self.sample = sample; self.now = now }

        func send(_ request: CompanionManagedHookRequest) async throws -> CompanionManagedHookReply {
            requests.append(request)
            let reply = try CompanionManagedHooksWire.decode(sample.respond(to: try request.wireBody(), now: now), for: request)
            return tamper?(request, reply) ?? reply
        }
        func statuses() async throws -> [CompanionManagedHookStatus] {
            guard case .statuses(let rows) = try await send(.status) else { throw CompanionManagedHookError.invalid }
            return rows
        }
        func propose(_ index: Int = 0) async throws -> CompanionManagedHookStatus {
            guard case .status(let row) = try await send(.propose(try await statuses()[index].key)) else { throw CompanionManagedHookError.invalid }
            return row
        }
        func inspect(_ status: CompanionManagedHookStatus) async throws -> CompanionManagedHookInspected {
            try await CompanionManagedHookInspector.inspect(status, now: { self.now }, send: { try await self.send($0) })
        }
        nonisolated deinit {}
    }

    private func object(_ data: Data) throws -> [String: AnnexJSON] {
        guard case .object(let fields) = try JSONDecoder().decode(AnnexJSON.self, from: data) else { throw CompanionManagedHookError.invalid }
        return fields
    }
    private func data(_ json: AnnexJSON) throws -> Data { try JSONEncoder().encode(json) }
    private func reply(_ branches: [String: AnnexJSON], capabilities: AnnexJSON = CompanionManagedHookReply.capabilities) throws -> CompanionManagedHookReply {
        try .init(wire: data(.object(branches.merging(["version": .integer(1), "capabilities": capabilities]) { a, _ in a })))
    }
    /// The sample's review document with one nested value replaced; nil removes the key.
    private func reviewDocument(_ path: [String] = [], _ value: AnnexJSON? = nil) throws -> Data {
        func replacing(_ json: AnnexJSON, _ path: ArraySlice<String>) -> AnnexJSON {
            guard let key = path.first else { return value ?? .null }
            if case .array(var rows) = json, let index = Int(key) { rows[index] = replacing(rows[index], path.dropFirst()); return .array(rows) }
            guard case .object(var fields) = json else { return json }
            fields[key] = path.count == 1 ? value : replacing(fields[key] ?? .null, path.dropFirst())
            return .object(fields)
        }
        let sample = CompanionManagedHooksSample()
        let document = sample.review(sample.hooks[0])
        return try data(path.isEmpty ? document : replacing(document, path[...]))
    }
    private func assembly(_ bytes: Data, sha256: String? = nil) throws -> CompanionManagedHookAssembly {
        try .init(pin: pin, inspection: .init(id: "inspection", size: bytes.count, sha256: sha256 ?? CompanionManagedHookDigest.sha256(bytes),
                                              expiresAt: start.addingTimeInterval(600)), now: start)
    }

    // MARK: Digest

    @Test func sha256MatchesPublishedVectorsAcrossPaddingBoundaries() {
        #expect(CompanionManagedHookDigest.sha256(Data()) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        #expect(CompanionManagedHookDigest.sha256(Data("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(CompanionManagedHookDigest.sha256(Data("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8))
                == "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
        #expect(CompanionManagedHookDigest.sha256(Data(repeating: 0x61, count: 1_000_000))
                == "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0")
    }

    // MARK: Closed documents

    @Test func requestsCarryExactlyTheirActionsFields() throws {
        #expect(try object(CompanionManagedHookRequest.status.wireBody()) == ["version": .integer(1), "action": .string("status")])
        #expect(Set(try object(CompanionManagedHookRequest.propose(pin.key).wireBody()).keys) == ["version", "action", "pluginId", "constituentKey"])
        let pinned: Set<String> = ["version", "action", "pluginId", "constituentKey", "reviewId", "expectedDigest"]
        for (request, action) in [(CompanionManagedHookRequest.review(pin), "review"), (.deny(pin), "deny"), (.revoke(pin), "revoke"), (.cancel(pin), "cancel")] {
            let body = try object(request.wireBody())
            #expect(Set(body.keys) == pinned && body["action"] == .string(action) && body["expectedDigest"] == .string(digest))
        }
        let chunk = try object(CompanionManagedHookRequest.chunk(pin, inspectionID: "inspection", offset: 49_152).wireBody())
        #expect(Set(chunk.keys) == pinned.union(["inspectionId", "offset"]) && chunk["offset"] == .integer(49_152))
    }

    @Test func unsafeIdentifiersAndDigestsAreNeverSent() {
        var bad = pin
        bad.key.pluginID = "../other"
        #expect(throws: Failure.invalid) { try CompanionManagedHookRequest.propose(bad.key).wireBody() }
        bad = pin; bad.expectedDigest = digest.uppercased()
        #expect(throws: Failure.invalid) { try CompanionManagedHookRequest.review(bad).wireBody() }
        #expect(throws: Failure.invalid) { try CompanionManagedHookRequest.chunk(pin, inspectionID: "", offset: 0).wireBody() }
        #expect(throws: Failure.invalid) { try CompanionManagedHookRequest.chunk(pin, inspectionID: "id", offset: -1).wireBody() }
    }

    @Test func repliesAreClosedAndHaveExactlyOneBranch() throws {
        #expect(try reply(["statuses": .array([])]) == .statuses([]))
        #expect(throws: Failure.invalid) { try reply([:]) }
        #expect(throws: Failure.invalid) { try reply(["statuses": .array([]), "script": .string("hidden")]) }
        #expect(throws: Failure.invalid) { try reply(["statuses": .array([]), "error": .string("stale")]) }
        guard case .object(var changed) = CompanionManagedHookReply.capabilities else { return }
        changed["completeContentRequired"] = .bool(false)
        #expect(throws: Failure.invalid) { try reply(["statuses": .array([])], capabilities: .object(changed)) }
        #expect(throws: Failure.invalid) { try CompanionManagedHookReply(wire: Data(repeating: 0x20, count: CompanionManagedHookLimits.replyBytes + 1)) }
        for (code, failure) in [("unsupported", Failure.unsupported), ("stale", .stale), ("unavailable", .unavailable), ("invalid", .invalid)] {
            #expect(throws: failure) { try reply(["error": .string(code)]) }
        }
    }

    @Test func statusRowsRefuseUnknownFieldsAndValues() throws {
        let sample = CompanionManagedHooksSample()
        guard case .object(let row) = sample.status(sample.hooks[1]) else { return }
        let status = try CompanionManagedHookStatus(json: .object(row))
        #expect(status.state == .unapproved && status.registration == .notRegistered && status.reviewID == nil)
        #expect(status.reason == .confinementEvidenceUnavailable && !status.isEligible)
        for (key, value) in [("state", AnnexJSON.string("trusted")), ("reason", .string("other")), ("secret", .string("x")), ("expiresAt", .string("soon"))] {
            #expect(throws: Failure.invalid) { try CompanionManagedHookStatus(json: .object(row.merging([key: value]) { _, new in new })) }
        }
        #expect(throws: Failure.invalid) { try reply(["statuses": .array([.object(row), .object(row)])]) }
    }

    @Test func chunkRepliesNeedAProofExactlyWhenComplete() throws {
        func chunk(_ complete: Bool, proof: String?, data: String = "YWJj") throws -> CompanionManagedHookReply {
            var fields: [String: AnnexJSON] = ["offset": .integer(0), "data": .string(data), "nextOffset": .integer(3), "complete": .bool(complete)]
            fields["contentProof"] = proof.map(AnnexJSON.string)
            return try reply(["chunk": .object(fields)])
        }
        #expect(try chunk(true, proof: "proof") == .chunk(.init(offset: 0, data: Data("abc".utf8), nextOffset: 3, isComplete: true, contentProof: "proof")))
        #expect(throws: Failure.invalid) { try chunk(true, proof: nil) }
        #expect(throws: Failure.invalid) { try chunk(false, proof: "proof") }
        #expect(throws: Failure.invalid) { try chunk(false, proof: nil, data: String(repeating: "A", count: 65_540)) }
        #expect(throws: Failure.invalid) { try chunk(false, proof: nil, data: "not base64") }
    }

    // MARK: Review content

    @Test func aCompleteReviewDecodesWithItsWholePlan() throws {
        let review = try CompanionManagedHookReview(wire: reviewDocument())
        #expect(review.plan.proposedDigest == review.status.planDigest && review.plan.provider == "claude-code")
        let snapshot = review.plan.snapshot.segments.map(\.text).joined(separator: "\n")
        #expect(snapshot.contains("protectedComposition") && snapshot.contains("https://example.com/plugins/shell-guard"))
        #expect(review.files.map(\.path) == ["guard.js", "support/icon.bin"])
        #expect(review.files[0].content == .text(.init(CompanionManagedHooksSample.guardScript)) && review.files[0].isExecutable)
        #expect(review.files[1].content == .binary && review.files[1].byteCount == 4)
    }

    @Test(arguments: [
        (["html"], AnnexJSON.string("<b>")), (["failure"], .string("allow")), (["cwd"], .string("home")), (["timeoutSeconds"], .integer(61)),
        (["files", "0", "path"], .string("../guard.js")), (["files", "0", "path"], .string("/guard.js")),
        (["files", "1", "path"], .string("GUARD.js")), (["files", "0", "mode"], .string("0500")),
        (["finalPlan", "binding"], .string("private")), (["finalPlan", "version"], .integer(2)),
        (["finalPlan", "target", "path"], .string("x")), (["finalPlan", "nativeIsolation", "strategy"], .string("none")),
        (["finalPlan", "protectedComposition", "mandatoryFirst"], .bool(false)),
        (["finalPlan", "projection", "instructions", "destination"], .string("/private/CLAUDE.md")),
        (["finalPlan", "projection", "instructions", "destination"], .string("aux.md")),
        (["finalPlan", "projection", "handlerOrder", "0", "event"], .string("other")),
        (["finalPlan", "provenance", "0", "repositoryUrl"], .string("https://user:secret@example.com/x")),
        (["finalPlan", "selections", "0", "id"], .string("another-plugin")),
        (["finalPlan", "plugins", "0", "inventory", "0", "mode"], .string("0400"))
    ] as [([String], AnnexJSON)])
    func aReviewOutsideTheClosedContractIsRefused(path: [String], value: AnnexJSON) throws {
        let document = try reviewDocument(path, value)
        #expect(throws: Failure.invalid) { try CompanionManagedHookReview(wire: document) }
    }

    @Test func aMissingFieldOrADifferentPlanDigestIsRefused() throws {
        let missing = try reviewDocument(["finalPlan", "nativeIsolation"])
        #expect(throws: Failure.invalid) { try CompanionManagedHookReview(wire: missing) }
        let mismatched = try reviewDocument(["finalPlan", "digestContext", "proposed", "sha256"], .string(digest))
        #expect(throws: Failure.invalid) { try CompanionManagedHookReview(wire: mismatched) }
    }

    @Test func aFileWhoseContentDoesNotMatchItsDigestIsRefused() throws {
        let document = try reviewDocument(["files", "0", "content"], .string("console.log('other')"))
        #expect(throws: Failure.contentMismatch) { try CompanionManagedHookReview(wire: document) }
    }

    @Test func hiddenCharactersAreSpelledOutWhenTheReviewIsDecoded() throws {
        let review = try CompanionManagedHookReview(wire: reviewDocument(["restrictions"], .array([.string("a\u{202E}b")])))
        #expect(review.restrictions == ["a⟦U+202E⟧b"])
        let command = try CompanionManagedHookReview(wire: reviewDocument(["command"], .string("node\u{200B}"))).command
        #expect(command.revealedCount == 1 && command.segments.map(\.text) == ["node⟦U+200B⟧"])
    }

    // MARK: Assembly

    @Test func chunksAreFetchedInOrderAndVerifiedBeforeTheReviewExists() async throws {
        let computer = Computer(now: start)
        let status = try await computer.propose()
        computer.requests = []
        let inspected = try await computer.inspect(status)
        #expect(inspected.review.files.count == 2 && inspected.pin == status.pin)
        #expect(computer.requests.first == .review(try #require(status.pin)))
        let offsets = computer.requests.dropFirst().map { request -> Int in
            if case .chunk(_, _, let offset) = request { offset } else { -1 }
        }
        #expect(offsets.count > 2 && offsets == offsets.indices.map { $0 * 700 })
    }

    @Test func aTamperedChunkFailsTheDigest() async throws {
        let computer = Computer(now: start)
        let status = try await computer.propose()
        computer.tamper = { _, reply in
            guard case .chunk(var chunk) = reply, chunk.offset == 700 else { return reply }
            chunk.data[chunk.data.startIndex] ^= 1
            return .chunk(chunk)
        }
        await #expect(throws: Failure.contentMismatch) { try await computer.inspect(status) }
    }

    @Test func aGapRepeatOverrunOrEarlyFinishEndsTheInspection() throws {
        let bytes = Data(repeating: 7, count: 100)
        func chunk(_ offset: Int, _ count: Int, next: Int? = nil, proof: String? = nil) -> CompanionManagedHookChunk {
            .init(offset: offset, data: Data(repeating: 7, count: count), nextOffset: next ?? offset + count, isComplete: proof != nil, contentProof: proof)
        }
        for bad in [chunk(1, 10), chunk(0, 10, next: 11), chunk(0, 0), chunk(0, 101, proof: "proof"), chunk(0, 10, proof: "proof"), chunk(0, 100)] {
            var assembly = try self.assembly(bytes)
            #expect(throws: Failure.contentMismatch) { try assembly.append(bad, now: start) }
        }
        var assembly = try self.assembly(bytes)
        try assembly.append(chunk(0, 60), now: start)
        #expect(assembly.nextRequest == .chunk(pin, inspectionID: "inspection", offset: 60))
        #expect(throws: Failure.contentMismatch) { try assembly.append(chunk(0, 60), now: start) }
        #expect(throws: Failure.contentMismatch) { try CompanionManagedHookInspected(assembly, now: start) }
        try assembly.append(chunk(60, 40, proof: "proof"), now: start)
        #expect(assembly.isComplete && assembly.nextRequest == nil)
        // Complete bytes that match their digest but aren't a review are still refused.
        #expect(throws: Failure.invalid) { try CompanionManagedHookInspected(assembly, now: start) }
    }

    @Test func aReviewTooLargeForThisDeviceIsRefusedBeforeAnyContentIsFetched() async throws {
        let computer = Computer(now: start)
        let status = try await computer.propose()
        let size = CompanionManagedHookLimits.deviceReviewBytes + 1
        computer.requests = []
        computer.tamper = { _, reply in
            guard case .inspection(var inspection) = reply else { return reply }
            inspection.size = size
            return .inspection(inspection)
        }
        await #expect(throws: Failure.tooLarge(bytes: size)) { try await computer.inspect(status) }
        #expect(computer.requests.count == 1)
    }

    @Test func expiryDuringLoadingEndsTheInspection() async throws {
        let computer = Computer(now: start)
        let status = try await computer.propose()
        computer.tamper = { request, reply in
            if case .chunk = request { computer.now = self.start.addingTimeInterval(601) }
            return reply
        }
        await #expect(throws: Failure.expired) { try await computer.inspect(status) }
    }

    @Test func aPlanChangedWhileLoadingIsStale() async throws {
        let computer = Computer(now: start)
        let status = try await computer.propose()
        computer.tamper = { request, reply in
            if case .review = request { computer.sample.hooks[0].script += "// changed\n" }
            return reply
        }
        await #expect(throws: Failure.stale) { try await computer.inspect(status) }
    }

    // MARK: Decisions

    @Test func approvalCarriesTheVerifiedProofOnceAndForTheExactPlan() async throws {
        let computer = Computer(now: start)
        let status = try await computer.propose()
        var hooks = CompanionManagedHooksState()
        hooks.replace(try await computer.statuses())
        #expect(hooks.approvalBlock(for: status, now: start) == .reviewRequired)
        #expect(throws: Failure.reviewRequired) { try hooks.takeApproval(for: status.key, now: start) }

        hooks.accept(try await computer.inspect(status))
        let row = try #require(hooks.statuses.first)
        #expect(row.state == .reviewed && hooks.approvalBlock(for: row, now: start) == nil)
        let approve = try hooks.takeApproval(for: row.key, now: start)
        let body = try object(approve.wireBody())
        #expect(Set(body.keys) == ["version", "action", "pluginId", "constituentKey", "reviewId", "expectedDigest", "inspectionId", "contentProof"])
        #expect(body["expectedDigest"] == .string(row.planDigest) && body["contentProof"]?.string?.hasPrefix("sample-proof") == true)
        #expect(hooks.inspected == nil)
        #expect(throws: Failure.reviewRequired) { try hooks.takeApproval(for: row.key, now: start) }

        guard case .status(let approved) = try await computer.send(approve) else { Issue.record("No status"); return }
        #expect(approved.state == .approved && approved.canRevoke && !approved.canPropose)
        await #expect(throws: Failure.stale) { try await computer.send(approve) }
    }

    @Test func missingConfinementEvidenceBlocksApprovalEvenAfterACompleteReview() async throws {
        let computer = Computer(now: start)
        let status = try await computer.propose(1)
        var hooks = CompanionManagedHooksState()
        hooks.accept(try await computer.inspect(status))
        let row = try #require(hooks.statuses.first)
        #expect(hooks.inspected != nil && hooks.approvalBlock(for: row, now: start) == .confinementEvidenceUnavailable)
        #expect(throws: Failure.reviewRequired) { try hooks.takeApproval(for: row.key, now: start) }
        // An eligible flag can't override the missing evidence.
        var contradictory = row
        contradictory.capability = .eligible
        #expect(!contradictory.isEligible && hooks.approvalBlock(for: contradictory, now: start) == .confinementEvidenceUnavailable)
    }

    @Test func aStaleExpiredOrReplacedReviewClearsTheInspection() async throws {
        let computer = Computer(now: start)
        var loaded = CompanionManagedHooksState()
        loaded.accept(try await computer.inspect(try await computer.propose()))
        let row = try #require(loaded.statuses.first)

        let changes: [(inout CompanionManagedHookStatus) -> Void] = [
            { $0.state = .stale }, { $0.planDigest = String(repeating: "b", count: 64) }, { $0.reviewID = "another-review" }]
        for change in changes {
            var hooks = loaded, changed = row
            change(&changed)
            hooks.replace([changed])
            #expect(hooks.inspected == nil)
        }
        var hooks = loaded
        hooks.replace([row])
        #expect(hooks.inspected != nil)
        hooks.replace([])
        #expect(hooks.inspected == nil)

        hooks = loaded
        let later = start.addingTimeInterval(601)
        let dropped = hooks.dropExpiredInspection(now: start)
        #expect(!dropped)
        #expect(hooks.approvalBlock(for: row, now: later) == .expired)
        #expect(throws: Failure.expired) { try hooks.takeApproval(for: row.key, now: later) }
        #expect(hooks.inspected == nil)
    }

    @Test func denyAndCancelEndTheReview() async throws {
        let computer = Computer(now: start)
        for state in [CompanionManagedHookStatus.State.denied, .retired] {
            let pin = try #require(try await computer.propose().pin)
            guard case .status(let row) = try await computer.send(state == .denied ? .deny(pin) : .cancel(pin)) else { Issue.record("No status"); return }
            #expect(row.state == state && !row.canReview && row.canPropose)
        }
    }

    // MARK: Transport

    private actor HookTransport: AnnexTransporting {
        let result: Result<AnnexHTTPResponse, AnnexTransportError>
        private(set) var paths: [[String]] = []
        init(_ result: Result<AnnexHTTPResponse, AnnexTransportError>) { self.result = result }
        func managedHooks(projectID: String, agentID: String, body: Data) async throws -> AnnexHTTPResponse {
            paths.append([projectID, agentID])
            return try result.get()
        }
        func events() async -> AsyncThrowingStream<AnnexTransportEvent, Error> { .init { $0.finish() } }
        func connect() async throws {}
        func disconnect() async {}
        func read(_ route: AnnexReadRoute) async throws -> AnnexJSON { throw AnnexTransportError.disconnected }
        func execute(_ command: AnnexCommand) async throws -> AnnexCommandReceipt { throw AnnexTransportError.disconnected }
    }

    @Test func anOlderOrRefusingComputerMapsToAPlainState() async throws {
        func failure(_ status: Int, _ code: String = "", request: CompanionManagedHookRequest = .status) async -> CompanionManagedHookError? {
            let transport = HookTransport(.success(.init(status: status, data: Data(#"{"error":"\#(code)"}"#.utf8))))
            do { _ = try await CompanionManagedHooksWire.send(request, target: target, over: transport); return nil }
            catch { return error as? CompanionManagedHookError }
        }
        #expect(await failure(404) == .unsupported)
        #expect(await failure(403) == .notAllowed)
        #expect(await failure(403, "authorization_revoked") == .notAllowed)
        #expect(await failure(403, "peer_role_not_allowed", request: .deny(pin)) == .notAllowed)
        #expect(await failure(403, "authorization_revoked", request: .deny(pin)) == .unconfirmed)
        #expect(await failure(400) == .invalid)
        #expect(await failure(409, "managed_hooks_stale_or_unsupported", request: .review(pin)) == .stale)
        #expect(await failure(409, "managed_hooks_unavailable", request: .review(pin)) == .unavailable)
        #expect(await failure(409, "managed_hooks_stale_or_unsupported") == .unavailable)
        #expect(await failure(500, request: .revoke(pin)) == .unconfirmed)
        #expect(await failure(500) == .unavailable)
    }

    @Test func aLostReplyIsUnconfirmedOnlyForADecisionThatMayHaveArrived() async throws {
        func failure(_ error: AnnexTransportError, _ request: CompanionManagedHookRequest) async -> CompanionManagedHookError? {
            let transport = HookTransport(.failure(error))
            do { _ = try await CompanionManagedHooksWire.send(request, target: target, over: transport); return nil }
            catch {
                #expect(await transport.paths == [["project", "durable_1"]])
                return error as? CompanionManagedHookError
            }
        }
        #expect(await failure(.disconnected, .deny(pin)) == .unconfirmed)
        #expect(await failure(.commandNotSent, .deny(pin)) == .unavailable)
        #expect(await failure(.disconnected, .status) == .unavailable)
        #expect(await failure(.unsupportedCapability("managed-hooks"), .status) == .unsupported)
    }

    @Test func aReplyMustAnswerItsOwnRequestAndHook() throws {
        let response = AnnexHTTPResponse(status: 200, data: try data(.object(["version": .integer(1),
            "capabilities": CompanionManagedHookReply.capabilities, "status": CompanionManagedHooksSample().status(CompanionManagedHooksSample().hooks[0])])))
        #expect(throws: Failure.invalid) { try CompanionManagedHooksWire.decode(response, for: .status) }
        #expect(throws: Failure.invalid) { try CompanionManagedHooksWire.decode(response, for: .propose(pin.key)) }
        #expect(throws: Failure.unconfirmed) { try CompanionManagedHooksWire.decode(response, for: .deny(pin)) }
    }

    @Test func thePreviewServiceAnswersWithSampleHooks() async throws {
        let service = CompanionPreviewService()
        guard case .statuses(let rows) = try await service.managedHooks(.status, target: target) else { Issue.record("No statuses"); return }
        #expect(rows.map(\.isEligible) == [true, false])
        guard case .status(let proposed) = try await service.managedHooks(.propose(rows[0].key), target: target) else { Issue.record("No status"); return }
        let inspected = try await CompanionManagedHookInspector.inspect(proposed, send: { try await service.managedHooks($0, target: target) })
        #expect(inspected.review.status.state == .reviewed)
    }

    // MARK: Text

    @Test func displayedTextKeepsEveryLineAndSpellsOutHiddenCharacters() {
        let source = (0..<400).map { "line \($0)" }.joined(separator: "\n") + "\n" + String(repeating: "x", count: 5000)
        let text = CompanionManagedHookText(source, targetLength: 500)
        #expect(text.segments.count > 5 && text.revealedCount == 0)
        #expect(text.segments.reduce("") { $0 + $1.text + ($1.continues || $1.id == text.segments.count - 1 ? "" : "\n") } == source)

        let hidden = CompanionManagedHookText("a\u{202E}b\u{200B}c\rd\u{00A0}e\tf")
        #expect(hidden.revealedCount == 4)
        #expect(hidden.segments.map(\.text) == ["a⟦U+202E⟧b⟦U+200B⟧c⟦U+000D⟧d⟦U+00A0⟧e\tf"])
    }
}
