import Foundation
import Observation
import Testing
@testable import CompanionDomain
@testable import ClubhouseTransport

@Suite("Host and agent narrow observation slices")
@MainActor struct CompanionHostsFanoutTests {
    private func makeFixture() -> (store: CompanionStore, hosts: [CompanionHost], openTarget: CompanionTarget, bystanderTarget: CompanionTarget) {
        let store = CompanionStore(service: CompanionPreviewService())
        let openTarget = CompanionTarget(hostID: "host-0", projectID: "proj-0", agentID: "open-agent")
        let bystanderTarget = CompanionTarget(hostID: "host-0", projectID: "proj-0", agentID: "bystander-1")

        let openAgent = CompanionAgent(id: openTarget, name: "Open Worker", subtitle: "Idle", status: .idle,
                                       capabilities: [.chat, .approve, .cancel, .wake, .images],
                                       lastActivity: Date(timeIntervalSince1970: 1_700_000_000))
        let bystander = CompanionAgent(id: bystanderTarget, name: "Bystander", subtitle: "Idle", status: .idle,
                                       capabilities: [.chat],
                                       lastActivity: Date(timeIntervalSince1970: 1_700_000_000))
        var otherAgents: [CompanionAgent] = []
        for idx in 0..<20 {
            let t = CompanionTarget(hostID: "host-1", projectID: "proj-other", agentID: "other-\(idx)")
            otherAgents.append(CompanionAgent(id: t, name: "Other \(idx)", subtitle: "Idle", status: .idle, capabilities: [.chat]))
        }

        var host0 = CompanionHost(id: "host-0", name: "Workstation", endpoint: "", connection: .connected,
                                  projects: [.init(id: "proj-0", name: "App", agents: [openAgent, bystander])],
                                  hasLoadedCatalog: true)
        host0.richContentAvailable = true
        host0.canStatFiles = true
        host0.controlEpoch = "epoch-1"
        host0.canEditSettings = true
        host0.canStopAgents = true
        host0.canAnswerPersistentApprovals = true
        host0.canAnswerGrantRequests = true

        let host1 = CompanionHost(id: "host-1", name: "Build Box", endpoint: "", connection: .connected,
                                  projects: [.init(id: "proj-other", name: "Services", agents: otherAgents)],
                                  hasLoadedCatalog: true)

        let hosts = [host0, host1]
        store.apply(.hosts(hosts))
        return (store, hosts, openTarget, bystanderTarget)
    }

    @Test func bystanderStatusTicksDoNotInvalidateNarrowHostAgentOrBannerSlices() {
        var (store, hosts, openTarget, _) = makeFixture()

        nonisolated(unsafe) var narrowFired = 0
        withObservationTracking {
            _ = store.agent(for: openTarget)
            _ = store.hostMetadata(for: openTarget)
            _ = store.senderResolver(for: openTarget)
            _ = store.projectName(for: openTarget)
            _ = store.canOperate(openTarget)
            _ = store.canSend(openTarget)
            _ = store.canWake(openTarget)
            _ = store.canSleep(openTarget)
            _ = store.canEditSettings(openTarget)
            _ = store.canAnswerPersistentApprovals(openTarget)
            _ = store.richContentAvailable(for: openTarget)
            _ = store.fileStatScope(for: openTarget)
            _ = store.grantRequests(for: openTarget)
            _ = store.terminalAvailability(.agentShell(openTarget))
            _ = store.attachmentLimits(for: openTarget)
            _ = store.needsYouBannerAgents
            _ = store.needsYouBadgeCount
            _ = store.dispatcherNeedsYouBadgeCount
            _ = store.hostThemes
            _ = store.helperRoutingLabelsByHost
        } onChange: {
            narrowFired += 1
        }

        // Negative control: monolithic store.hosts observation DOES fire.
        nonisolated(unsafe) var monolithicFired = 0
        withObservationTracking {
            _ = store.hosts.count
        } onChange: {
            monolithicFired += 1
        }

        for step in 0..<25 {
            hosts[0].projects[0].agents[1].status = step.isMultiple(of: 2) ? .working : .idle
            hosts[0].projects[0].agents[1].lastActivity = Date(timeIntervalSince1970: 1_700_000_000 + Double(step + 1))
            hosts[1].projects[0].agents[step % 20].status = step.isMultiple(of: 2) ? .working : .idle
            store.apply(.hosts(hosts))
        }

        #expect(monolithicFired > 0)
        #expect(narrowFired == 0)
    }

    @Test func openAgentAndHostConnectionAndNeedsYouChangesStillInvalidateNarrowSlices() {
        var (store, hosts, openTarget, _) = makeFixture()

        // 1. Open agent own status change invalidates agent(for:).
        nonisolated(unsafe) var agentFired = 0
        withObservationTracking {
            _ = store.agent(for: openTarget)
        } onChange: {
            agentFired += 1
        }
        hosts[0].projects[0].agents[0].status = .working
        store.apply(.hosts(hosts))
        #expect(agentFired == 1)
        #expect(store.agent(for: openTarget)?.status == .working)

        // 2. Host connection change invalidates hostMetadata(for:).
        nonisolated(unsafe) var hostFired = 0
        withObservationTracking {
            _ = store.hostMetadata(for: openTarget)
        } onChange: {
            hostFired += 1
        }
        hosts[0].connection = .reconnecting
        store.apply(.hosts(hosts))
        #expect(hostFired == 1)
        #expect(store.hostMetadata(for: openTarget)?.connection == .reconnecting)

        // 3. Bystander entering needsYou invalidates needsYouBannerAgents and needsYouBadgeCount.
        hosts[0].connection = .connected
        store.apply(.hosts(hosts))
        nonisolated(unsafe) var bannerFired = 0
        withObservationTracking {
            _ = store.needsYouBannerAgents
        } onChange: {
            bannerFired += 1
        }
        hosts[0].projects[0].agents[1].status = .approval
        store.apply(.hosts(hosts))
        #expect(bannerFired == 1)
        #expect(store.needsYouBannerAgents.count == 1)
        #expect(store.needsYouBadgeCount == 1)

        // 4. Renaming a bystander agent invalidates senderResolver(for:) so routed avatars stay current.
        nonisolated(unsafe) var resolverFired = 0
        withObservationTracking {
            _ = store.senderResolver(for: openTarget)
        } onChange: {
            resolverFired += 1
        }
        hosts[0].projects[0].agents[1].name = "Renamed Bystander"
        store.apply(.hosts(hosts))
        #expect(resolverFired == 1)
    }

    @Test func unchangedHostsSnapshotPublishesStoreHostsWithoutInvalidatingNarrowSlices() {
        var (store, hosts, openTarget, _) = makeFixture()

        nonisolated(unsafe) var hostsFired = 0
        nonisolated(unsafe) var narrowFired = 0
        withObservationTracking {
            _ = store.hosts
        } onChange: {
            hostsFired += 1
        }
        withObservationTracking {
            _ = store.hasReceivedHostReport
            _ = store.agent(for: openTarget)
            _ = store.hostMetadata(for: openTarget)
            _ = store.senderResolver(for: openTarget)
            _ = store.projectName(for: openTarget)
            _ = store.grantRequests(for: openTarget)
            _ = store.needsYouBannerAgents
            _ = store.needsYouBadgeCount
            _ = store.dispatcherNeedsYouBadgeCount
            _ = store.hostThemes
            _ = store.helperRoutingLabelsByHost
        } onChange: {
            narrowFired += 1
        }

        var latestProjectRevision: UUID?
        var latestAppUpdateRevision = hosts[0].appUpdateRevision
        for _ in 0..<10 {
            let projectRevision = UUID()
            let updateRevision = UUID()
            hosts[0].projectStateRevision = projectRevision
            hosts[0].appUpdateRevision = updateRevision
            hosts[0].appUpdateEventRevision = UUID()
            latestProjectRevision = projectRevision
            latestAppUpdateRevision = updateRevision
            store.apply(.hosts(hosts))
        }
        #expect(hostsFired == 1, "Every .hosts report publishes store.hosts as on main")
        #expect(narrowFired == 0, "Identical/receipt-only snapshots must not invalidate narrow per-host, per-agent, or banner slices")
        #expect(store.hosts.first?.projectStateRevision == latestProjectRevision)
        #expect(store.hosts.first?.appUpdateRevision == latestAppUpdateRevision)
    }

    private func makeExpiringGrantFixture() -> (
        clock: AnnexManualClock,
        store: CompanionStore,
        hosts: [CompanionHost],
        expiry: Date
    ) {
        let origin = Date(timeIntervalSince1970: 1_800_000_000)
        let expiry = origin.addingTimeInterval(60)
        let clock = AnnexManualClock(origin: origin)
        let store = CompanionStore(service: CompanionPreviewService(), clock: clock.clock)

        let workerTarget = CompanionTarget(hostID: "host-0", projectID: "proj-0", agentID: "worker-1")
        let dispatcherTarget = CompanionTarget(hostID: "host-0", projectID: CompanionDispatcher.defaultProjectID, agentID: "dispatcher-0")
        let worker = CompanionAgent(id: workerTarget, name: "Worker", subtitle: "Idle", status: .idle, capabilities: [.chat])
        var dispatcherAgent = CompanionAgent(id: dispatcherTarget, name: "Dispatcher", subtitle: "Ready", status: .idle, capabilities: [.chat])
        dispatcherAgent.isDispatcher = true

        let workerGrant = CompanionGrantRequest(
            id: "grant-worker", hostID: "host-0", projectID: "proj-0", kind: .call,
            agentID: "worker-1", agentName: "Worker", actionLabels: ["Run tool"],
            whereLabel: "App", toolName: "bash", summary: "Worker requests permission",
            detail: nil, arguments: nil, reason: nil, allowEffect: nil,
            requestedAt: origin, expiresAt: expiry, answers: [.allowOnce, .decline],
            update: nil, controlEpoch: "epoch-1"
        )
        let dispatcherGrant = CompanionGrantRequest(
            id: "grant-dispatcher", hostID: "host-0", projectID: CompanionDispatcher.defaultProjectID, kind: .call,
            agentID: "dispatcher-0", agentName: "Dispatcher", actionLabels: ["Manage devices"],
            whereLabel: "the app", toolName: "pair", summary: "Dispatcher requests permission",
            detail: nil, arguments: nil, reason: nil, allowEffect: nil,
            requestedAt: origin, expiresAt: expiry, answers: [.allowOnce, .decline],
            update: nil, controlEpoch: "epoch-1"
        )

        var host = CompanionHost(
            id: "host-0", name: "Workstation", endpoint: "", connection: .connected,
            projects: [.init(id: "proj-0", name: "App", agents: [worker])],
            hasLoadedCatalog: true,
            dispatcher: .init(enabled: true, agent: dispatcherAgent)
        )
        host.controlEpoch = "epoch-1"
        host.canAnswerGrantRequests = true
        host.grantRequests = [workerGrant, dispatcherGrant]

        let hosts = [host]
        store.apply(.hosts(hosts))
        return (clock, store, hosts, expiry)
    }

    @Test func expiredGrantUpdatesCachedBadgesOnResnapshot() {
        var (clock, store, hosts, _) = makeExpiringGrantFixture()
        #expect(store.needsYouBadgeCount == 2)
        #expect(store.dispatcherNeedsYouBadgeCount == 1)
        #expect(store.needsYouCount(now: clock.clock.now()) == 2)

        nonisolated(unsafe) var hostsFired = 0
        nonisolated(unsafe) var badgeFired = 0
        nonisolated(unsafe) var dispatcherBadgeFired = 0
        withObservationTracking { _ = store.hosts } onChange: { hostsFired += 1 }
        withObservationTracking { _ = store.needsYouBadgeCount } onChange: { badgeFired += 1 }
        withObservationTracking { _ = store.dispatcherNeedsYouBadgeCount } onChange: { dispatcherBadgeFired += 1 }

        // Advance past expiry T and re-apply the identical host snapshot (with rotated receipt revisions).
        clock.advance(by: .seconds(61))
        hosts[0].projectStateRevision = UUID()
        hosts[0].appUpdateRevision = UUID()
        store.apply(.hosts(hosts))

        #expect(hostsFired == 1, "Receipt-only host reports publish store.hosts as on main")
        #expect(badgeFired == 1, "Expired grant must update and publish needsYouBadgeCount")
        #expect(dispatcherBadgeFired == 1, "Expired dispatcher grant must update and publish dispatcherNeedsYouBadgeCount")
        #expect(store.needsYouBadgeCount == 0)
        #expect(store.dispatcherNeedsYouBadgeCount == 0)
        #expect(store.needsYouCount(now: clock.clock.now()) == 0)
    }

    @Test func unexpiredGrantResnapshotPublishesNoBadgeInvalidation() {
        var (clock, store, hosts, _) = makeExpiringGrantFixture()
        #expect(store.needsYouBadgeCount == 2)
        #expect(store.dispatcherNeedsYouBadgeCount == 1)

        nonisolated(unsafe) var hostsFired = 0
        nonisolated(unsafe) var badgeFired = 0
        nonisolated(unsafe) var dispatcherBadgeFired = 0
        withObservationTracking { _ = store.hosts } onChange: { hostsFired += 1 }
        withObservationTracking { _ = store.needsYouBadgeCount } onChange: { badgeFired += 1 }
        withObservationTracking { _ = store.dispatcherNeedsYouBadgeCount } onChange: { dispatcherBadgeFired += 1 }

        // Advance within the unexpired window and re-apply identical snapshots.
        clock.advance(by: .seconds(15))
        for _ in 0..<5 {
            hosts[0].projectStateRevision = UUID()
            hosts[0].appUpdateRevision = UUID()
            store.apply(.hosts(hosts))
        }

        #expect(hostsFired == 1)
        #expect(badgeFired == 0, "Unchanged badge counts must not publish needsYouBadgeCount")
        #expect(dispatcherBadgeFired == 0, "Unchanged dispatcher badge counts must not publish dispatcherNeedsYouBadgeCount")
        #expect(store.needsYouBadgeCount == 2)
        #expect(store.dispatcherNeedsYouBadgeCount == 1)
    }

    @Test func expiredAgentGrantInvalidatesPerAgentQueryOnReceiptAndBystanderReportsAndFiltersDefaultRead() {
        let origin = Date(timeIntervalSince1970: 1_800_000_000)
        let expiry = origin.addingTimeInterval(60)
        let laterExpiry = origin.addingTimeInterval(300)
        let clock = AnnexManualClock(origin: origin)
        let store = CompanionStore(service: CompanionPreviewService(), clock: clock.clock)

        let workerA = CompanionTarget(hostID: "host-0", projectID: "proj-0", agentID: "worker-a")
        let workerB = CompanionTarget(hostID: "host-0", projectID: "proj-0", agentID: "worker-b")
        let bystander = CompanionTarget(hostID: "host-0", projectID: "proj-0", agentID: "bystander")

        let grantA = CompanionGrantRequest(
            id: "grant-a", hostID: "host-0", projectID: "proj-0", kind: .call,
            agentID: "worker-a", agentName: "Worker A", actionLabels: ["Run tool"],
            whereLabel: "App", toolName: "bash", summary: "Worker A requests permission",
            detail: nil, arguments: nil, reason: nil, allowEffect: nil,
            requestedAt: origin, expiresAt: expiry, answers: [.allowOnce, .decline],
            update: nil, controlEpoch: "epoch-1"
        )
        let grantB = CompanionGrantRequest(
            id: "grant-b", hostID: "host-0", projectID: "proj-0", kind: .call,
            agentID: "worker-b", agentName: "Worker B", actionLabels: ["Run tool"],
            whereLabel: "App", toolName: "bash", summary: "Worker B requests permission",
            detail: nil, arguments: nil, reason: nil, allowEffect: nil,
            requestedAt: origin, expiresAt: laterExpiry, answers: [.allowOnce, .decline],
            update: nil, controlEpoch: "epoch-1"
        )

        var host = CompanionHost(
            id: "host-0", name: "Workstation", endpoint: "", connection: .connected,
            projects: [.init(id: "proj-0", name: "App", agents: [
                CompanionAgent(id: workerA, name: "Worker A", subtitle: "Idle", status: .idle, capabilities: [.chat]),
                CompanionAgent(id: workerB, name: "Worker B", subtitle: "Idle", status: .idle, capabilities: [.chat]),
                CompanionAgent(id: bystander, name: "Bystander", subtitle: "Idle", status: .idle, capabilities: [.chat])
            ])],
            hasLoadedCatalog: true
        )
        host.controlEpoch = "epoch-1"
        host.canAnswerGrantRequests = true
        host.grantRequests = [grantA, grantB]
        var hosts = [host]
        store.apply(.hosts(hosts))

        #expect(store.grantRequests(for: workerA, now: clock.clock.now()).map(\.id) == ["grant-a"])
        #expect(store.grantRequests(for: workerB, now: clock.clock.now()).map(\.id) == ["grant-b"])

        // (c) Before expiry, identical reports (with rotated receipt UUIDs) cause 0 invalidations on either agent.
        nonisolated(unsafe) var preExpiryFiredA = 0
        nonisolated(unsafe) var preExpiryFiredB = 0
        nonisolated(unsafe) var preExpiryHostsFired = 0
        withObservationTracking { _ = store.grantRequests(for: workerA, now: clock.clock.now()) } onChange: { preExpiryFiredA += 1 }
        withObservationTracking { _ = store.grantRequests(for: workerB, now: clock.clock.now()) } onChange: { preExpiryFiredB += 1 }
        withObservationTracking { _ = store.hosts } onChange: { preExpiryHostsFired += 1 }

        clock.advance(by: .seconds(15))
        for _ in 0..<4 {
            hosts[0].projectStateRevision = UUID()
            hosts[0].appUpdateRevision = UUID()
            store.apply(.hosts(hosts))
        }
        #expect(preExpiryHostsFired == 1, "Every .hosts report publishes store.hosts as on main")
        #expect(preExpiryFiredA == 0, "Unexpired identical reports must not invalidate worker A grant observer")
        #expect(preExpiryFiredB == 0, "Unexpired identical reports must not invalidate worker B grant observer")

        // (e) Default query after advancing past T with NO new report must filter at clock.now() and return []
        //     (for example when reopening a chat after expiry without waiting for a new snapshot).
        nonisolated(unsafe) var firedA = 0
        nonisolated(unsafe) var firedB = 0
        withObservationTracking { _ = store.grantRequests(for: workerA, now: clock.clock.now()) } onChange: { firedA += 1 }
        withObservationTracking { _ = store.grantRequests(for: workerB, now: clock.clock.now()) } onChange: { firedB += 1 }

        clock.advance(by: .seconds(50)) // t = +65s (> 60s expiry of grantA, < 300s expiry of grantB)
        #expect(store.grantRequests(for: workerA).isEmpty, "Default grantRequests(for:) must filter at clock.now() even before a new report arrives")
        #expect(store.grantRequests(for: workerB).map(\.id) == ["grant-b"])

        // (a) & (d) Re-apply identical hosts with rotated receipt UUIDs: worker A fires and clears;
        //           worker B has 0 invalidations; attentionItems(now:) also updates via store.hosts.
        nonisolated(unsafe) var hostsFiredAfterA = 0
        nonisolated(unsafe) var attentionFired = 0
        withObservationTracking { _ = store.hosts } onChange: { hostsFiredAfterA += 1 }
        withObservationTracking { _ = store.attentionItems(now: clock.clock.now()) } onChange: { attentionFired += 1 }

        hosts[0].projectStateRevision = UUID()
        hosts[0].appUpdateRevision = UUID()
        store.apply(.hosts(hosts))

        #expect(hostsFiredAfterA == 1)
        #expect(firedA == 1, "Post-expiry identical snapshot must fire worker A grant observer")
        #expect(store.grantRequests(for: workerA, now: clock.clock.now()).isEmpty)
        #expect(store.grantRequests(for: workerA).isEmpty)
        #expect(firedB == 0, "Another agent's grant expiring must not invalidate worker B")
        #expect(store.grantRequests(for: workerB, now: clock.clock.now()).map(\.id) == ["grant-b"])
        #expect(attentionFired == 1)
        #expect(store.attentionItems(now: clock.clock.now()).compactMap(\.grantRequest).map(\.id) == ["grant-b"])

        // (b) Now advance past worker B's expiry and deliver a published bystander status tick (raw grant array
        //     unchanged, bystander agent status changes): worker B's grant observer must still fire and clear,
        //     while worker A (already empty) must NOT invalidate.
        nonisolated(unsafe) var firedAOnBystander = 0
        nonisolated(unsafe) var firedBOnBystander = 0
        nonisolated(unsafe) var publishedHostsFired = 0
        withObservationTracking { _ = store.grantRequests(for: workerA, now: clock.clock.now()) } onChange: { firedAOnBystander += 1 }
        withObservationTracking { _ = store.grantRequests(for: workerB, now: clock.clock.now()) } onChange: { firedBOnBystander += 1 }
        withObservationTracking { _ = store.hosts } onChange: { publishedHostsFired += 1 }

        clock.advance(by: .seconds(250)) // t = +315s (> 300s expiry of grantB)
        #expect(store.grantRequests(for: workerB).isEmpty, "Default grantRequests(for:) must return [] immediately after expiry")
        hosts[0].projects[0].agents[2].status = .working
        hosts[0].projectStateRevision = UUID()
        hosts[0].appUpdateRevision = UUID()
        store.apply(.hosts(hosts))

        #expect(publishedHostsFired == 1, "Bystander status change publishes store.hosts")
        #expect(firedBOnBystander == 1, "Published bystander report after expiry must fire worker B grant observer")
        #expect(store.grantRequests(for: workerB, now: clock.clock.now()).isEmpty)
        #expect(store.grantRequests(for: workerB).isEmpty)
        #expect(firedAOnBystander == 0, "Worker B expiring must not invalidate worker A")
    }

    @Test func expiredHelperRequestUpdatesAttentionItemsAndBadgesOnResnapshot() {
        let origin = Date(timeIntervalSince1970: 1_800_000_000)
        let expiry = origin.addingTimeInterval(60)
        let clock = AnnexManualClock(origin: origin)
        let store = CompanionStore(service: CompanionPreviewService(), clock: clock.clock)

        let requester = CompanionTarget(hostID: "host-0", projectID: "proj-0", agentID: "orch-0")
        let helper = CompanionHelperRequest(
            id: "helper-req-1", hostID: "host-0", projectID: "proj-0", kind: .start,
            requesterID: "orch-0", requesterName: "Orchestrator",
            helperID: nil, helperName: "Helper 1",
            requestedAt: origin, expiresAt: expiry,
            summary: "Start helper", task: "Run check",
            requestedRouting: nil, startWarning: nil, dispose: nil
        )
        var host = CompanionHost(
            id: "host-0", name: "Workstation", endpoint: "", connection: .connected,
            projects: [.init(id: "proj-0", name: "App", agents: [
                CompanionAgent(id: requester, name: "Orchestrator", subtitle: "Idle", status: .idle, capabilities: [.chat])
            ])],
            hasLoadedCatalog: true
        )
        host.controlEpoch = "epoch-1"
        host.canAnswerHelperRequests = true
        host.helperRequests = [helper]
        var hosts = [host]
        store.apply(.hosts(hosts))

        #expect(store.needsYouBadgeCount == 1)
        #expect(store.attentionItems(now: clock.clock.now()).compactMap(\.helperRequest).map(\.id) == ["helper-req-1"])
        #expect(store.homeAttentionItems(now: clock.clock.now()).compactMap(\.helperRequest).map(\.id) == ["helper-req-1"])

        // Pre-expiry identical re-snapshots publish store.hosts as on main, while cached badge stays at 0 invalidations.
        nonisolated(unsafe) var preBadgeFired = 0
        withObservationTracking { _ = store.needsYouBadgeCount } onChange: { preBadgeFired += 1 }

        clock.advance(by: .seconds(15))
        hosts[0].projectStateRevision = UUID()
        hosts[0].appUpdateRevision = UUID()
        store.apply(.hosts(hosts))
        #expect(preBadgeFired == 0)

        // Post-expiry re-snapshot clears attentionItems, homeAttentionItems, and badges.
        nonisolated(unsafe) var postAttentionFired = 0
        nonisolated(unsafe) var postHomeAttentionFired = 0
        nonisolated(unsafe) var postBadgeFired = 0
        withObservationTracking { _ = store.attentionItems(now: clock.clock.now()) } onChange: { postAttentionFired += 1 }
        withObservationTracking { _ = store.homeAttentionItems(now: clock.clock.now()) } onChange: { postHomeAttentionFired += 1 }
        withObservationTracking { _ = store.needsYouBadgeCount } onChange: { postBadgeFired += 1 }

        clock.advance(by: .seconds(50))
        hosts[0].projectStateRevision = UUID()
        hosts[0].appUpdateRevision = UUID()
        store.apply(.hosts(hosts))

        #expect(postAttentionFired == 1)
        #expect(postHomeAttentionFired == 1)
        #expect(postBadgeFired == 1)
        #expect(store.needsYouBadgeCount == 0)
        #expect(store.attentionItems(now: clock.clock.now()).isEmpty)
        #expect(store.homeAttentionItems(now: clock.clock.now()).isEmpty)
    }

    @Test func canonicalEqualByteDifferentDispatcherSettingsNotifiesObserverWhileIdenticalDoesNot() throws {
        var (store, hosts, _, _) = makeFixture()
        var settings = try CompanionDispatcherSettings(json: try ContractFixtures.body("dispatcher-settings.json", "on"))
        let nfc = "Caf\u{00E9}"
        let nfd = "Cafe\u{0301}"
        #expect(nfc == nfd, "Precondition: NFC and NFD forms are canonically equal in Swift")
        #expect(!nfc.utf8.elementsEqual(nfd.utf8), "Precondition: UTF-8 bytes differ")

        settings.identity.name = nfc
        hosts[0].dispatcherSettings = settings
        store.apply(.hosts(hosts))
        #expect(Array((store.dispatcherSettings(hostID: "host-0")?.identity.name ?? "").utf8) == Array(nfc.utf8))

        // Byte-identical report must NOT notify observers of store.dispatcherSettings(hostID:).
        nonisolated(unsafe) var identicalFired = 0
        withObservationTracking {
            _ = store.dispatcherSettings(hostID: "host-0")
        } onChange: {
            identicalFired += 1
        }
        hosts[0].projectStateRevision = UUID()
        store.apply(.hosts(hosts))
        #expect(identicalFired == 0, "Byte-identical dispatcherSettings report must not notify observers")

        // Canonically equal but byte-different report (NFC -> NFD) MUST notify observers.
        nonisolated(unsafe) var byteDifferentFired = 0
        withObservationTracking {
            _ = store.dispatcherSettings(hostID: "host-0")
        } onChange: {
            byteDifferentFired += 1
        }
        settings.identity.name = nfd
        hosts[0].dispatcherSettings = settings
        store.apply(.hosts(hosts))
        #expect(byteDifferentFired == 1, "Canonically equal, byte-different dispatcherSettings must notify observers")
        #expect(Array((store.dispatcherSettings(hostID: "host-0")?.identity.name ?? "").utf8) == Array(nfd.utf8))

        // Subsequent byte-identical NFD report must NOT notify again.
        nonisolated(unsafe) var repeatFired = 0
        withObservationTracking {
            _ = store.dispatcherSettings(hostID: "host-0")
        } onChange: {
            repeatFired += 1
        }
        hosts[0].projectStateRevision = UUID()
        store.apply(.hosts(hosts))
        #expect(repeatFired == 0, "Repeating byte-identical NFD dispatcherSettings must not notify observers")
    }
}
