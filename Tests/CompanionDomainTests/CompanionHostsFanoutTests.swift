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

    @Test func unchangedHostsSnapshotDoesNotPublishStoreHostsOrMetadata() {
        var (store, hosts, openTarget, _) = makeFixture()

        nonisolated(unsafe) var hostsFired = 0
        withObservationTracking {
            _ = store.hosts
            _ = store.hasReceivedHostReport
            _ = store.agent(for: openTarget)
            _ = store.hostMetadata(for: openTarget)
        } onChange: {
            hostsFired += 1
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
        #expect(hostsFired == 0, "Re-applying an identical hosts snapshot (even with rotated receipt revisions) must not publish store.hosts or metadata")
        #expect(store.hosts.first?.projectStateRevision == latestProjectRevision, "Receipt-fencing projectStateRevision must still advance on identical snapshots")
        #expect(store.hosts.first?.appUpdateRevision == latestAppUpdateRevision, "Receipt-fencing appUpdateRevision must still advance on identical snapshots")

        // Negative control: a real change in the snapshot DOES publish store.hosts.
        hosts[0].projects[0].agents[1].status = .working
        store.apply(.hosts(hosts))
        #expect(hostsFired == 1)
    }
}
