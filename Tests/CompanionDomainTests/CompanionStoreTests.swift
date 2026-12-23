#if canImport(AnnexTestSupport)
import AnnexTestSupport
#endif
import Foundation
import Testing
import ClubhouseTransport
@testable import CompanionDomain

@MainActor private final class TestCompanionService: CompanionService {
    enum SendResult { case accepted, rejected, uncertain }
    var sendResult: SendResult = .accepted
    var sent: [CompanionSendRequest] = []
    var responses: [String] = []
    var cancelled: [CompanionTarget] = []
    var spawnCount = 0
    var spawnResult: SendResult = .accepted
    var spawned: [CompanionSpawnRequest] = []
    var createdTarget: CompanionTarget?
    var removedMessages: [String] = []
    var removalIsUncertain = false
    var historyValue = CompanionHistory(items: [])
    var historyCalls = 0
    var reportDuringHistory: (() -> Void)?
    var historyGate: CheckedContinuation<CompanionHistory, Error>?
    var shouldSuspendHistory = false
    var sendGate: CheckedContinuation<CompanionCommandReceipt, Error>?
    var shouldSuspendSend = false
    var nextHistory: CompanionHistory?
    var responseGate: CheckedContinuation<Void, Error>?
    var shouldSuspendResponse = false
    var slept: [CompanionTarget] = []
    var sleepError: CompanionServiceError?
    var sleepRefreshCount = 0
    var sleepRefreshError: CompanionServiceError?
    var settingsWrites = 0
    func sleepAgent(_ target: CompanionTarget, clientCommandID: String) async throws {
        slept.append(target)
        if let sleepError { throw sleepError }
    }
    func refreshSleepState(_ target: CompanionTarget) async throws {
        sleepRefreshCount += 1
        if let sleepRefreshError { throw sleepRefreshError }
    }
    func updateSettings(_ change: CompanionSettingsChange, target: CompanionTarget, clientCommandID: String) async throws -> CompanionAgentSettings {
        settingsWrites += 1
        throw CompanionServiceError.rejected("Fixture refuses settings")
    }

    func events() -> AsyncStream<CompanionEvent> { AsyncStream { $0.finish() } }
    func history(for target: CompanionTarget) async throws -> CompanionHistory {
        historyCalls += 1
        let report = reportDuringHistory
        reportDuringHistory = nil
        report?()
        if shouldSuspendHistory { return try await withCheckedThrowingContinuation { historyGate = $0 } }
        return historyValue
    }
    func send(_ request: CompanionSendRequest) async throws -> CompanionCommandReceipt {
        sent.append(request)
        if shouldSuspendSend { return try await withCheckedThrowingContinuation { sendGate = $0 } }
        switch sendResult {
        case .accepted: return .init(clientCommandID: request.clientCommandID)
        case .rejected: throw CompanionServiceError.rejected("Desktop rejected command")
        case .uncertain: throw CompanionServiceError.uncertain("Connection ended before acknowledgement")
        }
    }
    func cancel(_ target: CompanionTarget, clientCommandID: String) async throws { cancelled.append(target) }
    func respond(to approvalID: String, optionID: String, target: CompanionTarget, clientCommandID: String) async throws {
        responses.append(approvalID)
        if shouldSuspendResponse { try await withCheckedThrowingContinuation { responseGate = $0 } }
    }
    func spawn(_ request: CompanionSpawnRequest) async throws -> CompanionCommandReceipt {
        spawnCount += 1
        spawned.append(request)
        if spawnResult == .uncertain { throw CompanionServiceError.uncertain("Reply lost") }
        if spawnResult == .rejected { throw CompanionServiceError.rejected("Not started") }
        return .init(clientCommandID: request.clientCommandID, agentTarget: createdTarget)
    }
    func create(_ request: CompanionCreateRequest) async throws -> CompanionCreateReceipt {
        guard let target = createdTarget else { throw CompanionServiceError.rejected("No fixture target") }
        return .init(target: target, isCreating: false)
    }
    func reconnect(hostID: String) async {}
    func removeQueued(_ messageID: String, target: CompanionTarget, clientCommandID: String) async throws -> Bool {
        removedMessages.append(messageID)
        if removalIsUncertain { throw CompanionServiceError.uncertain("Reply lost") }
        return true
    }
}

@Suite @MainActor struct CompanionStoreTests {
    private let target = CompanionTarget(hostID: "host-a", projectID: "project", agentID: "agent")

    @Test func sleepAcknowledgmentAndChatEndDoNotUnlockUntilDesktopConfirmsSleep() async {
        let service = TestCompanionService()
        let store = makeStore(service: service)
        var desktop = host(id: target.hostID)
        desktop.canStopAgents = true; desktop.canEditSettings = true
        desktop.projects[0].agents[0].isSleepingOnDesktop = false
        store.apply(.hosts([desktop]))
        store.drafts[target] = "Keep this draft"
        #expect(store.canSleep(target))
        await store.sleepAgent(target)
        #expect(service.slept == [target] && service.sleepRefreshCount == 1)
        #expect(store.sleepRequests.contains(target) && !store.canOperate(target))
        await store.sleepAgent(target)
        #expect(service.slept.count == 1)
        do { _ = try await store.updateSettings(.init(orchestrator: "codex-cli"), target: target); Issue.record("Provider save must wait") }
        catch {}
        #expect(service.settingsWrites == 0)
        desktop.projects[0].agents[0].status = .stopped
        desktop.projects[0].agents[0].capabilities = [.chat, .wake]
        store.apply(.hosts([desktop]))
        #expect(store.sleepRequests.contains(target), "A stopped chat is not a stopped agent")
        #expect(!store.canWake(target) && !store.mayWake(target) && !store.canSend(target))
        desktop.projects[0].agents[0].isSleepingOnDesktop = true
        desktop.connection = .reconnecting
        store.apply(.hosts([desktop]))
        #expect(store.sleepRequests.contains(target), "Disconnected cached state cannot confirm sleep")
        desktop.connection = .connected
        store.apply(.hosts([desktop]))
        #expect(!store.sleepRequests.contains(target) && store.canWake(target))
        #expect(store.drafts[target] == "Keep this draft" && service.sent.isEmpty)
    }

    @Test(arguments: [false, true])
    func aFailedCatalogReadAfterAcknowledgedSleepKeepsTheDraftLocked(unavailable: Bool) async {
        let service = TestCompanionService()
        service.sleepRefreshError = unavailable ? .unavailable("Catalog unavailable") : .rejected("Catalog refused")
        service.historyValue = .init(items: [], lastSequence: 0, sessionID: "fixture")
        let store = makeStore(service: service)
        defer { store.shutdown() }
        var desktop = host(id: target.hostID)
        desktop.controlEpoch = "epoch"
        desktop.canStopAgents = true
        desktop.projects[0].agents[0].status = .idle
        desktop.projects[0].agents[0].isSleepingOnDesktop = false
        store.apply(.hosts([desktop]))
        await store.load(target)
        store.drafts[target] = "Keep draft"
        #expect(store.canSend(target))
        await store.sleepAgent(target)
        // Even a subsequent connected-but-awake report does not retire this ordinary stop.
        store.apply(.hosts([desktop]))
        #expect(store.sleepRequests.contains(target))
        #expect(!store.canSend(target))
        #expect(store.notices[.operation(target)] == (unavailable ? "Catalog unavailable" : "Catalog refused"))
        await store.sendDraft(to: target)
        await store.refreshSleepState(target)
        #expect(store.sleepRequests.contains(target) && !store.canSend(target))
        #expect(store.drafts[target] == "Keep draft" && service.sent.isEmpty)
        #expect(service.slept == [target], "A failed read never retries the stop")
        service.sleepRefreshError = nil
        desktop.projects[0].agents[0].isSleepingOnDesktop = true
        store.apply(.hosts([desktop]))
        #expect(!store.sleepRequests.contains(target), "A real sleeping catalog still resolves the ordinary stop")
    }

    @Test(arguments: [false, true]) func sleepRefusalUnlocksButUnknownDeliveryStaysPending(uncertain: Bool) async {
        let service = TestCompanionService()
        service.sleepError = uncertain ? .uncertain("Reply lost") : .rejected("Sleep refused")
        let store = makeStore(service: service)
        var desktop = host(id: target.hostID)
        desktop.canStopAgents = true
        desktop.projects[0].agents[0].isSleepingOnDesktop = false
        store.apply(.hosts([desktop]))
        await store.sleepAgent(target)
        #expect(store.sleepRequests.contains(target) == uncertain)
        #expect(store.notices[.operation(target)] == (uncertain ? "Reply lost" : "Sleep refused"))
        #expect(!store.pendingCommands.contains(target))
    }

    @Test func sleepRequiresAdvertisedCommandAndKnownDurableLifecycle() async {
        let service = TestCompanionService()
        let store = makeStore(service: service)
        #expect(!store.canSleep(target))
        var desktop = host(id: target.hostID)
        desktop.canStopAgents = true
        store.apply(.hosts([desktop]))
        #expect(!store.canSleep(target), "Unknown lifecycle is not permission to stop")
        desktop.projects[0].agents[0].isSleepingOnDesktop = false
        desktop.projects[0].agents[0].isQuick = true
        store.apply(.hosts([desktop]))
        #expect(!store.canSleep(target))
        await store.sleepAgent(target)
        #expect(service.slept.isEmpty)
    }

    private func makeStore(service: TestCompanionService) -> CompanionStore {
        let store = CompanionStore(service: service)
        store.apply(.hosts([host(id: "host-a"), host(id: "host-b")]))
        return store
    }
    private func host(id: String) -> CompanionHost {
        .init(id: id, name: id, endpoint: "desktop.local", connection: .connected,
              projects: [.init(id: "project", name: "Project", agents: [
                .init(id: .init(hostID: id, projectID: "project", agentID: "agent"), name: "Agent", subtitle: "Task", status: .working, capabilities: [.chat, .steer, .cancel, .approve])
              ])])
    }

    @Test(arguments: [false, true]) func historyReplacementFreezesGeometryWithoutReplacingTheBookmark(followsLatest: Bool) async {
        let service = TestCompanionService()
        let loading = CompanionStore(service: service)
        loading.apply(.hosts([host(id: "host-a")]))
        for id in 0..<5 {
            loading.apply(.upsert(target, .message(.init(id: "live-\(id)", role: .assistant, text: "Live update")), sequence: nil))
        }
        let partial = loading.conversation(for: target)
        #expect(partial.items.count == 5)
        let bookmark = loading.readingBookmark(for: target), viewport = bookmark.viewport
        let saved = CompanionReadingPosition(followsLatest: followsLatest, entryID: "message:history-100", distanceFromEntry: 8, offset: 400, shownEntries: 300)
        bookmark.position = saved
        viewport.hasInitialized = true
        viewport.historyRevision = partial.historyRevision
        #expect(!viewport.acceptsGeometry(historyRevision: partial.historyRevision, isLoaded: partial.isLoaded))
        service.historyValue = .init(items: (0..<182).map { .message(.init(id: "history-\($0)", role: .assistant, text: "History")) })
        await loading.load(target)
        let full = loading.conversation(for: target)
        #expect(full.items.count == 182 && full.isLoaded)
        #expect(full.historyRevision != partial.historyRevision)
        // Exact CI sample: unchanged estimated height/insets, offset 1009.333 -> 0.
        let old = CompanionScrollMetrics(offset: 1009.333, contentHeight: 1678.333, containerHeight: 669)
        var reset = old; reset.offset = 0
        #expect(reset.didScrollUp(from: old), "Geometry alone mistakes history's reset for a native tap")
        #expect(!viewport.acceptsGeometry(historyRevision: full.historyRevision, isLoaded: full.isLoaded))
        #expect(bookmark.position == saved, "Following and actual reading positions survive the replacement boundary")
        viewport.historyRevision = full.historyRevision
        #expect(viewport.acceptsGeometry(historyRevision: full.historyRevision, isLoaded: true))
        loading.apply(.upsert(target, .message(.init(id: "chunk", role: .assistant, text: "Chunk")), sequence: nil))
        #expect(loading.conversation(for: target).historyRevision == full.historyRevision, "Streaming must not remount history")
        await loading.load(target, force: true)
        let refreshed = loading.conversation(for: target)
        #expect(refreshed.historyRevision != full.historyRevision)
        #expect(!viewport.acceptsGeometry(historyRevision: refreshed.historyRevision, isLoaded: true))
        #expect(bookmark.position == saved)
        loading.apply(.timeline(target, items: refreshed.items, sequence: 200, reset: true))
        #expect(loading.conversation(for: target).historyRevision != refreshed.historyRevision, "Full replay snapshots have the same boundary")
    }

    @Test(arguments: [false, true]) func staleCatalogDoesNotClearNewlyOpenedUnlistedChat(isQuick: Bool) async {
        let service = TestCompanionService()
        let store = CompanionStore(service: service)
        var stale = host(id: "host-a")
        stale.hasLoadedCatalog = true; stale.canSpawn = true; stale.canCreateDurable = true
        store.apply(.hosts([stale]))
        let new = CompanionTarget(hostID: "host-a", projectID: "project", agentID: "new-agent")
        service.createdTarget = new
        service.historyValue = .init(items: [.message(.init(id: "history", role: .assistant, text: "Keep this chat"))])
        if isQuick {
            #expect(await store.spawn(project: .init(hostID: new.hostID, projectID: new.projectID), prompt: "Task", provider: nil, model: nil))
        } else {
            #expect(await store.create(.init(project: .init(hostID: new.hostID, projectID: new.projectID), name: "New", color: "teal", orchestrator: nil, model: nil, useWorktree: nil, mcpIDs: nil, clientCommandID: "create")))
        }
        #expect(store.selection == new)
        await store.load(new)
        store.apply(.hosts([stale])) // The read started before the create/spawn receipt.
        #expect(store.conversation(for: new).isLoaded)
        #expect(store.conversation(for: new).items.count == 1)
        store.apply(.hosts([]))
        #expect(!store.conversation(for: new).isLoaded, "Forgetting a host clears even a never-listed chat")
    }

    @Test(arguments: [false, true]) func staleCatalogKeepsNewAgentChatAndInFlightCommand(isQuick: Bool) async {
        let service = TestCompanionService()
        let store = CompanionStore(service: service)
        var stale = host(id: "host-a"); stale.hasLoadedCatalog = true; stale.canSpawn = true; stale.canCreateDurable = true
        store.apply(.hosts([stale]))
        let new = CompanionTarget(hostID: "host-a", projectID: "project", agentID: "new-agent")
        service.createdTarget = new
        if isQuick {
            #expect(await store.spawn(project: .init(hostID: new.hostID, projectID: new.projectID), prompt: "Task", provider: nil, model: nil))
        } else {
            #expect(await store.create(.init(project: .init(hostID: new.hostID, projectID: new.projectID), name: "New", color: "teal", orchestrator: nil, model: nil, useWorktree: nil, mcpIDs: nil, clientCommandID: "create")))
        }
        var fresh = stale
        fresh.projects[0].agents.append(.init(id: new, name: "New", subtitle: "Task", status: .idle, capabilities: [.chat], isQuick: isQuick))
        store.apply(.hosts([fresh])) // Creation is listed before an older catalog read finishes.
        await store.load(new)
        service.shouldSuspendSend = true
        store.drafts[new] = "Follow up"
        let send = Task { await store.sendDraft(to: new) }
        while service.sendGate == nil { await Task.yield() }
        #expect(store.pendingCommands.contains(new))
        store.apply(.hosts([stale]))
        #expect(store.conversation(for: new).isLoaded)
        #expect(store.pendingCommands.contains(new))
        #expect(!store.conversation(for: new).items.isEmpty)
        service.sendGate?.resume(returning: .init(clientCommandID: service.sent[0].clientCommandID))
        await send.value
        #expect(store.conversation(for: new).isLoaded)
    }

    @Test func confirmedListedDurableRemovalStillClearsChat() async {
        let service = TestCompanionService()
        let store = CompanionStore(service: service)
        var listed = host(id: "host-a"); listed.hasLoadedCatalog = true
        store.apply(.hosts([listed]))
        await store.load(target)
        listed.projects[0].agents = []
        store.apply(.hosts([listed]))
        #expect(!store.conversation(for: target).isLoaded)
    }

    @Test func quickAgentCatalogExpiryKeepsItsLoadedChat() async {
        let service = TestCompanionService()
        let store = CompanionStore(service: service)
        var listed = host(id: "host-a"); listed.hasLoadedCatalog = true
        listed.projects[0].agents[0].isQuick = true
        listed.projects[0].agents[0].hasExited = true
        listed.projects[0].agents[0].status = .completed
        store.apply(.hosts([listed]))
        service.historyValue = .init(items: [.message(.init(id: "result", role: .assistant, text: "Finished result"))])
        await store.load(target)
        var expired = listed; expired.projects[0].agents = []
        store.apply(.hosts([expired])) // Desktop's quick-agent catalog retention has elapsed.
        #expect(store.agent(for: target) == nil)
        #expect(store.conversation(for: target).isLoaded)
        #expect(store.conversation(for: target).items.count == 1)
        store.apply(.hosts([]))
        #expect(!store.conversation(for: target).isLoaded, "Forgetting the host still clears even expired quick chat")
    }

    @Test func hostIdentityAndDraftsStayIsolated() async {
        let service = TestCompanionService()
        let store = makeStore(service: service)
        let other = CompanionTarget(hostID: "host-b", projectID: "project", agentID: "agent")
        store.drafts[target] = "Send to A"
        store.drafts[other] = "Keep B"
        await store.sendDraft(to: target)
        #expect(service.sent.count == 1)
        #expect(service.sent[0].target == target)
        #expect(service.sent[0].isSteering)
        #expect(store.drafts[other] == "Keep B")
        #expect(store.conversation(for: other).items.isEmpty)
    }

    @Test func replayDoesNotAppendTextTwice() {
        let store = makeStore(service: TestCompanionService())
        store.apply(.textDelta(target, messageID: "reply", text: "Hello", sequence: 20))
        store.apply(.textDelta(target, messageID: "reply", text: "Hello", sequence: 20))
        store.apply(.textDelta(target, messageID: "reply", text: " world", sequence: 22))
        store.apply(.streamFinished(target, messageID: "reply", sequence: 23))
        guard case .message(let message) = store.conversation(for: target).items.first else { Issue.record("Expected message"); return }
        #expect(message.text == "Hello world")
        #expect(!message.isStreaming)
    }

    @Test func disconnectAndResyncDisableCommandsWithoutLosingDraft() async {
        let service = TestCompanionService()
        let store = makeStore(service: service)
        store.drafts[target] = "Do this later"
        store.apply(.textDelta(target, messageID: "reply", text: "Partial", sequence: 2))
        store.apply(.resyncRequired(hostID: target.hostID))
        #expect(!store.canSend(target))
        await store.sendDraft(to: target)
        #expect(service.sent.isEmpty)
        #expect(store.drafts[target] == "Do this later")
        service.historyValue = .init(items: [.message(.init(id: "reply", role: .assistant, text: "Complete"))], lastSequence: 4)
        await store.load(target, force: true)
        #expect(store.canSend(target))
        var disconnected = host(id: "host-a")
        disconnected.connection = .offline
        store.apply(.hosts([disconnected]))
        await store.sendDraft(to: target)
        #expect(service.sent.isEmpty)
    }

    @Test func uncertainDeliveryCannotBeRetriedAsDefiniteFailure() async {
        let service = TestCompanionService()
        service.sendResult = .uncertain
        let store = makeStore(service: service)
        store.drafts[target] = "Potentially expensive action"
        await store.sendDraft(to: target)
        guard case .message(let message) = store.conversation(for: target).items.first else { Issue.record("Expected message"); return }
        guard case .uncertain = message.delivery else { Issue.record("Expected uncertain delivery"); return }
        await store.retry(messageID: message.id, target: target)
        #expect(service.sent.count == 1)
    }

    @Test func definitiveRejectionRetryUsesNewCommandAndEchoReconcilesLocalMessage() async {
        let service = TestCompanionService()
        service.sendResult = .rejected
        let store = makeStore(service: service)
        store.drafts[target] = "Hello"
        await store.sendDraft(to: target)
        guard case .message(let message) = store.conversation(for: target).items.first else { Issue.record("Expected message"); return }
        service.sendResult = .accepted
        await store.retry(messageID: message.id, target: target)
        #expect(service.sent.count == 2)
        #expect(service.sent[0].clientCommandID != service.sent[1].clientCommandID)
        store.apply(.upsert(target, .message(.init(id: "server-id", role: .user, text: "Hello", clientCommandID: service.sent[1].clientCommandID)), sequence: 8))
        #expect(store.conversation(for: target).items.count == 1)
        #expect(store.conversation(for: target).items[0].id == "message:server-id")
    }

    @Test func expiredPermissionCannotBeApproved() async {
        let service = TestCompanionService()
        let store = makeStore(service: service)
        let approval = CompanionApproval(id: "permission", toolName: "Shell", summary: "run command", resolution: .expired, options: [.init(id: "allow", label: "Allow once", kind: .allowOnce)])
        store.apply(.upsert(target, .approval(approval), sequence: 1))
        await store.respond(approval, option: .init(id: "allow", label: "Allow once", kind: .allowOnce), target: target)
        #expect(service.responses.isEmpty)
    }

    @Test func liveEventsAreNotOverwrittenByStaleHistory() async {
        let service = TestCompanionService()
        service.shouldSuspendHistory = true
        let store = makeStore(service: service)
        let task = Task { await store.load(target) }
        while service.historyGate == nil { await Task.yield() }
        store.apply(.textDelta(target, messageID: "live", text: "Newest", sequence: 11))
        service.historyGate?.resume(returning: .init(items: [.message(.init(id: "old", role: .user, text: "Earlier message"))], lastSequence: 10))
        await task.value
        #expect(store.conversation(for: target).items.count == 2)
        #expect(store.conversation(for: target).items.first?.id == "message:old")
        #expect(store.conversation(for: target).lastSequence == 11)
    }

    @Test func lateReceiptDoesNotDowngradeConfirmedMessage() async {
        let service = TestCompanionService()
        service.shouldSuspendSend = true
        let store = makeStore(service: service)
        store.drafts[target] = "Hi"
        let task = Task { await store.sendDraft(to: target) }
        while service.sendGate == nil { await Task.yield() }
        let commandID = service.sent[0].clientCommandID
        store.apply(.upsert(target, .message(.init(id: "confirmed", role: .user, text: "Hi", clientCommandID: commandID)), sequence: 1))
        service.sendGate?.resume(returning: .init(clientCommandID: commandID))
        await task.value
        guard case .message(let message) = store.conversation(for: target).items.first else { Issue.record("Expected message"); return }
        #expect(message.delivery == .confirmed)
    }
    @Test func authoritativeApprovalResolutionWinsLateReceipt() async {
        let service = TestCompanionService()
        service.shouldSuspendResponse = true
        let store = makeStore(service: service)
        let option = CompanionApprovalOption(id: "allow", label: "Allow once", kind: .allowOnce)
        let approval = CompanionApproval(id: "p", toolName: "Command", summary: "Task", options: [option])
        store.apply(.upsert(target, .approval(approval), sequence: 1))
        let task = Task { await store.respond(approval, option: option, target: target) }
        while service.responseGate == nil { await Task.yield() }
        var resolved = approval
        resolved.resolution = .denied
        store.apply(.upsert(target, .approval(resolved), sequence: 2))
        service.responseGate?.resume()
        _ = await task.value
        guard case .approval(let final) = store.conversation(for: target).items[0] else { Issue.record("Expected approval"); return }
        #expect(final.resolution == .denied)
    }

    @Test func unrelatedTimelineDoesNotReopenAcknowledgedApproval() async {
        let service = TestCompanionService()
        let store = makeStore(service: service)
        let option = CompanionApprovalOption(id: "allow", label: "Allow once", kind: .allowOnce)
        let approval = CompanionApproval(id: "p", toolName: "Command", summary: "Task", options: [option])
        store.apply(.upsert(target, .approval(approval), sequence: 1))
        await store.respond(approval, option: option, target: target)
        store.apply(.timeline(target, items: [.approval(approval), .notice(id: "other", text: "Working")], sequence: 2, reset: false))
        guard case .approval(let final) = store.conversation(for: target).items[0] else { Issue.record("Expected approval"); return }
        #expect(final.resolution == .allowed)
    }

    @Test func draftPersistenceRestoresAndClearsSentDraft() async {
        let persistence = TestDraftPersistence()
        persistence.values[target] = "Saved across launch"
        let service = TestCompanionService()
        let store = CompanionStore(service: service, draftPersistence: persistence)
        store.apply(.hosts([host(id: "host-a")]))
        #expect(store.drafts[target] == "Saved across launch")
        store.drafts[target] = "Updated draft"
        #expect(persistence.values[target] == "Updated draft", "Every edit has an immediate recovery record")
        #expect(persistence.saveCount == 0, "Whole-dictionary compaction waits for a pause or checkpoint")
        await store.sendDraft(to: target)
        #expect(persistence.values[target] == "")
        #expect(persistence.saveCount == 1, "Sending synchronously persists the cleared draft")
    }

    @Test func queuedFollowUpWorksWithoutSteeringCapability() async {
        let service = TestCompanionService()
        let store = makeStore(service: service)
        var value = host(id: "host-a")
        value.projects[0].agents[0].capabilities = [.chat, .queue]
        store.apply(.hosts([value]))
        store.drafts[target] = "Next, review the tests"
        #expect(store.canSend(target))
        await store.sendDraft(to: target)
        #expect(service.sent.first?.isSteering == false)
        #expect(service.sent.first?.queueIfBusy == true)
    }

    @Test func spawningRequiresAdvertisedHostCapability() async {
        let service = TestCompanionService()
        let store = makeStore(service: service)
        let project = CompanionProjectTarget(hostID: "host-a", projectID: "project")
        let unsupported = await store.spawn(project: project, prompt: "Task", provider: nil, model: nil)
        #expect(!unsupported)
        #expect(service.spawnCount == 0)
        var value = host(id: "host-a")
        value.canSpawn = true
        store.apply(.hosts([value]))
        let supported = await store.spawn(project: project, prompt: "Task", provider: nil, model: nil)
        #expect(supported)
        #expect(service.spawnCount == 1)
    }

    @Test(arguments: [CompanionConnection.connecting, .synchronizing, .reconnecting, .offline, .failed("Unavailable")])
    func historyCatalogReportDoesNotRetireItsOwnRead(connection: CompanionConnection) async {
        let service = TestCompanionService()
        let store = makeStore(service: service)
        var desktop = host(id: target.hostID)
        // No read starts while the desktop is reconnecting, offline or failed; one begun while connecting
        // may still see the desktop's connection drop to one of those before it returns.
        let isDead = [CompanionConnection.reconnecting, .offline, .failed("Unavailable")].contains(connection)
        desktop.connection = isDead ? .connecting : connection
        store.apply(.hosts([desktop, host(id: "host-b")]))
        let items: [CompanionTimelineItem] = [.notice(id: "loaded", text: "Authoritative history")]
        service.historyValue = .init(items: items, lastSequence: 7, sessionID: "current")
        // LiveService.history publishes its updated agent catalog before returning the read.
        desktop.projects[0].agents[0].name = "Updated by history"
        desktop.connection = connection
        service.reportDuringHistory = { store.apply(.hosts([desktop, self.host(id: "host-b")])) }
        await store.load(target)
        let result = store.conversation(for: target)
        #expect(service.historyCalls == 1)
        #expect(result.items == items && result.lastSequence == 7 && result.sessionID == "current")
        #expect(result.isLoaded && !result.isLoading && !result.requiresResync && result.error == nil)
        #expect(store.agent(for: target)?.name == "Updated by history")
        #expect(!store.canOperate(target), "Successful history does not grant authority to an unavailable desktop")
    }

    /// While the desktop is reconnecting, offline or failed, no history read is admitted: opening, loading or a forced
    /// Refresh leaves the conversation not loaded and needing a resync, with no error.
    @Test(arguments: [CompanionConnection.reconnecting, .offline, .failed("Unavailable")])
    func noHistoryReadIsAdmittedWhileTheDesktopIsDead(connection: CompanionConnection) async {
        let service = TestCompanionService()
        let store = makeStore(service: service)
        var desktop = host(id: target.hostID)
        desktop.connection = connection
        store.apply(.hosts([desktop, host(id: "host-b")]))
        await store.load(target)
        await store.load(target, force: true)
        await store.loadOnOpen(target)
        let result = store.conversation(for: target)
        #expect(service.historyCalls == 0)
        #expect(!result.isLoading && !result.isLoaded && result.requiresResync && result.error == nil && result.items.isEmpty)
    }

    @Test(arguments: [CompanionConnection.connecting, .synchronizing, .reconnecting, .offline, .failed("Unavailable")])
    func startupResyncKeepsHistoryThatBeganBeforeConnectionWasOperable(connection: CompanionConnection) async {
        let service = TestCompanionService()
        let store = makeStore(service: service)
        var desktop = host(id: target.hostID)
        // No read starts while the desktop is reconnecting, offline or failed; a startup read begun while
        // connecting may still see the desktop report one of those before its resync.
        let isDead = [CompanionConnection.reconnecting, .offline, .failed("Unavailable")].contains(connection)
        desktop.connection = isDead ? .connecting : connection
        store.apply(.hosts([desktop, host(id: "host-b")]))
        service.shouldSuspendHistory = true
        let initialRead = Task { await store.load(target) }
        // Bounded, so a change in which reads are admitted fails here instead of hanging the run.
        var spins = 0
        while service.historyGate == nil, spins < 100_000 { spins += 1; await Task.yield() }
        guard service.historyGate != nil else { Issue.record("The startup history read was never admitted"); return }
        desktop.connection = connection
        store.apply(.hosts([desktop, host(id: "host-b")]))
        store.apply(.resyncRequired(hostID: target.hostID))
        #expect(store.conversation(for: target).isLoading && store.conversation(for: target).requiresResync)
        desktop.connection = .connected
        store.apply(.hosts([desktop, host(id: "host-b")]))
        // Buffered startup signals can reach Store after the connected report, too.
        store.apply(.resyncRequired(hostID: target.hostID))
        #expect(store.conversation(for: target).isLoading, "Ownership depends on admission, not the later connection state")
        let items: [CompanionTimelineItem] = [.notice(id: "initial", text: "Initial authoritative history")]
        service.historyGate?.resume(returning: .init(items: items, lastSequence: 7, sessionID: "initial"))
        await initialRead.value
        let result = store.conversation(for: target)
        #expect(service.historyCalls == 1)
        #expect(result.items == items && result.lastSequence == 7 && result.sessionID == "initial")
        #expect(result.isLoaded && !result.isLoading && !result.requiresResync && result.error == nil)
        #expect(store.canOperate(target))
    }

    @Test func aColdReadIsRetiredWhenAnOperableConnectionIsSubsequentlyLost() async {
        let service = TestCompanionService()
        let store = makeStore(service: service)
        var desktop = host(id: target.hostID)
        desktop.connection = .connecting
        store.apply(.hosts([desktop, host(id: "host-b")]))
        service.shouldSuspendHistory = true
        let initialRead = Task { await store.load(target) }
        while service.historyGate == nil { await Task.yield() }
        desktop.connection = .connected
        store.apply(.hosts([desktop, host(id: "host-b")]))
        desktop.connection = .reconnecting
        store.apply(.hosts([desktop, host(id: "host-b")]))
        #expect(!store.conversation(for: target).isLoading && store.conversation(for: target).requiresResync)
        service.historyGate?.resume(returning: .init(items: [.notice(id: "stale", text: "Stale history")]))
        await initialRead.value
        #expect(store.conversation(for: target).items.isEmpty && store.conversation(for: target).requiresResync)
    }

    @Test(arguments: [false, true], [false, true])
    func interruptedHistoryAllowsReconnectRefreshAndRejectsLateCompletion(hasCachedHistory: Bool, oldReadFails: Bool) async {
        for resyncEvent in [false, true] {
            for oldCompletion in ["before reconnect", "during replacement", "after replacement"] {
                let service = TestCompanionService()
                let store = makeStore(service: service)
                let cached: [CompanionTimelineItem] = hasCachedHistory ? [.notice(id: "cached", text: "Keep this conversation")] : []
                if hasCachedHistory {
                    service.historyValue = .init(items: cached, sessionID: "cached-session")
                    await store.load(target)
                }
                let previousCalls = service.historyCalls
                service.shouldSuspendHistory = true
                let otherTarget = CompanionTarget(hostID: "host-b", projectID: "project", agentID: "agent")
                let otherRead = Task { await store.load(otherTarget, force: true) }
                while service.historyGate == nil { await Task.yield() }
                let otherGate = service.historyGate
                service.historyGate = nil
                let oldRead = Task { await store.load(target, force: true) }
                while service.historyGate == nil { await Task.yield() }
                let gate = service.historyGate
                service.historyGate = nil
                #expect(store.conversation(for: target).isLoading)

                var desktop = host(id: target.hostID)
                if resyncEvent {
                    store.apply(.resyncRequired(hostID: target.hostID))
                } else {
                    desktop.connection = .reconnecting
                    store.apply(.hosts([desktop, host(id: "host-b")]))
                }
                #expect(!store.conversation(for: target).isLoading, "A retired request must not keep the refresh spinner active")
                #expect(store.conversation(for: target).requiresResync)
                #expect(store.conversation(for: target).items == cached)
                #expect(!store.canOperate(target))
                #expect(store.conversation(for: otherTarget).isLoading && !store.conversation(for: otherTarget).requiresResync,
                        "Invalidating one desktop must not retire another desktop's pending history")

                func finishOldRead() {
                    if oldReadFails { gate?.resume(throwing: URLError(.timedOut)) }
                    else { gate?.resume(returning: .init(items: [.notice(id: "stale", text: "Old connection")], sessionID: "old-session")) }
                }
                if oldCompletion == "before reconnect" {
                    finishOldRead()
                    await oldRead.value
                    #expect(store.conversation(for: target).items == cached)
                    #expect(store.conversation(for: target).requiresResync, "An old success cannot unblock stale content")
                    #expect(store.conversation(for: target).error == nil, "An old failure cannot become the new refresh's error")
                }

                desktop.connection = .connected
                store.apply(.hosts([desktop, host(id: "host-b")]))
                let conversation = store.conversation(for: target)
                let recovery = CompanionRecoveryStatus(connection: desktop.connection, isLoading: conversation.isLoading,
                    requiresResync: conversation.requiresResync, error: conversation.error)
                #expect(recovery.phase == .refreshRequired && recovery.retryAction == .refreshConversation)
                // The view admits its reconnect refresh using exactly these state predicates.
                let canReload = desktop.connection.canOperate && conversation.requiresResync && !conversation.isLoading
                #expect(canReload)
                let fresh: [CompanionTimelineItem] = [.notice(id: "fresh", text: "Current conversation")]
                if canReload {
                    let replacement = Task { await store.load(target, force: true) }
                    while service.historyGate == nil { await Task.yield() }
                    let replacementGate = service.historyGate
                    service.historyGate = nil
                    if oldCompletion == "during replacement" {
                        finishOldRead()
                        await oldRead.value
                        #expect(store.conversation(for: target).isLoading, "An old completion cannot clear the new request's spinner")
                        #expect(store.conversation(for: target).items == cached && store.conversation(for: target).error == nil)
                    }
                    replacementGate?.resume(returning: .init(items: fresh, sessionID: "new-session"))
                    await replacement.value
                }
                if oldCompletion != "before reconnect" && (oldCompletion != "during replacement" || !canReload) {
                    finishOldRead()
                    await oldRead.value
                }
                #expect(service.historyCalls == previousCalls + 3)
                #expect(store.conversation(for: target).items == fresh)
                #expect(store.conversation(for: target).sessionID == "new-session")
                #expect(!store.conversation(for: target).isLoading && !store.conversation(for: target).requiresResync)
                #expect(store.conversation(for: target).error == nil && store.canOperate(target))
                #expect(store.conversation(for: otherTarget).isLoading && !store.conversation(for: otherTarget).requiresResync)
                otherGate?.resume(returning: .init(items: [.notice(id: "other", text: "Other desktop")]))
                await otherRead.value
                #expect(store.conversation(for: otherTarget).items.map(\.id) == ["notice:other"])
                #expect(!store.conversation(for: otherTarget).isLoading && store.canOperate(otherTarget))
            }
        }
    }

    @Test func emptyHistoryCompletesWithoutLeavingARefreshSpinner() async {
        let service = TestCompanionService()
        let store = makeStore(service: service)
        await store.load(target)
        let conversation = store.conversation(for: target)
        #expect(conversation.items.isEmpty && conversation.isLoaded && !conversation.isLoading)
        #expect(!conversation.requiresResync && conversation.error == nil && store.canOperate(target))
        #expect(CompanionRecoveryStatus(connection: .connected, isLoading: conversation.isLoading,
            requiresResync: conversation.requiresResync, error: conversation.error).phase == .hidden)
        #expect(service.historyCalls == 1)
    }

    @Test func failedRefreshKeepsCommandsBlockedUntilReconciled() async {
        let service = TestCompanionService()
        service.shouldSuspendHistory = true
        let store = makeStore(service: service)
        store.drafts[target] = "Keep this direction"
        let task = Task { await store.load(target, force: true) }
        while service.historyGate == nil { await Task.yield() }
        #expect(!store.canSend(target))
        await store.sendDraft(to: target)
        #expect(service.sent.isEmpty)
        service.historyGate?.resume(throwing: CompanionServiceError.unavailable("Offline"))
        await task.value
        #expect(!store.canSend(target))
        let failed = store.conversation(for: target)
        #expect(!failed.isLoading && failed.requiresResync && failed.error == "Offline")
        #expect(CompanionRecoveryStatus(connection: .connected, isLoading: failed.isLoading,
            requiresResync: failed.requiresResync, error: failed.error).retryAction == .refreshConversation)
        #expect(store.drafts[target] == "Keep this direction")
        service.shouldSuspendHistory = false
        await store.load(target, force: true)
        #expect(store.canSend(target))
    }

    @Test func uncertainSpawnCannotCreateAnotherTaskOnRetry() async {
        let service = TestCompanionService()
        let store = makeStore(service: service)
        var value = host(id: "host-a"); value.canSpawn = true
        store.apply(.hosts([value]))
        let project = CompanionProjectTarget(hostID: "host-a", projectID: "project")
        service.spawnResult = .uncertain
        #expect(await !store.spawn(project: project, prompt: "Original task", provider: "provider", model: "model"))
        #expect(store.uncertainSpawnRequest != nil)
        #expect(await !store.spawn(project: project, prompt: "Duplicate", provider: nil, model: nil))
        #expect(service.spawnCount == 1)
        service.spawnResult = .accepted
        #expect(await store.checkSpawnOutcome())
        #expect(service.spawnCount == 2)
        #expect(service.spawned[0].clientCommandID == service.spawned[1].clientCommandID)
        #expect(service.spawned[1].prompt == "Original task")
        #expect(service.spawned[1].model == "model")
        #expect(store.uncertainSpawnRequest == nil)
    }

    @Test func acknowledgedQueueRemovalCannotBeReopenedByUnrelatedTimeline() async {
        let service = TestCompanionService()
        let store = makeStore(service: service)
        var value = host(id: "host-a"); value.projects[0].agents[0].capabilities.insert(.removeQueued)
        store.apply(.hosts([value]))
        let queued = CompanionTimelineItem.message(.init(id: "m", role: .user, text: "Next task", queueState: .queued))
        store.apply(.timeline(target, items: [queued], sequence: 1, reset: true))
        await store.removeQueuedMessage("m", target: target)
        store.apply(.timeline(target, items: [queued, .notice(id: "other", text: "Activity")], sequence: 2, reset: false))
        await store.removeQueuedMessage("m", target: target)
        #expect(service.removedMessages == ["m"])
        guard case .message(let message) = store.conversation(for: target).items[0] else { Issue.record("Expected message"); return }
        #expect(message.queueState == .removed)
    }

    @Test func uncertainQueueRemovalRequiresReconciliation() async {
        let service = TestCompanionService(); service.removalIsUncertain = true
        let store = makeStore(service: service)
        var value = host(id: "host-a"); value.projects[0].agents[0].capabilities.insert(.removeQueued)
        store.apply(.hosts([value]))
        store.apply(.timeline(target, items: [.message(.init(id: "m", role: .user, text: "Task", queueState: .queued))], sequence: 1, reset: true))
        await store.removeQueuedMessage("m", target: target)
        await store.removeQueuedMessage("m", target: target)
        #expect(service.removedMessages == ["m"])
        #expect(store.conversation(for: target).requiresResync)
    }

    @Test func restartedSessionHistoryReplacesOlderHighSequence() async {
        let service = TestCompanionService()
        let store = makeStore(service: service)
        store.apply(.timeline(target, items: [.notice(id: "old", text: "Previous session")], sequence: 100,
                              reset: true, sessionID: "old-session"))
        store.apply(.resyncRequired(hostID: target.hostID))
        service.historyValue = .init(items: [.notice(id: "new", text: "Restarted session")],
                                     lastSequence: 2, sessionID: "new-session")
        await store.load(target, force: true)
        #expect(store.conversation(for: target).items.map(\.id) == ["notice:new"])
        #expect(store.conversation(for: target).sessionID == "new-session")
        #expect(!store.conversation(for: target).requiresResync)
    }

    @Test func successfulHistoryWithNewerLiveEventsClearsResync() async {
        let service = TestCompanionService()
        let store = makeStore(service: service)
        store.apply(.timeline(target, items: [.notice(id: "live", text: "Live update")], sequence: 12,
                              reset: true, sessionID: "session"))
        store.apply(.resyncRequired(hostID: target.hostID))
        service.historyValue = .init(items: [.notice(id: "past", text: "Earlier update")],
                                     lastSequence: 10, sessionID: "session")
        await store.load(target, force: true)
        #expect(store.conversation(for: target).items.count == 2)
        #expect(!store.conversation(for: target).requiresResync)
        #expect(store.canOperate(target))
    }

}

@MainActor private final class TestDraftPersistence: CompanionDraftPersistence {
    var values: [CompanionTarget: String] = [:]
    var saveCount = 0
    var recordCount = 0
    func load() -> [CompanionTarget: String] { values }
    func record(_ text: String?, for target: CompanionTarget) { recordCount += 1; values[target] = text }
    func save(_ drafts: [CompanionTarget: String]) { saveCount += 1; values = drafts }
}

extension CompanionStoreTests {
    @Test func restoringSavedDraftsDoesNotWriteOrScheduleACompaction() async {
        let persistence = TestDraftPersistence()
        persistence.values[target] = "A"
        persistence.values[.init(hostID: "host", projectID: "project", agentID: "other")] = "e\u{301}"
        let clock = AnnexManualClock()
        let store = CompanionStore(service: TestCompanionService(), draftPersistence: persistence, clock: clock.clock)
        defer { store.stop() }
        for _ in 0..<20 { await Task.yield() }
        #expect(persistence.recordCount == 0 && persistence.saveCount == 0)
        #expect(clock.sleeperCount == 0, "Restoration must not schedule a timer")
        store.setDraft("AB", for: target)
        #expect(persistence.recordCount == 1)
        let restored = CompanionStore(service: TestCompanionService(), draftPersistence: persistence, clock: clock.clock)
        defer { restored.stop() }
        #expect(restored.drafts[target] == "AB")
        #expect(persistence.recordCount == 1, "A second reader must not rewrite either saved target")
        #expect(persistence.saveCount == 0)
    }

    @Test func fiftyKeystrokesSaveOnceAfterTheLastPause() async {
        let persistence = TestDraftPersistence()
        let clock = AnnexManualClock()
        let store = CompanionStore(service: TestCompanionService(), draftPersistence: persistence, clock: clock.clock)
        defer { store.stop() }
        for count in 1...50 {
            store.setDraft(String(repeating: "🙂", count: count), for: target)
            await clock.waitForSleepers()
            clock.advance(by: .milliseconds(10))
        }
        #expect(persistence.saveCount == 0)
        #expect(persistence.recordCount == 50, "Recovery never waits for compaction")
        clock.advance(by: .milliseconds(489))
        for _ in 0..<10 { await Task.yield() }
        #expect(persistence.saveCount == 0)
        clock.advance(by: .milliseconds(1))
        for _ in 0..<100 where persistence.saveCount == 0 { await Task.yield() }
        #expect(persistence.saveCount == 1)
        #expect(persistence.values[target] == String(repeating: "🙂", count: 50))
        store.flushDrafts()
        #expect(persistence.saveCount == 1, "A clean checkpoint must not encode again")
    }

    @Test func backgroundCheckpointPersistsExactLatestDraftAndCancelsTheTimer() async {
        let persistence = TestDraftPersistence()
        let clock = AnnexManualClock()
        let store = CompanionStore(service: TestCompanionService(), draftPersistence: persistence, clock: clock.clock)
        defer { store.stop() }
        let exact = "e\u{301} 👩🏽‍💻\n/plan trailing  "
        store.drafts[target] = exact
        await clock.waitForSleepers()
        store.flushDrafts() // CompanionAppRoot's synchronous background checkpoint.
        #expect(persistence.saveCount == 1)
        let restored = CompanionStore(service: TestCompanionService(), draftPersistence: persistence)
        defer { restored.stop() }
        #expect(restored.drafts[target]?.utf8.elementsEqual(exact.utf8) == true)
        clock.advance(by: .seconds(1))
        for _ in 0..<20 { await Task.yield() }
        #expect(persistence.saveCount == 1, "A canceled timer cannot overwrite the checkpoint")
    }

    @Test func leavingChatAndStoppingFlushAllDirtyDrafts() {
        let persistence = TestDraftPersistence()
        let store = CompanionStore(service: TestCompanionService(), draftPersistence: persistence)
        store.selection = target
        store.drafts[target] = "First chat"
        store.selection = nil
        #expect(persistence.values[target] == "First chat")
        store.drafts[target] = "Last edit"
        store.stop()
        #expect(persistence.values[target] == "Last edit")
        #expect(persistence.saveCount == 2)
    }

    @Test func refusedWakePersistsNewerTypingInsteadOfTheSubmittedDraft() async {
        let persistence = TestDraftPersistence()
        let service = TestCompanionService(); service.shouldSuspendSend = true
        let store = CompanionStore(service: service, draftPersistence: persistence)
        defer { store.stop() }
        var desktop = host(id: target.hostID)
        desktop.projects[0].agents[0].status = .sleeping
        desktop.projects[0].agents[0].capabilities = [.chat, .wake]
        store.apply(.hosts([desktop]))
        store.drafts[target] = "First message"
        let sending = Task { await store.sendDraft(to: target, wakeChoice: .resume) }
        while service.sendGate == nil { await Task.yield() }
        #expect(persistence.values[target] == "")
        store.drafts[target] = "New e\u{301} typing"
        service.sendGate?.resume(throwing: CompanionServiceError.rejected("Wake refused"))
        await sending.value
        #expect(persistence.values[target]?.utf8.elementsEqual("New e\u{301} typing".utf8) == true)
        #expect(persistence.saveCount == 2)
    }

    @Test func aRefusedFirstMessageRestoresTheDraftAndRetainsItsSessionChoiceForRetry() async throws {
        let service = TestCompanionService(); service.sendResult = .rejected
        let store = makeStore(service: service)
        var desktop = host(id: target.hostID)
        desktop.projects[0].agents[0].status = .sleeping
        desktop.projects[0].agents[0].capabilities = [.chat, .wake]
        store.apply(.hosts([desktop]))
        store.drafts[target] = "Review this change"
        await store.sendDraft(to: target, wakeChoice: .newSession)
        #expect(store.drafts[target] == "Review this change")
        #expect(service.sent.first?.wakeChoice == .newSession)
        let item = try #require(store.conversation(for: target).items.first)
        guard case .message(let message) = item else { Issue.record("Expected local first message"); return }
        service.sendResult = .accepted
        await store.retry(messageID: message.id, target: target)
        #expect(service.sent.count == 2 && service.sent.last?.wakeChoice == .newSession)
        #expect(service.sent.first?.clientCommandID != service.sent.last?.clientCommandID)
    }
    @Test func textEditedDuringARefusedWakeKeepsTheNewerDraft() async {
        let service = TestCompanionService(); service.shouldSuspendSend = true
        let store = makeStore(service: service)
        var desktop = host(id: target.hostID)
        desktop.projects[0].agents[0].status = .sleeping
        desktop.projects[0].agents[0].capabilities = [.chat, .wake]
        store.apply(.hosts([desktop]))
        store.drafts[target] = "First message"
        let sending = Task { await store.sendDraft(to: target, wakeChoice: .resume) }
        while service.sendGate == nil { await Task.yield() }
        store.drafts[target] = "New typing while waking"
        service.sendGate?.resume(throwing: CompanionServiceError.rejected("Wake refused"))
        await sending.value
        #expect(store.drafts[target] == "New typing while waking")
    }
}
