import Foundation
import Testing
@testable import CompanionDomain
@testable import ClubhouseTransport

@Suite @MainActor struct CompanionHandoffServiceTests {
    private let incoming = "00000000-0000-4000-8000-900000000001"
    private var target: CompanionTarget { .init(hostID: LiveServiceHarness.hostID, projectID: "project", agentID: "durable_sleepy") }
    private func body(_ part: String, responseID: String? = nil) throws -> AnnexJSON {
        guard case .object(var fields)? = try ContractFixtures.json("handoffs-v1.json")[part]?["response"]?["body"] else { throw AnnexTransportError.malformedResponse }
        fields["epoch"] = .string("epoch")
        if part == "targets", responseID == nil { fields["response"] = nil }
        return .object(fields)
    }
    private func harness() async throws -> LiveServiceHarness {
        let capability = try #require(try ContractFixtures.body("capabilities.json")["handoffs"])
        let list = try body("list"), targets = try body("targets")
        let h = try await LiveServiceHarness.start { transport in
            await transport.setCapability("handoffs", capability)
            await transport.addCommands(["handoff.offer", "handoff.respond", "handoff.cancel"])
            await transport.setRead("handoffs", list); await transport.setRead("handoffTargets", targets)
            await transport.setAgents(.array([.object(["id": .string("durable_sleepy"), "name": .string("Sleepy"), "status": .string("sleeping")])]))
        }
        return h
    }
    private func offer(to: String = "receiver") -> AnnexHandoffIntent { .offer(to: to, task: "Continue task", brief: "Remaining work and checks.", mode: .worktree) }
    private func tool(_ text: String = "Waiting for the human", isError: Bool = true) -> AnnexJSON {
        .object(["content": .array([.object(["type": .string("text"), "text": .string(text)])]), "isError": .bool(isError)])
    }

    @Test func aSleepingAgentsHandoffReadsNeverStartItOrAnswerAGrant() async throws {
        let h = try await harness(); defer { h.stop() }
        let list = try await h.service.handoffs(for: target, cursor: nil)
        let targets = try await h.service.handoffTargets(for: target, responseID: nil)
        #expect(list.page.rows.count == 2 && list.page.rows[0].cancellationPending)
        #expect(targets.choices.offers.first?.requiresApproval == true)
        #expect(await h.transport.executed.isEmpty)
    }

    @Test func anAskToolResultRemainsARefusalAndNeverAnswersOrRetriesAutomatically() async throws {
        let h = try await harness(); defer { h.stop() }
        let choices = try await h.service.handoffTargets(for: target, responseID: nil)
        await h.transport.enqueue(.completed(tool()))
        let result = try await h.service.performHandoff(offer(), target: target, list: nil, choices: choices, clientCommandID: "offer")
        #expect(result.isError && result.messages == ["Waiting for the human"])
        #expect(await h.transport.executed.map(\.kind) == [.handoff(agentID: target.agentID, intent: offer())])
        #expect(await h.transport.recovered.isEmpty)
    }

    @Test func anUnavailableOrInventedHandoffChoiceCannotBeSaved() async throws {
        let h = try await harness(); defer { h.stop() }
        let choices = try await h.service.handoffTargets(for: target, responseID: nil)
        for value in ["unconnected", "invented"] {
            await #expect(throws: CompanionServiceError.self) {
                try await h.service.performHandoff(offer(to: value), target: target, list: nil, choices: choices, clientCommandID: value)
            }
        }
        #expect(await h.transport.executed.isEmpty)
    }

    @Test func aFailedTargetsReloadCannotReuseAnEarlierChoice() async throws {
        let h = try await harness(); defer { h.stop() }
        let old = try await h.service.handoffTargets(for: target, responseID: nil)
        await h.transport.setRead("handoffTargets", .object([:]))
        await #expect(throws: CompanionServiceError.self) { try await h.service.handoffTargets(for: target, responseID: nil) }
        await #expect(throws: CompanionServiceError.self) {
            try await h.service.performHandoff(offer(), target: target, list: nil, choices: old, clientCommandID: "old")
        }
        #expect(await h.transport.executed.isEmpty)
    }

    @Test func aLostHandoffReplyChecksTheOriginalIDWithoutAnotherPost() async throws {
        let h = try await harness(); defer { h.stop() }
        let choices = try await h.service.handoffTargets(for: target, responseID: nil)
        await h.transport.enqueue(.thrown(.commandOutcomeUnknown(commandID: "lost")))
        await #expect(throws: CompanionServiceError.self) {
            try await h.service.performHandoff(offer(), target: target, list: nil, choices: choices, clientCommandID: "lost")
        }
        await h.transport.enqueueRecovery(.completed(tool("Offered", isError: false)))
        #expect(try await h.service.checkHandoff(target, clientCommandID: "lost").isError == false)
        #expect(await h.transport.executed.count == 1)
        #expect(await h.transport.recovered.map(\.commandID) == ["lost"])
    }

    @Test func acceptingRequiresTheOriginalIncomingRowAndExactAvailableTarget() async throws {
        let h = try await harness(); defer { h.stop() }
        let list = try await h.service.handoffs(for: target, cursor: nil)
        await h.transport.setRead("handoffTargets", try body("targets", responseID: incoming))
        let choices = try await h.service.handoffTargets(for: target, responseID: incoming)
        let wrong = AnnexHandoffIntent.respond(id: incoming, accept: true, targetAgent: "invented")
        await #expect(throws: CompanionServiceError.self) {
            try await h.service.performHandoff(wrong, target: target, list: list, choices: choices, clientCommandID: "bad")
        }
        let intent = AnnexHandoffIntent.respond(id: incoming, accept: true, targetAgent: "durable_sleepy")
        await h.transport.enqueue(.completed(tool("Accepted", isError: false)))
        _ = try await h.service.performHandoff(intent, target: target, list: list, choices: choices, clientCommandID: "accept")
        #expect(await h.transport.executed.map(\.kind) == [.handoff(agentID: target.agentID, intent: intent)])
    }

    @Test func aChangedCursorRestartsTheListWithoutAWrite() async throws {
        let h = try await harness(); defer { h.stop() }
        await h.transport.failNextRead("handoffs", .rejected(status: 409, code: "handoffs_changed"))
        let list = try await h.service.handoffs(for: target, cursor: "stale-cursor")
        #expect(list.restarted && list.page.rows.count == 2)
        #expect(await h.transport.executed.isEmpty)
        let reads = await h.transport.readRoutes.filter { $0.name == "handoffs" }
        #expect(reads.map(\.cursor) == ["stale-cursor", nil])
    }
    @Test(arguments: [false, true])
    func decliningOrRequestingCancellationUsesOnlyTheSelectedNativeHandoff(cancel: Bool) async throws {
        let h = try await harness(); defer { h.stop() }
        let list = try await h.store.handoffs(for: target)
        let selected = try #require(list.page.rows.first { $0.direction == (cancel ? .outgoing : .incoming) })
        let intent: AnnexHandoffIntent = cancel ? .cancel(id: selected.id, reason: "Work moved") : .respond(id: selected.id, accept: false, reason: "Not now")
        let text = cancel ? "{\"cancellation_pending\":true}" : "Declined"
        await h.transport.enqueue(.completed(tool(text, isError: false)))
        let result = try await h.store.performHandoff(intent, target: target, list: list, choices: nil)
        #expect(!result.isError && result.messages == [text])
        #expect(await h.transport.executed.map(\.kind) == [.handoff(agentID: target.agentID, intent: intent)])
        #expect(await h.transport.recovered.isEmpty)
        #expect(!h.store.hasPendingRemoteWorkflow(.handoff(target)))
    }

    @Test func aSupersededTargetsReadCannotRestoreAnEarlierChoiceAfterAFailedReload() async throws {
        let h = try await harness(); defer { h.stop() }
        let original = try await h.service.handoffTargets(for: target, responseID: nil)
        await h.transport.holdNextRead("handoffTargets", returning: try body("targets"))
        let older = Task { try await h.service.handoffTargets(for: target, responseID: nil) }
        try await h.waitUntil { await h.transport.isReadPaused("handoffTargets") }
        await h.transport.setRead("handoffTargets", .object([:]))
        await #expect(throws: CompanionServiceError.self) { try await h.service.handoffTargets(for: target, responseID: nil) }
        await h.transport.resumeRead("handoffTargets")
        await #expect(throws: CompanionServiceError.self) { try await older.value }
        await #expect(throws: CompanionServiceError.self) {
            try await h.service.performHandoff(offer(), target: target, list: nil, choices: original, clientCommandID: "old")
        }
        #expect(await h.transport.executed.isEmpty)
    }

    @Test func pollingTheSameRevisionDoesNotRevokeAHandoffIDAlreadyUnderReview() async throws {
        let h = try await harness(); defer { h.stop() }
        let underReview = try await h.store.handoffs(for: target)
        let polled = try await h.store.handoffs(for: target)
        #expect(underReview.page.revision == polled.page.revision)
        await h.transport.enqueue(.completed(tool("Declined", isError: false)))
        let intent = AnnexHandoffIntent.respond(id: incoming, accept: false)
        _ = try await h.store.performHandoff(intent, target: target, list: underReview, choices: nil)
        #expect(await h.transport.executed.map(\.kind) == [.handoff(agentID: target.agentID, intent: intent)])
    }

    @Test func anUnreadableGroupCatalogDoesNotRevokeIndependentHandoffChoices() async throws {
        let h = try await harness(); defer { h.stop() }
        let choices = try await h.store.handoffTargets(for: target)
        await h.transport.emit(h.snapshotEvent(["groupProjects": .object([:]), "agents": .object(["project": .array([
            .object(["id": .string(target.agentID), "name": .string("Sleepy"), "status": .string("sleeping")])
        ])])]))
        try await h.waitUntil { h.host?.groupProjectsError != nil }
        await h.transport.enqueue(.completed(tool("Offered", isError: false)))
        _ = try await h.store.performHandoff(offer(), target: target, list: nil, choices: choices)
        #expect(await h.transport.executed.map(\.type) == ["handoff.offer"])
    }

}
