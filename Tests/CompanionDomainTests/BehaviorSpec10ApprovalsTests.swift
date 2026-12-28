import Foundation
import Testing
import AnnexTestSupport
@testable import ClubhouseTransport
@testable import CompanionDomain

@MainActor private final class Spec10DecisionService: CompanionService {
    var responses: [(approvalID: String, optionID: String, reviewedDigest: String?)] = []
    var fullEventValue: AnnexFullEvent?
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws {
        responses.append((approvalID, optionID, nil))
    }
    func respond(to approvalID: String, optionID: String, reviewedDigest: String?, target: CompanionTarget, clientCommandID: String) async throws {
        responses.append((approvalID, optionID, reviewedDigest))
    }
    func fullEvent(_ reference: CompanionEventReference, target: CompanionTarget) async throws -> AnnexFullEvent {
        guard let fullEventValue else { throw CompanionServiceError.unavailable("No full event configured") }
        return fullEventValue
    }
}

/// Wave 1 binding for Domain 10 (`approvals-and-policy-checks.feature`, `cross-device-approval-reconciliation.feature`).
/// Fixture: `specs/fixtures/approvals-and-permission-gating.json` (verbatim from Desktop `origin/main`).
///
/// Desktop enforces launch policy validation, helper inheritance ceilings, Clubhouse grant checks,
/// browser-context staleness, first-answer-wins provider races, hook deadlines, and single-use call retries.
/// Go encodes/displays execution policies, grant answer choices/effects, full-event `reviewedDigest`,
/// swipe undo & disconnect retirement, and oldest-first pending decision ordering.
@Suite @MainActor struct BehaviorSpec10ApprovalsTests {
    private static let fixtureName = "approvals-and-permission-gating.json"
    private let target = CompanionTarget(hostID: "host-10", projectID: "proj-10", agentID: "writer")

    @Test func executionPoliciesPreserveExplicitSandboxAndApprovalPolicy() throws {
        let fixture = try BehaviorSpecFixtures.json(Self.fixtureName)
        let launches = try #require(BehaviorSpecFixtures.array(fixture["launches"]))
        #expect(launches.count == 2)

        for launch in launches {
            let policy = try #require(launch["inputs"]?["policy"])
            let sandboxRaw = try #require(policy["sandbox"]?.string)
            let approvalRaw = try #require(policy["approvalPolicy"]?.string)

            let sandbox = try #require(CompanionExecutionPolicy.Sandbox(rawValue: sandboxRaw))
            let approval = try #require(CompanionExecutionPolicy.ApprovalPolicy(rawValue: approvalRaw))
            #expect(sandbox.rawValue == sandboxRaw)
            #expect(approval.rawValue == approvalRaw)

            let update = AnnexAgentUpdate(
                agentID: "writer",
                sandbox: .set(sandbox.rawValue),
                approvalPolicy: .set(approval.rawValue),
                expectedState: String(repeating: "a", count: 48)
            )
            let encoded = try JSONDecoder().decode(
                AnnexJSON.self,
                from: AnnexCommand(commandID: "cmd-pol", epoch: "ep-10", kind: .update(update)).encoded()
            )
            #expect(encoded["sandbox"]?.string == sandboxRaw)
            #expect(encoded["approvalPolicy"]?.string == approvalRaw)
        }
    }

    @Test func allowOnceAndLastingAllowChoicesAndEffectsMatchFixture() throws {
        let fixture = try BehaviorSpecFixtures.json(Self.fixtureName)
        let choices = try #require(BehaviorSpecFixtures.array(fixture["grantChoices"])?.first)
        let expected = try #require(choices["expected"])

        let callAnswers = try #require(BehaviorSpecFixtures.stringArray(expected["callAnswers"])).compactMap(AnnexCommand.GrantAnswer.init(rawValue:))
        let permissionAnswers = try #require(BehaviorSpecFixtures.stringArray(expected["permissionAnswers"])).compactMap(AnnexCommand.GrantAnswer.init(rawValue:))
        #expect(callAnswers == [.allowOnce, .decline])
        #expect(permissionAnswers == [.allowLasting, .decline])

        let callEffect = try #require(expected["callEffect"]?.string)
        let permissionEffect = try #require(expected["permissionEffect"]?.string)
        let grantSnapshot: AnnexJSON = .array([
            .object([
                "requestId": .string("grant_call"),
                "kind": .string("call"),
                "projectId": .string("proj-10"),
                "agent": .object(["agentId": .string("writer"), "name": .string("Writer")]),
                "actionLabels": .array([.string("Read agent")]),
                "summary": .string("Wants to call read_agent"),
                "allowEffect": .string(callEffect),
                "answers": .array(callAnswers.map { .string($0.rawValue) })
            ]),
            .object([
                "requestId": .string("grant_perm"),
                "kind": .string("grant"),
                "projectId": .string("proj-10"),
                "agent": .object(["agentId": .string("writer"), "name": .string("Writer")]),
                "actionLabels": .array([.string("Change app settings")]),
                "summary": .string("Asks for app settings permission"),
                "allowEffect": .string(permissionEffect),
                "answers": .array(permissionAnswers.map { .string($0.rawValue) })
            ])
        ])

        let decoded = CompanionLiveService.grantRequests(from: grantSnapshot, hostID: "host-10")
        try #require(decoded.count == 2)
        #expect(decoded[0].answers == [.allowOnce, .decline])
        #expect(decoded[0].allowAnswer == .allowOnce)
        #expect(decoded[0].allowEffect == callEffect)
        #expect(decoded[1].answers == [.allowLasting, .decline])
        #expect(decoded[1].allowAnswer == .allowLasting)
        #expect(decoded[1].allowEffect == permissionEffect)
    }

    @Test func reviewedDigestIsEncodedOnPermissionAndRequiredForFullReview() throws {
        let fixture = try BehaviorSpecFixtures.json(Self.fixtureName)
        let review = try #require(BehaviorSpecFixtures.array(fixture["browserReview"])?.first)
        let requestID = try #require(review["inputs"]?["requestId"]?.string)
        let digest = "sha256:" + String(repeating: "b", count: 64)

        let command = AnnexCommand(
            commandID: "cmd-review",
            epoch: "ep-10",
            kind: .permission(agentID: "writer", sessionID: "sess-1", requestID: requestID, optionID: "allow_once", reviewedDigest: digest)
        )
        let encoded = try JSONDecoder().decode(AnnexJSON.self, from: command.encoded())
        #expect(encoded["reviewedDigest"]?.string == digest)
        #expect(encoded["requestId"]?.string == requestID)

        #expect(throws: AnnexTransportError.malformedResponse) {
            try AnnexCommand(
                commandID: "cmd-bad-digest",
                epoch: "ep-10",
                kind: .permission(agentID: "writer", sessionID: "sess-1", requestID: requestID, optionID: "allow_once", reviewedDigest: "not-a-digest")
            ).encoded()
        }
    }

    @Test func storeBlocksAllowingIncompleteReviewUntilExactFullEventIsAcknowledged() async throws {
        let fixture = try BehaviorSpecFixtures.json(Self.fixtureName)
        let review = try #require(BehaviorSpecFixtures.array(fixture["browserReview"])?.first)
        let requestID = try #require(review["inputs"]?["requestId"]?.string)
        let expression = try #require(review["inputs"]?["review"]?["expression"]?.string)
        let digest = "sha256:" + String(repeating: "c", count: 64)

        let service = Spec10DecisionService()
        let store = CompanionStore(service: service)
        defer { store.shutdown() }

        let allow = CompanionApprovalOption(id: "allow_once", label: "Allow once", kind: .allowOnce)
        let deny = CompanionApprovalOption(id: "reject_once", label: "Decline", kind: .rejectOnce)
        let fullEventPayload: AnnexJSON = .object([
            "agentId": .string(target.agentID),
            "sessionId": .string("sess-1"),
            "seq": .integer(7),
            "type": .string("permission_request"),
            "data": .object([
                "requestId": .string(requestID),
                "expression": .string(expression)
            ])
        ])
        let truncatedEventPayload: AnnexJSON = .object([
            "agentId": .string(target.agentID),
            "sessionId": .string("sess-1"),
            "seq": .integer(7),
            "type": .string("permission_request"),
            "truncated": .object(["fields": .array([.string("data.expression")])]),
            "data": .object([
                "requestId": .string(requestID),
                "expression": .string(expression)
            ])
        ])
        let reference = try #require(CompanionEventReference(event: truncatedEventPayload))
        let incomplete = CompanionApproval(
            id: requestID,
            toolName: "browser_eval",
            summary: "Run expression on page",
            title: "Run expression",
            resolution: .pending,
            options: [allow, deny],
            eventReference: reference,
            requestedAt: Date(timeIntervalSince1970: 2_000)
        )
        let agent = CompanionAgent(id: target, name: "Writer", subtitle: "", status: .approval, capabilities: [.approve])
        let host = CompanionHost(
            id: target.hostID,
            name: "Desk",
            endpoint: "",
            connection: .connected,
            projects: [.init(id: target.projectID, name: "Project", agents: [agent])],
            controlEpoch: "ep-10"
        )
        store.apply(.hosts([host]))
        store.apply(.timeline(target, items: [.approval(incomplete)], sequence: 7, reset: true, sessionID: "sess-1"))

        // Without full-event review, allowing is blocked by CompanionStore's incomplete-review gate.
        #expect(incomplete.isIncomplete == true)
        #expect(store.canApprove(incomplete, target: target) == false)
        #expect(await store.respond(incomplete, option: allow, target: target) == .notSent(.reviewRequired))
        #expect(service.responses.isEmpty)

        // A mismatched event reference must not unlock approval.
        let wrongEventPayload: AnnexJSON = .object([
            "agentId": .string(target.agentID),
            "sessionId": .string("sess-1"),
            "seq": .integer(8),
            "type": .string("permission_request"),
            "truncated": .object(["fields": .array([.string("data.expression")])]),
            "data": .object([
                "requestId": .string(requestID),
                "expression": .string(expression)
            ])
        ])
        let wrongRef = try #require(CompanionEventReference(event: wrongEventPayload))
        let fullData = try JSONEncoder().encode(AnnexJSON.object([
            "version": .integer(1),
            "agentId": .string(target.agentID),
            "sessionId": .string("sess-1"),
            "seq": .integer(7),
            "digest": .string(digest),
            "event": fullEventPayload
        ]))
        let full = try AnnexFullEvent(data: fullData, agentID: target.agentID, sessionID: "sess-1", sequence: 7)
        service.fullEventValue = full
        _ = try await store.fetchFullEvent(reference, target: target)
        #expect(store.acknowledgeFullReview(full, reference: wrongRef, target: target) == false)
        #expect(store.canApprove(incomplete, target: target) == false)

        // Acknowledging the exact matching full event unlocks allow and passes its digest to the service.
        #expect(store.acknowledgeFullReview(full, reference: reference, target: target) == true)
        #expect(store.canApprove(incomplete, target: target) == true)
        #expect(await store.respond(incomplete, option: allow, target: target) == .attempted)
        #expect(service.responses.count == 1)
        #expect(service.responses[0].approvalID == requestID)
        #expect(service.responses[0].optionID == allow.id)
        #expect(service.responses[0].reviewedDigest == digest)

        // Denying a separate incomplete request remains allowed without a full review.
        let denyRequestID = "\(requestID)-deny"
        let denyTruncatedPayload: AnnexJSON = .object([
            "agentId": .string(target.agentID),
            "sessionId": .string("sess-1"),
            "seq": .integer(8),
            "type": .string("permission_request"),
            "truncated": .object(["fields": .array([.string("data.expression")])]),
            "data": .object([
                "requestId": .string(denyRequestID),
                "expression": .string(expression)
            ])
        ])
        let denyRef = try #require(CompanionEventReference(event: denyTruncatedPayload))
        let incompleteForDeny = CompanionApproval(
            id: denyRequestID,
            toolName: "browser_eval",
            summary: "Run expression on page",
            title: "Run expression",
            resolution: .pending,
            options: [allow, deny],
            eventReference: denyRef,
            requestedAt: Date(timeIntervalSince1970: 2_001)
        )
        store.apply(.timeline(target, items: [.approval(incompleteForDeny)], sequence: 8, reset: true, sessionID: "sess-1"))
        #expect(store.canApprove(incompleteForDeny, target: target) == false)
        #expect(await store.respond(incompleteForDeny, option: deny, target: target) == .attempted)
        try #require(service.responses.count == 2)
        #expect(service.responses[1].approvalID == denyRequestID)
        #expect(service.responses[1].optionID == deny.id)
        #expect(service.responses[1].reviewedDigest == nil)
    }

    @Test func swipedAnswerCanBeUndoneAndIsRetiredAcrossReconnect() async {
        let service = Spec10DecisionService()
        let store = CompanionStore(service: service)
        defer { store.shutdown() }

        let allow = CompanionApprovalOption(id: "allow", label: "Allow once", kind: .allowOnce)
        let approval = CompanionApproval(
            id: "perm-10",
            toolName: "Read",
            summary: "Read file",
            title: "Read file",
            resolution: .pending,
            options: [allow],
            requestedAt: Date(timeIntervalSince1970: 2_000)
        )
        let agent = CompanionAgent(id: target, name: "Writer", subtitle: "", status: .approval, capabilities: [.approve])
        let host = CompanionHost(
            id: target.hostID,
            name: "Desk",
            endpoint: "",
            connection: .connected,
            projects: [.init(id: target.projectID, name: "Project", agents: [agent])],
            controlEpoch: "ep-10"
        )
        store.apply(.hosts([host]))
        store.apply(.timeline(target, items: [.approval(approval)], sequence: 1, reset: true, sessionID: "sess-1"))

        let clock = AnnexManualClock()
        let (events, signal) = AsyncStream<CompanionDecisionResponseOutcome>.makeStream()
        defer { signal.finish() }
        var outcomes = events.makeAsyncIterator()

        let queue = CompanionDecisionQueue(delay: .seconds(3), clock: clock.clock) { pending in
            let outcome = await store.respond(pending.presentation, option: pending.option)
            signal.yield(outcome)
            return outcome
        }

        // Undo before the send window ends: nothing is sent.
        let p1 = store.decisionPresentation(.approval(approval), target: target)
        let swipe1 = CompanionDecisionQueue.Pending(
            approval: approval, option: allow, target: target, agentName: "Writer",
            epoch: p1.epoch, sessionID: p1.sessionID, attemptID: p1.attemptID,
            scopeGeneration: p1.scopeGeneration, connectionGeneration: p1.connectionGeneration
        )
        queue.schedule(swipe1)
        await clock.waitForSleepers()
        queue.undo(swipe1.id)
        clock.advance(by: .seconds(3))
        #expect(queue.pending.isEmpty)
        #expect(service.responses.isEmpty)

        // Disconnect/reconnect before the send window ends retires the captured swipe without sending.
        let p2 = store.decisionPresentation(.approval(approval), target: target)
        let swipe2 = CompanionDecisionQueue.Pending(
            approval: approval, option: allow, target: target, agentName: "Writer",
            epoch: p2.epoch, sessionID: p2.sessionID, attemptID: p2.attemptID,
            scopeGeneration: p2.scopeGeneration, connectionGeneration: p2.connectionGeneration
        )
        queue.schedule(swipe2)
        await clock.waitForSleepers()
        var reconnecting = host
        reconnecting.connection = .reconnecting
        store.apply(.hosts([reconnecting]))
        store.apply(.hosts([host]))
        clock.advance(by: .seconds(3))
        #expect(await outcomes.next() == .notSent(.reconnecting))
        #expect(service.responses.isEmpty)
    }

    @Test func olderOutstandingQuestionPrecedesNewerApproval() {
        let olderQuestion = CompanionQuestion(
            id: "q-older",
            prompts: [.init(id: "p1", text: "Which branch?", options: [.init(id: "main", label: "main")], allowsMultiple: false, allowsFreeText: false)],
            resolution: .pending,
            requestedAt: Date(timeIntervalSince1970: 1_000)
        )
        let newerApproval = CompanionApproval(
            id: "a-newer",
            toolName: "Read",
            summary: "Read file",
            title: "Read file",
            resolution: .pending,
            options: [.init(id: "allow", label: "Allow once", kind: .allowOnce)],
            requestedAt: Date(timeIntervalSince1970: 2_000)
        )
        let queue = CompanionPendingDecision.pending(in: [.approval(newerApproval), .question(olderQuestion)])
        #expect(queue.map(\.id) == ["question:q-older", "approval:a-newer"])
    }
}
