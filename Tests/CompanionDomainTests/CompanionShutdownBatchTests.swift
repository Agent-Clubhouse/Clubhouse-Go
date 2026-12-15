import Foundation
import Observation
import Testing
@testable import CompanionDomain

@Suite @MainActor struct CompanionShutdownBatchTests {
    @Test func shutdownPublishesTheRevokedHostsWithOneCatalogRebuild() throws {
        var hosts = CompanionLargeCatalogFixture.hosts(hostCount: 4, projectsPerHost: 5, agentsPerProject: 4)
        for index in hosts.indices {
            hosts[index].canUpdateApp = true
            hosts[index].canCheckAppUpdate = true
            hosts[index].appUpdate = .init(state: .ready, currentVersion: "1.0.0", availableVersion: "2.0.0")
            hosts[index].appUpdateError = "Earlier error"
            hosts[index].appUpdateOutcome = "Earlier outcome"
            hosts[index].controlEpoch = "epoch"
            hosts[index].canAnswerGrantRequests = true
            let agent = hosts[index].projects[0].agents[0]
            hosts[index].grantRequests = [.init(id: "shutdown-request", hostID: hosts[index].id,
                projectID: agent.id.projectID, kind: .grant, agentID: agent.id.agentID,
                agentName: agent.name, actionLabels: ["Manage devices"], summary: "A pending request",
                answers: [.allowLasting, .decline], controlEpoch: "epoch")]
        }
        let store = CompanionStore(service: CompanionPreviewService())
        defer { store.stop() }
        store.apply(.hosts(hosts))
        #expect(hosts.flatMap(\.allAgents).count == 80)
        let slices = hosts.map { store.hostState(forHostID: $0.id) }
        let request = try #require(hosts.first?.grantRequests.first)
        #expect(store.canAnswer(request))
        #expect(store.needsYouBadgeCount == 4)
        store.notices[.appUpdate(hostID: request.hostID)] = "A retired notice"
        var fencedAtPublication = false
        var noticeClearedAtPublication = false
        withObservationTracking { _ = store.hosts } onChange: {
            MainActor.assumeIsolated {
                fencedAtPublication = !store.canAnswer(request)
                noticeClearedAtPublication = store.notices[.appUpdate(hostID: request.hostID)] == nil
            }
        }
        let revision = store.projectCatalogRevision
        store.shutdown()
        #expect(store.projectCatalogRevision - revision == 1, "Retire every host in one catalog commit")
        #expect(fencedAtPublication && noticeClearedAtPublication, "Safety fences and notice retirement precede host publication")
        #expect(store.needsYouBadgeCount == 0)
        for (host, original) in zip(store.hosts, hosts) {
            #expect(!host.canUpdateApp && !host.canCheckAppUpdate && !host.canAnswerGrantRequests)
            #expect(host.appUpdate == nil && host.appUpdateError == nil && host.appUpdateOutcome == nil)
            #expect(host.controlEpoch == nil && host.grantRequests.isEmpty)
            var expected = original
            expected.canUpdateApp = false; expected.canCheckAppUpdate = false
            expected.appUpdate = nil; expected.appUpdateError = nil; expected.appUpdateOutcome = nil
            expected.controlEpoch = nil; expected.canAnswerGrantRequests = false; expected.grantRequests = []
            #expect(host == expected, "All unrelated host values survive shutdown")
        }
        for slice in slices {
            #expect(slice.metadata?.canUpdateApp == false && slice.metadata?.canAnswerGrantRequests == false)
            #expect(slice.metadata?.controlEpoch == nil)
        }
        #expect(!store.canAnswer(request))
    }

    @Test func shuttingDownAnEmptyStoreDoesNotRebuildTheCatalog() {
        let store = CompanionStore(service: CompanionPreviewService())
        let revision = store.projectCatalogRevision
        store.shutdown()
        #expect(store.projectCatalogRevision == revision)
    }
}
